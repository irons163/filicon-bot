# 附件檔案系統錯誤分類驗收（2026-10-24）

接續 `aaef5a7` 的跨程序診斷，獨立重現 CAS 權限拒絕被誤報為內容
損壞。這確認了一項錯誤分類問題，沒有證據可將先前首次 data 入口的
失敗直接歸因於權限、檔案保護或系統鎖定；該次原因仍未確認。

## 重現與修正

以暫存 CAS 的 chmod 控制實際系統呼叫失敗，不替換系統呼叫的回傳值。
五個 methods／26 cases 在原產品碼回報 26 issues（0.200 秒），均為
預期 EACCES 的分類檢查失敗；既有狀態保留與恢復權限後重試檢查通過。
初版測試將 GC report 誤作整數比較而編譯失敗，原日誌及來源另行保存，
修正為 report.deleted 後才進行正式 red。

只改 AttachmentStore 的共同 descriptor 路徑：open／mkdir／stat、
flock、rename 與 unlink 失敗保留 POSIX error code；FileHandle 讀取
失敗直接傳遞原錯誤。ELOOP／ENOTDIR 仍代表不安全 CAS 結構，維持
corrupt；非 regular file、長度、容量與完整 SHA-256 不符的拒絕不變。
ENOENT、EINTR 重試與獨占搬移競爭處理也保留原有語意。

未改測試的正式 red cases 在修正後全過（0.288 秒、零 issues）。
產品及測試自 initial green 凍結，兩份變更為 AttachmentStore 與
AttachmentLifecycleTests；沒有新增自動重試或降低檔案保護選項。

## 狀態與恢復驗證

| 情境 | Cases | 核對結果 |
| --- | ---: | --- |
| Commit，active／quarantine × root／shard／blob | 6 | 重開 SQLite 後原 token、metadata、stagedAt、容量保留，沒有 owner；恢復權限後同一 token 可 commit 並精確讀取 |
| Data／file／prepared stage × root／shard／blob | 9 | ingest 後、登錄前拒絕，不留下 upload、owner 或 blob row；恢復權限後正常 stage＋commit |
| 新引用，active／quarantine × root／shard／blob | 6 | preflight 後的權限失敗不建立 owner 或 blob row；恢復權限後成功新增及讀取 |
| Quarantine／restore × 無目的地／無法讀取目的地 | 4 | 不刪除恢復所需來源或無法驗證的目的地；恢復權限後完成搬移，內容相同 |
| GC 的 quarantine shard 不可寫 | 1 | unlink 回 EACCES，SQL rollback 保留 state、deadline 及容量；重開 repository 後可重試刪檔與退休 index |

原產品已保留上述可恢復狀態；本批修正的是對外錯誤分類，沒有將原本
通過的 token／SQL 保留檢查描述成新修復的資料遺失問題。

## 完整回歸與原生產物

FiliconTests **1155 Swift Testing methods／122 suites，加 16 XCTest**
全過（54.590 秒），terminal exit 0、零 issues，一個外部 live 方法
未啟用。相關 App **83 methods／七 suites** 全過（47.004 秒），保存
84 PNG／hashes；其他 App suites 未重跑。兩次回歸的 766 份來源與
initial green 相同，產品及測試未在驗收中途變動。

既有 commit／stage／reference 的損壞、截短、symlink、FIFO／目錄、
容量及串流邊界檢查均通過。跨程序七個情境也再次通過，固定保存
125 個 artifacts；14 個 Swift worker 中，12 個正常回報、兩個預期
終止，核對共用 CAS／SQLite、owner、token、內容與最終容量。
正常回報皆為 consoleLocked=false，這只描述本次測試環境。

Debug／雙架構 Release 與獨立 ad-hoc Release package 均重新建置，
terminal exit 0，正式 verify、deep strict 簽章、entitlements、資源及
架構檢查全過；七語各 1822 keys／values、21 組 decoded maps 與來源
相同。三份 build logs 的 warning lines 分別為 8／14／6。

| 新建 bundle | 架構／切片 | Hardened runtime 切片 | Regular files |
| --- | --- | ---: | ---: |
| Xcode Debug | arm64／4 | 0 | 126 |
| Xcode Release | arm64＋x86_64／8 | 8 | 126 |
| 獨立 Release package | arm64／4 | 4 | 124 |

首輪 Release 在續接時已無執行中的建置程序，原日誌沒有成功摘要或
結束碼；原件與來源 hashes 保存，不計為成功驗收。正式 Release 改用
新的 DerivedData 從頭建置，沒有覆寫首輪原始日誌。Debug、核心與
App 已完成的驗證保留，不重跑以製造新結果。

實測環境為 macOS 26.7／Xcode 27.0／Swift 6.4；bundle version 0.1.0／
build 1、minos metadata 14.0，不代表已於 macOS 14 執行。驗收沒有
啟動真實 Filicon App 或執行封裝腳本所列印的 launch smoke 指令。

## 固定證據清單

證據使用 `.build/validation/attachment-access-errors-` 前綴。八份固定
manifests 共 **1421 筆 SHA-256 entries** 核對：766 份來源、15 份歷史
失敗及中斷原件、125 個本批程序 artifacts、84 PNG、376 份 bundle
檔案與 55 份主清單項目。清單只取明確指定的本批檔案及程序目錄，
不跨批次 glob，也不以 manifest 自身建立循環雜湊。

驗證器確認正式 red 的測試與最終版本相同，red 到 initial green
只變更 Store，initial green 到最終回歸的 766 份來源完全相同。提交前
及提交後再次核對所有 manifests，保留編譯失敗、未完成 Release 與
先前未定位 data 失敗的邊界，沒有把重試成功當成原始原因已被確認。

## 範圍與未確認事項

本批權限拒絕驗證針對 Lifecycle 使用的共同 descriptor 能力，未宣稱
重現 macOS 檔案保護的鎖定行為、裝置 I/O 故障或所有資源耗盡類型。
其他 ingest／直接讀取 API 的既有錯誤處理不在本次變更範圍。

原始 data 入口失敗仍保留為未確認事件。真人 UI／VoiceOver、macOS 14
實機、外部帳號與公證仍待；48 項分類維持 42 歷史 complete、五 partial、
一不適用，整體仍為 partial。
