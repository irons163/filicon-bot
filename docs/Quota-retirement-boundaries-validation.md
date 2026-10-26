# Quota 寫入與退休邊界驗收

接續 `4d9e5dd`，以整合測試確認對話退休在預留清理、reserve、
commit 的等待期間仍遵守同筆寫入順序。現有產品流程全部通過，
本批只補測試與驗收紀錄，產品程式維持前批內容。

## 六個等待時點與刪除重試

恢復清理的 atomic rename 前／release 持久化後、reserve 的 rename
前／預留持久化後，以及 commit 的 rename 前／提交持久化後，
各搭配刪除成功、SQL 前失敗、SQL 後失敗，共 18 cases。

儲存尚未執行時收到退休，原操作與已排隊的儲存皆被拒絕；commit
已開始時則完成已接受的 SQLite 寫入與容量記錄，再讓退休刪除。
刪除前會讀取實際 ConversationStore，確認其版本符合上述順序。

刪除失敗時保留 charge 與 UUID 的退休限制，新的 perform 仍被
拒絕，重試 retire 後刪除與 quota 清理完成。另一個事先取得舊
inventory 的掃描，在刪除與重試完成後才返回，不得恢復已刪除
對話的 charge。Peer 對話與 charge 皆保留。

## 負向控制與正常版本

只暫時移除 perform 的三處退休檢查，保留其他產品及新測試，
42 cases 的負向控制回報 **110 issues**（2.787 秒、terminal exit 1）。
原 log 有 109 行 recorded an issue，保留 runner 回報的 110，不將
兩者混算。失敗均屬新退休情境，另外兩個取消控制方法仍通過。

還原 StartupCoordinator 至前批完全相同的 bytes，原測試不改，
三 methods／42 cases 全過（2.840 秒、terminal exit 0、零 issues），
其中新 method 18 cases 為 2.340 秒。這是刻意關閉既有檢查的控制，
不是本批發現的新產品缺陷。正式回歸使用同一組凍結來源。

## 四十二個情境

| 控制 | Cases | 核對 |
| --- | ---: | --- |
| 六個等待時點 × 三種刪除結果 | 18 | 實際 ConversationStore／SQLite、舊排隊儲存、新儲存、quota generation 與容量、刪除重試、舊 inventory 返回、peer 保留 |
| 前批 reserve／commit 取消 | 12 | 預留期間取消拒絕新儲存，提交期間取消仍記錄已接受資料的容量 |
| 前批恢復清理取消 | 12 | 清理返回後取消拒絕新 operation，進入前已取消的終止清理例外維持 |

測試使用暫存資料、受控 semaphore、actor gate 與 operation probe；
沒有刪除真實對話或帳號資料。

## 核心與原生產物

FiliconTests **1183 Swift Testing methods／122 suites，加 16 XCTest**
全過（58.421 秒、terminal exit 0、零 issues），一個外部 live 方法
未啟用。七個既有雙 Swift 程序情境／14 個 worker 再次通過，12
個正常回報均 consoleLocked=false，兩個 holder 預期終止；125 個
本批程序 artifacts 核對共用 CAS／SQLite、owner、token 與容量。

相關 App **89 methods／七 suites** 全過（46.822 秒），84 PNG；
追加 foreground channel publication **六 methods／一 suite** 全過
（23.258 秒），56 PNG。本批相關 App 合計 **95 methods／八 suites、
140 PNG**，兩組方法互不重複，其餘 App suites 未重跑。

本批沒有重跑原生建置。472 份非 Tests 的產品／建置輸入與
`4d9e5dd` 相同，沿用其 Debug、雙架構 Release 與獨立 ad-hoc
Release package，核對三份 bundle 共 376 個檔案雜湊。前批簽章、
資源、架構及七語各 1822 keys／values 的 21 組 decoded maps
結果沿用，不宣稱為新建置或新的 macOS 14 執行結果。

## 固定證據清單

證據使用 `.build/validation/quota-retirement-boundaries-` 前綴。九份
固定 manifests 共 **1464 筆 SHA-256 entries** 核對，含 766 份
正式來源、八份負向控制／還原快照、125 個本批程序 artifacts、140
PNG、376 個沿用 bundle 檔案及 49 個主清單項目。來源與 manifests
在提交前／後再次核對，僅取明確列出的本批檔案與三份沿用產物，
沒有跨批次 glob 或 manifest 自身的循環雜湊。

驗證器確認只有一個 Tests 檔案改變；負向控制只移除 perform 的
三處退休檢查，還原後產品與 baseline 完全相同。相同的 42 cases
轉為通過，正式 Core 與兩組 App 使用同一組凍結來源；472 份產品
輸入的雜湊證明原生產物可沿用，沒有混入歷史測試通過結果。

## 驗收邊界

本批沒有修改或擴大產品的退休、取消、token 恢復規則。使用同一
writer 與 ledger actor，不將受控等待情境描述成所有非同步交錯或
跨程序協調的保證；原來源快照與程序重啟邊界維持。

沒有啟動真實 App。更早一次 data stage corrupt 原因仍未確認；
真人 UI／VoiceOver、macOS 14 實機、外部帳號與公證仍待。
整體 partial 與 48 項分類不變。
