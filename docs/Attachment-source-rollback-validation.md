# 附件來源變更後的索引與容量驗收

接續 `3668378`，以整合測試確認來源變更被拒絕後，Lifecycle
不新增 upload／owner，既有 SQLite 與 CAS 狀態保留；AppQuotaWriter
會釋放這次容量預留，同一個 writer 可成功重試。這批只補測試，
產品程式維持前批內容。

## 兩層錯誤處理

Lifecycle 的 quotaCheck 是容量檢查，本身沒有 StorageQuotaLedger
預留。Core 測試比較失敗前後的 blobs、uploads、usage、reference
count 與 CAS inventory，並以重新開啟的 SQLite repository 驗證。

App 測試明確使用 AppQuotaWriter 包住 Lifecycle stage，驗證通用
writer 的預留／釋放合約；不將它描述成 Composer 匯入已使用這個
wrapper。重新開啟 quota ledger 後，失敗的 record 與 reservation
不存在，無關 settings record 與容量保留，同一個 writer 重試可提交。

## 三十二個情境

| 控制 | Cases | 核對 |
| --- | ---: | --- |
| 兩時點 × 五種既有狀態 × 兩種變更 | 20 | 第一個 chunk 後／安裝前；空、未索引 CAS、staged token、owner、quarantined；同長度改寫／截短；失敗不動既有權限與 bytes，修復來源後 stage／commit／read 正常 |
| 兩時點 × 三種既有狀態 × 兩種變更 | 12 | 空、owner、quarantined；重新開啟 ledger／SQLite，核對無多餘預留或新 record、peer charge 保留、同 writer 成功重試 |

資料跨 256 KiB 邊界。注入變更後使用明確不同的 mtime；沿用
前批長度與 mtime 偵測的範圍，不提供不可變來源快照。

## 負向控制與正常版本

只暫時移除前批安裝前的來源檢查，保留其他產品程式及新的測試。
32 cases 的負向控制回報 **158 issues**，Core 68（0.234 秒）、
App 90（0.270 秒），terminal exit 1。這是刻意關閉既有修正的
控制，不是本批發現的新產品缺陷。

還原 Store 至前批完全相同的 bytes，原測試不改，32 cases 全過；
Core method 0.196 秒、App method 0.166 秒，兩個 Swift Testing
runners 共兩 methods／兩 suites、terminal exit 0、零 issues。
正式回歸的 766 份來源與此 initial green 相同，之後只更新文件與
忽略的驗收工具，沒有再修改產品或測試。

## 核心與原生產物

FiliconTests **1183 Swift Testing methods／122 suites，加 16 XCTest**
全過（58.349 秒、terminal exit 0、零 issues），一個外部 live 方法
未啟用。七個既有雙 Swift 程序情境／14 個 worker 再次通過，12
個正常回報均 consoleLocked=false，兩個 holder 預期終止；125 個
程序 artifacts 核對共用 CAS／SQLite、owner、token 與容量。

相關 App **84 methods／七 suites** 全過（43.890 秒），84 PNG；
追加 foreground channel publication **六 methods／一 suite** 全過
（23.318 秒），56 PNG。本批相關 App 合計 **90 methods／八 suites、
140 PNG**，兩組方法互不重複，其餘 App suites 未重跑。

本批沒有重跑原生建置。472 份非 Tests 的產品／建置輸入雜湊與
`3668378` 完全相同；沿用前批 Debug、雙架構 Release 與獨立
ad-hoc Release package，逐項核對三份 bundle 共 376 個檔案雜湊。
前批簽章、資源、架構與七語各 1822 keys／values 的 21 組 decoded
maps 結果沿用，沒有宣稱為新建置或新的 macOS 14 執行結果。

## 固定證據清單

證據使用 `.build/validation/attachment-source-rollback-` 前綴。九份
固定 manifests 共 **1465 筆 SHA-256 entries** 核對，含 766 份
正式來源、九份負向控制／還原快照、125 個本批程序 artifacts、140
PNG、376 個沿用 bundle 檔案及 49 個主清單項目。來源及清單在
提交前／後再次核對，只取明確列出的本批檔案與三份沿用產物，
沒有跨批次 glob 或 manifest 自身的循環雜湊。

驗證器確認只有兩個 Tests 檔案改變；負向控制只移除前批來源檢查，
還原後產品與 baseline 完全相同。相同的 32 cases 轉為通過，正式
Core 與兩組 App 均使用相同 766 份來源。沿用原生結果由 472 份
產品／建置輸入的內容雜湊證明，沒有將歷史測試結果混作本批通過。

## 驗收邊界

沒有修改或擴大來源變更的偵測規則；保留相同大小／mtime 的改寫、
最後檢查後的寫入及來源快照仍沿用前批邊界。本批沒有模擬 quota
release 本身的持久化失敗，也不將通用 wrapper 測試當成真實 GUI
匯入或外部帳號驗收。

所有重現只在暫存 sandbox，沒有改真實帳號／附件或啟動真實 App。
更早一次 data stage corrupt 原因仍未確認；真人 UI／VoiceOver、
macOS 14 實機、外部帳號與公證仍待。整體 partial 與 48 項分類不變。
