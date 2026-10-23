# 附件跨 Store 根目錄協調驗收（2026-10-24）

接續 `07aefca`。內容驗證能拒絕壞副本，但不同 Store 同時向相反方向搬移
時，仍可能各自驗證目的地，再各刪除一份來源，造成 active／quarantine
兩份有效內容全數遺失。刪檔、GC 或登錄驗證也尚未共用檔案協調範圍。

## 根目錄鎖與順序

各操作以 O_DIRECTORY／O_NOFOLLOW／O_CLOEXEC 開啟同一 CAS root，在該
directory descriptor 使用 flock。Quarantine／restore、active remove、
quarantine delete 與 GC 同步刪檔能力使用 LOCK_EX；stage、commit、
addReference 的同步內容 validator 使用 LOCK_SH。鎖保護從 namespace
檢查到驗證、rename 或 unlink 的完整同步範圍，descriptor 關閉時釋放。
EINTR 會重試，其餘鎖錯誤以 corrupt 拒絕。

SQL validator／GC callback 採 SQLite 寫入交易 → root 鎖的順序。
獨立檔案搬移在返回 Lifecycle 的下一個 SQL 操作前已關閉 root，沒有
持 root 再取得 SQLite 的巢狀順序，也沒有持 root 跨越 actor await。
Active remove／quarantine delete 同時改用既有 descriptor-relative
刪檔能力，拒絕不安全目錄與非 regular leaf。

協調依據是共同 root inode，沒有新增 sidecar lock file。FileManager
仍保持 actor isolation；新增觀測 closure 是不可變 Sendable 值，沒有
將可變 FileManager 標成不安全 Sendable。原 checksum、容量、檔案保護、
schema 與 grace 政策沿用既有設定。

## 重現與程序等待修正

Red 只新增 beforeFileCoordination／afterDuplicateValidation 觀測 API
及 callback；移除這些觀測後，產品原始碼與 `07aefca` 完全相同。預設
callback 為空，red 的 coordination helper 尚未取得任何 flock。

第一版 red 在獨立 process 測試的 Process.waitUntilExit 收尾停滯，已
記錄 30 issues，但沒有完整 runner 摘要，不能列為正式 red。程序取樣
定位到 AttachmentTests.swift:170 的 Foundation waitUntilExit；子
process 當時已退出。只終止本批 swiftpm-testing-helper PID 47744，
保存原始日誌、exit、來源、測試 snapshot、取樣與中斷原因。

只將測試程序等待改為 terminationHandler 加非同步輪詢後，產品沒有
修改，原交錯控制與斷言保留。正式 red 完整執行四 methods／10 cases，
共 **30 issues**（0.242 秒），terminal exit 1，包含兩份 bytes 全失、
操作提前完成及 SQL 提前提交。加入 flock 後，正式 red 測試未改即全過
（1.342 秒），terminal exit 0、零 issues；產品與測試自此凍結。

## 交錯與獨立 process 控制

兩個反向搬移 cases 分別先暫停 quarantine／restore，停在目的地已驗證、
來源尚未刪除的位置。第二個 Store 先確認已抵達協調入口；100 ms 觀察窗
內不得完成或進入重複副本刪除點。放行第一個操作後，最後 namespace
符合第二個操作，僅剩一份正確內容，並可再還原精確讀取。

三個刪檔 cases 涵蓋 GC、deleteQuarantined、remove。它們同樣須等既有
搬移釋放 root，再依各自政策完成；GC 可退休已無 quarantine 檔的舊
index，低層 remove 則依明確呼叫刪除 active，不另加入 SQL 授權政策。

三個登錄 cases 涵蓋 stage／commit／addReference。獨立 WAL observer
在 root 被持有時，仍讀到零 owner、無新 blob row，以及原 upload 集合，
證明登錄尚未提交。釋放 root 後，驗證可讀取 surviving quarantine，
正常提交及還原，最後 owner 可精確讀取，staged tokens 也正常消耗。

