# Quota 預留返回後的取消驗收

接續 `6e6cd8a`，AppQuotaWriter 在 reserve 返回後只檢查退休狀態，
沒有重新檢查取消，預留等待期間取消的任務仍可能開始新儲存。
2026-10-26 的修正在 reserve 返回後、新 operation 前補上取消檢查。
儲存已完成時，quota commit 仍須記錄其容量，避免漏記已寫入資料。

## 預留期間取消重現

正式 red 四 methods／35 cases 回報 **16 issues**（0.709 秒、
terminal exit 1），產品與 baseline 完全相同。失敗均來自 reserve
等待期間取消後仍儲存，導致取消錯誤、operation probe、重新開啟
的 SQLite 對話、quota generation 或容量不符。

Reserve 的 atomic rename 前與預留持久化後各設受控等待，取消後
繼續，確保涵蓋預留實際生效前後。Commit 的對應控制則在 SQLite
儲存完成後等待，取消時原程式仍正確完成 quota 記錄，作為控制。

## 新儲存前再次檢查

Perform 在 reserve 返回、退休檢查之後新增一次條件式
Task.checkCancellation，沿用 `!allowsCancelledCleanup`。
等待期間取消的任務回 CancellationError，透過既有 catch 釋放
自己已建立的預留，不呼叫 operation；原 SQLite、quota record、
peer charge 與 generation 保留，之後同 writer 可正常重試。

進入 writer 時已取消、用於 native 終止狀態的例外維持。沒有在
operation 已完成後新增取消拒絕，因此 quota commit 等待中取消
仍完成已儲存資料的計費，SQLite 與 quota 同時保留新版本。

正式 red 的測試完全不改，四 methods／35 cases 全過（0.704 秒、
terminal exit 0、零 issues）；產品及測試自 initial green 凍結。

## 三十五個情境

| 控制 | Cases | 核對 |
| --- | ---: | --- |
| reserve／commit 的兩個持久化時點 × 三種取消狀態 | 12 | 無取消、等待中取消、進入前已取消；實際 ConversationStore upsert，重新開啟 SQLite 與 ledger，核對內容、peer、generation、容量與預留；reserve 拒絕後同 writer 重試正常 |
| 前批恢復清理取消與另一 writer 控制 | 14 | 清理等待取消後不執行新操作、已取消終止清理例外，以及另一 writer 同筆預留保留 |
| 前批失敗釋放恢復 | 9 | 持久化前一次／連續失敗與持久化後錯誤，搭配 perform／retire／排隊恢復 |

測試使用暫存 ConversationStore、SQLite 與 quota ledger，以及
受控 semaphore；沒有寫入真實對話或帳號資料。

## 正式回歸

FiliconTests **1183 Swift Testing methods／122 suites，加 16 XCTest**
全過（57.910 秒、terminal exit 0、零 issues），一個外部 live 方法
未啟用。七個既有雙 Swift 程序情境／14 個 worker 再次通過，12
個正常回報均 consoleLocked=false，兩個 holder 預期終止。本批
125 個程序 artifacts 核對共用 CAS／SQLite、owner、token 與容量。

相關 App **88 methods／七 suites** 全過（43.593 秒），84 PNG。
追加 foreground channel publication **六 methods／一 suite** 全過
（23.389 秒），56 PNG；本批相關 App 合計 **94 methods／八 suites、
140 PNG**，兩組方法互不重複，其餘 App suites 未重跑。

Debug、雙架構 Release 與獨立 ad-hoc Release package 的建置及
正式 verify 均通過，terminal exit 0。Deep strict 簽章、entitlements、
資源、架構及七語各 1822 keys／values 的 21 組 decoded maps 通過；
三份 build logs 的 warning lines 分別為 8／14／6。

| 新建 bundle | 架構／切片 | Hardened runtime 切片 | Regular files |
| --- | --- | ---: | ---: |
| Xcode Debug | arm64／4 | 0 | 126 |
| Xcode Release | arm64＋x86_64／8 | 8 | 126 |
| 獨立 Release package | arm64／4 | 4 | 124 |

實測為 macOS 26.7／Xcode 27.0／Swift 6.4，version 0.1.0／build 1，
minos metadata 14.0。沒有啟動真實 App；不代表已在 macOS 14 執行。

## 固定證據清單

證據使用 `.build/validation/quota-reservation-cancellation-` 前綴。
九份固定 manifests 共 **1477 筆 SHA-256 entries** 核對，含 766
份來源、七份 red／來源快照、125 個本批程序 artifacts、140 PNG、
376 個 bundle 檔案及 63 個主清單項目。僅取明確列出的本批檔案
與產物，沒有跨批次 glob 或 manifest 自身的循環雜湊。

驗證器確認 red 產品與 baseline 相同，red 到 initial green 只改
StartupCoordinator，正式 35 cases 的測試完全相同。Core、兩組
App 與三份建置均使用相同的凍結來源，來源與 manifests 在提交
前／後再次核對，沒有將歷史測試結果混作本批通過。

## 驗收邊界

本批只新增 reserve 返回後的取消檢查；不是對任意時間點的強制
中止，也不回滾已完成的 native 儲存。恢復 token 仍限同一 writer
記憶體，跨程序與持續檔案系統錯誤沿用既有邊界。

沒有修改 quota 上限、ledger 持久化或資料保護設定，沒有啟動真實
App。更早一次 data stage corrupt 原因仍未確認；真人 UI／VoiceOver、
macOS 14 實機、外部帳號與公證仍待。整體 partial 與 48 項分類不變。
