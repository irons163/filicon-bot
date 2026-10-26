# Quota ledger 計數器上限驗收

接續 `c06f8ca`，以測試確認 global ledgerGeneration 到達上限時，
各修改操作不會留下部分狀態。現有 persist 上限檢查與 rollback
全部通過，本批只補測試與文件，產品程式維持前批內容。

## 最後一次寫入與後續拒絕

以正式 API 建立 committed peer／target 與 pending reservation，
只在暫存 fixture 將 JSON 的 ledgerGeneration 改為 max-1 或 max。
使用明確的整數文字替換與唯一欄位檢查，避免把 UInt64.max 經過
浮點數轉換。新 ledger 載入後須讀到完整的精確值。

Reserve、commit、release、remove、reconcile 五種操作各檢查
最後一次可成功的修改，以及計數器已耗盡時的拒絕，共十個情境。
max-1 可寫到 max，下一次新修改回既有 corruptLedger；記憶體
usage／records 與重新開啟的 ledger 相同，拒絕時原檔 bytes 不變。

已有 reservation／completed token 的重播、缺失 release／remove
等不需持久化的冪等路徑維持可讀。這是 global ledger 計數器，
不同於前批單筆 record generation 的 generationExhausted 錯誤。
本批不新增遷移、重編號或計數器重設。

## 負向控制與正常版本

只暫時移除五個修改方法的 state rollback，保留 persist 的上限
檢查，負向控制三 methods／17 cases 回報 **48 issues**（0.063 秒、
terminal exit 1）。可見失敗修改殘留在記憶體、與磁碟及重播狀態
不一致；沒有關閉上限檢查而製造整個 runner 的溢位崩潰。

還原 StorageQuota 至前批完全相同的 bytes，原測試不改，三
methods／17 cases 全過（0.071 秒、terminal exit 0、零 issues）。
17 個情境含十個新上限 cases、六個既有持久化失敗 cases 與一個
普通 token 重播 method；log 的 parameterized case lines 為 16，
不把普通 method 漏掉或重複計數。

## 十個新上限情境

| 控制 | Cases | 核對 |
| --- | ---: | --- |
| 五種修改 × max-1／max | 10 | 最後一次合法提交、上限拒絕、usage／records／bytes 回復、peer 保留、既有 receipt／reservation 重播、缺失項目冪等操作、無暫存殘留 |

所有操作只在暫存 quota fixture，沒有改真實使用者 ledger。

## 核心與原生產物

FiliconTests **1184 Swift Testing methods／122 suites，加 16 XCTest**
全過（58.202 秒、terminal exit 0、零 issues），一個外部 live 方法
未啟用。七個既有雙 Swift 程序情境／14 個 worker 再次通過，12
個正常回報均 consoleLocked=false，兩個 holder 預期終止；125 個
本批程序 artifacts 核對共用 CAS／SQLite、owner、token 與容量。

相關 App **90 methods／七 suites** 全過（46.000 秒），84 PNG；
追加 foreground channel publication **六 methods／一 suite** 全過
（23.699 秒），56 PNG。本批相關 App 合計 **96 methods／八 suites、
140 PNG**，兩組方法互不重複，其餘 App suites 未重跑。另保存
八次正常 generation worker 的 40 個 artifacts，不計入 parent methods。

本批沒有重跑原生建置。472 份非 Tests 的產品／建置輸入與
`c06f8ca` 相同，沿用其 Debug、雙架構 Release 與獨立 ad-hoc
Release package，核對三份 bundle 共 376 個檔案雜湊。前批簽章、
資源、架構及七語各 1822 keys／values 的 21 組 decoded maps
結果沿用，不宣稱為新建置或新的 macOS 14 執行結果。

## 固定證據清單

證據使用 `.build/validation/quota-ledger-counter-limit-` 前綴。十份
固定 manifests 共 **1507 筆 SHA-256 entries** 核對，含 766 份
最終來源、八份負向控制／還原快照、165 個兩類程序 artifacts、
140 PNG、376 個沿用 bundle 檔案及 52 個主清單項目。來源與
manifests 在提交前／後再次核對，僅取明確列出的本批檔案與產物，
沒有跨批次 glob 或 manifest 自身的循環雜湊。

驗證器確認只有一個 Tests 檔案改變；負向控制只移除五處 rollback，
還原後產品與 baseline 完全相同。相同的 17 情境轉為通過，正式
Core 與兩組 App 使用同一組凍結來源；472 份產品輸入的雜湊證明
原生產物可沿用，沒有混入歷史測試通過結果。

## 驗收邊界

本批確認既有規則，不擴大產品保證。global ledger 計數器耗盡後
需要持久化的操作仍會被拒絕；沒有自動復原或承諾跨程序多 writer
的交易。Token 恢復與來源不可變快照沿用既有邊界。

沒有啟動真實 App。更早一次 data stage corrupt 原因仍未確認；
真人 UI／VoiceOver、macOS 14 實機、外部帳號與公證仍待。
整體 partial 與 48 項分類不變。