兩個獨立 process cases 以 /usr/bin/python3（Python 3.9.6）開啟同一
root，先取得 LOCK_EX 才寫 ready marker。Store 在收到 marker 後仍須
等待；觀察窗內兩份 bytes 保持不變。釋放 marker 讓子 process 關閉
descriptor 並正常退出後，Store 搬移完成。這實測相同 flock 協定的
跨 process 互斥；子 process 未執行完整 Swift Store／Lifecycle。

## 回歸與中斷紀錄

續接時發現初次核心回歸已中斷，只有 183 個已完成 methods、零 issues，沒有
結束碼或 runner 摘要；原日誌 bytes、來源 hashes、gate script／輸出及
分析紀錄保留，不將部分結果當作驗收。續接後確認沒有殘留測試程序，
以相同凍結來源重跑未完成回歸。

完整 FiliconTests：**1148 Swift Testing methods／122 suites，加 16
XCTest** 全過（52.794 秒），terminal exit 0、零 issues，一個外部 live
方法未啟用。

相關 App **83 methods／七 suites** 全過（47.779 秒），terminal exit 0、
零 issues，保存 84 PNG／hashes。Core／App 與 initial green 的 766 份
來源完全相同。其他 App suites 未重跑，歷史全套結果不列為本批驗收。

## 建置與證據

macOS 26.7／Xcode 27.0／Swift 6.4 上，以同一凍結來源及獨立 DerivedData
完成 Debug／雙架構 Release build、正式 verify 與全新獨立 ad-hoc Release
package。三份均為 version 0.1.0／build 1，四個執行檔簽章、App／XPC
entitlements、KaTeX／Mermaid 資源及 deep strict 驗證通過。

| 建置 | 架構／切片 | Hardened runtime 切片 | Bundle regular files |
| --- | --- | --- | --- |
| Xcode Debug | arm64／4 | 0 | 126 |
| Xcode Release | arm64＋x86_64／8 | 8 | 126 |
| 獨立 Release package | arm64／4 | 4 | 124 |

全部切片的 minos metadata 為 14.0，macOS 14 實機仍待驗證。三份 bundle
各七語、每語 1822 keys／values，21 組 decoded maps 符合來源。Debug／
Release／package 各有 8／14／6 個 warning lines（含 compiler 重複 echo），
來自既有 Optional-to-Any coercion、Keychain deprecated API 與 AppIntents
metadata extraction，沒有 build error。

證據使用 `.build/validation/attachment-root-coordination-` 前綴，App
render 為 `AttachmentRootCoordinationappV2`。七份固定 manifests 共
**1291 筆 SHA-256 entries** 核對，涵蓋 766 份來源、red v1／正式 red／
initial green／Core／App 日誌與結束碼（Core v1 結束碼不可得，明確保留為
unavailable）、原始產品與測試 snapshots、程序取樣、84 PNG 及三份 bundle。
來源差異證明 red 產品只多觀測 API／callback；正式 red 的原 10 cases
到最後回歸皆未修改，initial green 與 final 的 766 份來源完全相同。
清單採明確檔案集合，不以跨批次 glob 或 manifest 自身建立循環雜湊。

## 邊界

flock 是 advisory 協定，要求參與者使用相同、穩定的 root inode；原始
檔案修改、舊版未參與協定的程式或替換 root 本身仍可繞過它。低層刪檔
能力仍由呼叫者判斷 SQL reachability，鎖不等於 ownership 授權，也不
讓檔案與 SQLite 具有共同 rollback。完整 transition generation 與
不同 index authority 的所有權政策仍有邊界。

本批測試同 process 的不同 Store 與獨立 process 的 flock 持有者，完整
雙 process Swift Lifecycle 交錯仍待；root 是粗粒度鎖，未做吞吐量或
公平性基準測試。真人 UI／VoiceOver、macOS 14 實機、外部帳號與公證
仍待；48 項維持 42 歷史 complete、五 partial、一不適用，整體仍為 partial。
