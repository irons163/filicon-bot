# 附件 ingest 期間的暫存檔保護（2026-10-24）

接續 `909a27c`，重現另一個 Store 可在 ingest 仍寫入或等待安裝時，
取得暫存清理的 root 獨占鎖並刪掉檔案。Ingest 的輸出 handle 可能仍
開著，但稍後 move／link 原路徑會失敗，正常 stage 無法完成；三個
入口也沒有遵守獨立程序已持有的 root 鎖。

## 重現與修正

只增加 Store 的 afterTemporaryFileCreation／beforeTemporaryInstall
觀測點及測試，保留原檔案操作與協調行為。正式 red 三 methods／
15 cases 回報 **46 issues**（0.832 秒、terminal exit 1）：清理提前
完成、原暫存檔消失、正常 stage 失敗、清理回報已刪除，以及三種
ingest 沒有等待獨立 Python process 的 root LOCK_EX。

只改 AttachmentStore，三種 ingest 在建立暫存檔之前取得 root 的
LOCK_SH，直到安裝、關閉 handle 及自己的暫存清理完成才關閉 root
descriptor。既有 maintenance 使用 LOCK_EX，因此須等 writer 完成，
同時保留多個 ingest 的共享模式。Prepared 沿用原 root descriptor，
data／file 入口另開 root；沒有新增持久鎖檔或全域記憶體登記。

Root descriptor 在 Lifecycle 開始 upload-index SQL 寫入之前關閉，
ingest 持鎖期間不取得 SQLite writer transaction，維持原 SQLite →
root 的等待關係。例外退出會先清理自身暫存、再釋放共享鎖；等待的
清理看到真正缺檔而回報未刪除，既有實際 unlink 計數規則保持不變。
Data 的 atomic／completeFileProtectionUnlessOpen 選項保留。

正式 red 的測試完全不改，三 methods／15 cases 全過（2.228 秒、
零 issues）。產品及測試自 initial green 凍結。

## 控制情境

| 控制 | Cases | 核對 |
| --- | ---: | --- |
| Data／file／prepared 安裝前 × 成功／注入失敗 | 6 | 另一 Store 的清理必須等待；暫存尚在、token 尚未登錄；釋放後清理不誤刪，成功者能 commit 及 exact read |
| File／prepared handle 已開、尚未寫入 × 成功／失敗 | 4 | 空暫存檔仍受保護；失敗後無 token／容量殘留，同一 Lifecycle 可正常重試、提交一個 owner |
| 獨立 Python process 持 root LOCK_EX | 5 | 原 quarantine／restore 兩控制，加三種 ingest；必須等待 OS 鎖釋放，之後內容與 namespace 符合操作 |

新增兩 methods／10 cases，既有獨立程序協調 method 從兩 cases
擴充至五；focused 共三 methods／15 cases。使用跨 256 KiB 邊界的
bytes、獨立 SQLite reopen、確切 token、owner、容量與內容核對。
錯誤注入只在第一次控制點發生，重試走相同產品 API。

## 正式回歸及原生產物

FiliconTests **1166 Swift Testing methods／122 suites，加 16 XCTest**
全過（56.079 秒），terminal exit 0、零 issues，一個外部 live 方法
未啟用。相關 App **83 methods／七 suites** 全過（42.489 秒），
84 PNG／hashes；其他 App suites 未重跑。Core／App 的 766 份來源
與 initial green 相同。

前批的暫存清理、缺檔退休、內容驗證、root 協調與 GC／ownership
重驗均通過。七個既有雙 Swift 程序情境啟動 14 個 worker，12 個
正常回報、兩個預期終止，共 125 個本批 artifacts；正常回報均為
consoleLocked=false，核對共用 CAS／SQLite、owner、token 與容量。

Debug／雙架構 Release build／正式 verify 與獨立 ad-hoc Release
package 均完成，terminal exit 0。Deep strict 簽章、entitlements、
資源、架構與七語各 1822 keys／values 的 21 組 decoded maps 全過。
三份 build logs 的 warning lines 分別為 8／14／6。

| 新建 bundle | 架構／切片 | Hardened runtime 切片 | Regular files |
| --- | --- | ---: | ---: |
| Xcode Debug | arm64／4 | 0 | 126 |
| Xcode Release | arm64＋x86_64／8 | 8 | 126 |
| 獨立 Release package | arm64／4 | 4 | 124 |

實測為 macOS 26.7／Xcode 27.0／Swift 6.4，三份產物均為 version
0.1.0／build 1、minos metadata 14.0；不代表已於 macOS 14 執行。
沒有啟動真實 Filicon App 或執行封裝腳本列印的 launch smoke 指令。

## 固定證據清單

證據使用 `.build/validation/attachment-ingest-coordination-` 前綴。
八份固定 manifests 共 **1412 筆 SHA-256 entries** 核對，含 766
份來源、七份 red／來源快照、125 個本批程序 artifacts、84 PNG、
376 個 bundle 檔案與 54 個主清單項目。只取明確指定的本批檔案與
程序目錄，不跨批次 glob，也不以 manifest 自身建立循環雜湊。

驗證器確認正式 red 產品只有觀測點與 callback，red 到 initial
green 只變更 Store，原 15 cases 完全相同；Core、App 與原生建置
皆使用相同的 766 份來源，提交前及提交後再次核對 manifests。
續接時確認所有 gate 已正常結束，保留已通過的結果，沒有重跑以
製造新結果，也未把歷史全套 App 結果混入本批驗收。

## 邊界

本批涵蓋同一 CAS root 且遵守協調的 Store／process。Root 鎖會延長
maintenance 等待時間；沒有新增公平性或吞吐量保證。原始路徑替換、
不同 CAS／index authority、未遵守 flock 的外部 writer、完整
transition generation 及雙 GUI App／跨主機仍有邊界。

所有重現都在暫存 sandbox，沒有改真實帳號、附件或檔案保護，也未
啟動真實 Filicon App。更早一次 data stage 的 corrupt 原因仍未確認；
真人 UI／VoiceOver、macOS 14 實機、外部帳號與公證仍待。48 項分類
維持 42 歷史 complete、五 partial、一不適用，整體仍為 partial。
