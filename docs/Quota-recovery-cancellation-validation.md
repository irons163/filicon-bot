# 預留清理恢復後的取消驗收

接續 `f3bde0a`，AppQuotaWriter 會等待前次失敗預留的清理，但等待
返回後沒有重新檢查取消狀態。2026-10-25 的修正讓 perform 與
retire 在恢復清理後、執行新操作前再次檢查取消，保留進入時已取消
而用於寫入終止狀態的既有例外。

## 等待期間取消重現

正式 red 三 methods／23 cases 回報 **18 issues**（0.385 秒、
terminal exit 1），產品與 baseline 完全相同。失敗都來自清理等待
期間取消後仍執行了新 operation，導致錯誤型別、操作記錄或 ledger
狀態不符。正常、進入前已取消及另一 writer 預留控制在原程式即通過。

先使原 operation 失敗，並注入 release 在持久化前失敗，留下
writer 自己的 pending token。下一次操作清理此 token 時，在
atomic rename 前或 release 持久化後暫停，取消任務，再讓清理返回。
這兩個控制點涵蓋清理實際生效前後，沒有修改 ledger 的故障模型。

## 清理返回後的取消檢查

Perform 與 retire 各增加一次 Task.checkCancellation，條件仍為
`!allowsCancelledCleanup`。等待期間新收到取消的任務會在清理成功
後回 CancellationError；不建立新的預留、不執行新的 operation，
原 committed record 保留，同筆 permit 最後釋放以供正常重試。

進入 writer 時已取消的呼叫沿用原例外，可保存 native 終止狀態。
Retire 仍保留其 UUID 退休限制；取消退休後可重試 retire，不會重新
開放該 UUID 的 perform。前次清理已成功時，不重建其舊預留。

正式 red 的測試完全不改，三 methods／23 cases 全過（0.460 秒、
terminal exit 0、零 issues）；產品及測試自 initial green 凍結。

## 二十三個情境

| 控制 | Cases | 核對 |
| --- | ---: | --- |
| 兩個 release 時點 × perform／retire × 三種取消狀態 | 12 | 無取消、等待中取消、進入前已取消；重新開啟 ledger 核對狀態、預留與 generation，取消後可正常重試，peer token 仍可提交 |
| 舊 token 已釋放／過期 × 另一 writer 同筆預留 | 2 | 另一 AppQuotaWriter 使用同 ledger，持有同 identity 的新預留；舊 token 清理不可刪除它，原 writer 回 reservationConflict，peer 完成後原 writer 可重試 |
| 前批失敗釋放恢復控制 | 9 | 一次／連續兩次持久化前失敗、持久化後錯誤，搭配 perform／retire／排隊寫入恢復規則維持 |

測試只使用暫存 ledger、受控 semaphore 與 operation probe，沒有
刪除真實對話或帳號資料。另一 writer 使用相同 ledger actor；本批
不將它描述成跨程序或兩份獨立 ledger 的協調。

## 正式回歸

FiliconTests **1183 Swift Testing methods／122 suites，加 16 XCTest**
全過（59.495 秒、terminal exit 0、零 issues），一個外部 live 方法
未啟用。七個既有雙 Swift 程序情境／14 個 worker 再次通過，12
個正常回報均 consoleLocked=false，兩個 holder 預期終止。本批
125 個程序 artifacts 核對共用 CAS／SQLite、owner、token 與容量。

相關 App **87 methods／七 suites** 全過（47.325 秒），84 PNG。
追加 foreground channel publication **六 methods／一 suite** 全過
（25.209 秒），56 PNG；本批相關 App 合計 **93 methods／八 suites、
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

證據使用 `.build/validation/quota-recovery-cancellation-` 前綴。九份
固定 manifests 共 **1477 筆 SHA-256 entries** 核對，含 766 份
來源、七份 red／來源快照、125 個本批程序 artifacts、140 PNG、
376 個 bundle 檔案及 63 個主清單項目。僅取明確列出的本批檔案
與產物，沒有跨批次 glob 或 manifest 自身的循環雜湊。

驗證器確認 red 產品與 baseline 相同，red 到 initial green 只改
StartupCoordinator，正式 23 cases 的測試完全相同。Core、兩組
App 與三份建置均使用相同的凍結來源，來源與 manifests 在提交
前／後再次核對，沒有將歷史測試結果混作本批通過。

## 驗收邊界

本批只補恢復清理返回後的取消檢查，沒有宣稱涵蓋 reserve／commit
所有非同步邊界。Token 恢復仍限同一 writer 的記憶體；跨程序重啟、
持續的檔案系統錯誤與來源不可變快照沿用既有邊界。

沒有修改 quota 上限、ledger 持久化、資料保護設定或真實帳號資料。
更早一次 data stage corrupt 原因仍未確認；真人 UI／VoiceOver、
macOS 14 實機、外部帳號與公證仍待。整體 partial 與 48 項分類不變。
