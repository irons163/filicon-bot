# Quota 預留完成額度與刪除前檢查驗收

接續 `731aa19`，ledger 計數器只剩一次持久化時，reserve 仍可把
最後一次用完；App operation 可能先寫入 SQLite，再無法 commit
quota。Retire 也可能在已知計數器不足時先刪 SQL，再無法移除 charge。
2026-10-26 的修正為 pending token 保留完成額度，並在 indexed
record 的 native 刪除前檢查當下容量。

## 重現與測試修復

正式 red 兩 methods／16 cases 共 **38 issues**，Core 四 cases
為 24 issues（0.019 秒），App 十二 cases 為 14 issues（0.221 秒），
terminal exit 1，產品與 baseline 完全相同。初版執行結果同為 38
issues；正式 red 前調整原上限 fixture，使它以修改後仍存在的
pending 數量表示最後可寫邊界，沒有修改新測試的預期行為。

更早兩份測試編譯失敗分別為漏掉 actor 呼叫的 await，以及參數
陣列的 UInt64 型別推斷；保留原 log 與快照，不計作產品重現。

## 為 pending token 保留一次完成

每次 persist 檢查修改後的狀態：可用的計數器步數須大於仍存在的
reservation 數量，才能消耗本次持久化步數。每個 pending token
因而保留一次 commit 或 release 的額度；新 reserve、remove 或
保留預留的 reconcile 不能用掉這些額度。

計數器已為 max 時沿用 corruptLedger；仍有數值但完成額度不足
時回 generationExhausted。失敗由既有 rollback 回復 memory，
ledger bytes 不變。重播與缺失項目的冪等路徑不新增持久化。

Retire 在清理前次預留後，先對已索引紀錄檢查當下的移除容量，
再重新檢查取消，才執行 native operation；若沒有 quota record，
remove 本身為冪等 no-op，不額外要求一次計數器步數。

這個刪除檢查是 preflight，不在等待 native operation 期間保留
counter slot，不能當成 SQLite 與 ledger 的原子交易。其他失敗
與等待期間容量改變仍沿用保守保留 charge 的既有處理。

## 十六個新情境

| 控制 | Cases | 核對 |
| --- | ---: | --- |
| 先 commit／release × 兩種 token 完成順序 | 4 | 兩個 pending 保留兩次完成額度；第三預留、peer remove、保留 pending 的 reconcile 拒絕且 bytes／usage 不變，原 token 仍可完成到 max |
| 剩餘 0／1／2 步 × perform／retire × indexed／unindexed | 12 | 真實 ConversationStore／SQLite 與 quota，已知不足時不執行 native 操作、無新預留，原資料與 peer 保留；足夠時 generation 與容量正常 |

正式 red 的測試完全不改，兩 methods／16 cases 全過，Core 為
0.020 秒、App 為 0.197 秒，terminal exit 0、零 issues。之前的
green 也通過；最後只整理 preflight API 註解，再重跑同一組測試。
產品與測試自最後 initial green 凍結。

## 正式回歸

FiliconTests **1185 Swift Testing methods／122 suites，加 16 XCTest**
全過（58.664 秒、terminal exit 0、零 issues），一個外部 live 方法
未啟用。七個既有雙 Swift 程序情境／14 個 worker 再次通過，12
個正常回報均 consoleLocked=false，兩個 holder 預期終止；125 個
本批程序 artifacts 核對共用 CAS／SQLite、owner、token 與容量。

相關 App **91 methods／七 suites** 全過（49.389 秒），84 PNG；
追加 foreground channel publication **六 methods／一 suite** 全過
（23.473 秒），56 PNG。本批相關 App 合計 **97 methods／八 suites、
140 PNG**，兩組方法互不重複，其餘 App suites 未重跑。另保存
八次正常 generation worker 的 40 個 artifacts，不計入 parent methods。

## 原生產物與固定證據

本批 Debug、雙架構 Release 與獨立 ad-hoc Release package 均建置
成功，deep strict 簽章、entitlements 與四個 executable 驗證通過。
Debug 為 arm64／四 slices；Release 為 arm64 與 x86_64／八 slices；
獨立 package 為 arm64／四 slices。含 hardened runtime 的 slices
依序為 0／8／4。三份 bundle 共 376 個檔案雜湊核對，
七語各 1822 keys／values 的 21 組 decoded maps 與來源相同。
建置 log 分別保留 8／14／6 條 warning。
macOS 14 為產物最低版本 metadata，未新增該版本實機執行結果。

原 gate 已完成 Core、App 與 Debug；原 Release log 尚未有成功
標記或 terminal exit 檔案，當時已無建置程序。保留該未完成 log、
原 gate log 與 continuation observation，使用同一組凍結來源及
DerivedData 接續完成 Release，再依序驗證 package 與 channel。
原 gate 未完成的原因未確認，成功結果以各階段正式 exit 與
resume gate 的 exit 0 核對。

證據使用 `.build/validation/quota-generation-headroom-` 前綴。
十份固定 manifests 共 **1551 筆 SHA-256 entries**，含 766 份
最終來源、37 份歷史與未完成建置紀錄、165 個兩類程序 artifacts、
140 PNG、376 個 bundle 檔案及 67 個主清單項目。來源與 manifests
在提交前／後再次核對，清單明列本批產物，沒有跨批次 glob 或
manifest 自身的循環雜湊。

驗證器確認 baseline 的 766 份雜湊逐一對應 `731aa19`，正式 red
產品與該提交相同；16 個新情境的測試在 red 與 green 之間完全
相同。產品與測試自最後 initial green 凍結，Core、兩組 App 與
原生產物使用相同來源。

## 驗收邊界

完成額度協調限同一 ledger actor 的合法 pending 狀態；過期或
authoritative reconcile 可依原規則退休 token，並非永久 claim。
不提供跨程序多 ledger 寫入交易、計數器重設或來源不可變快照。

所有極值只在暫存 fixture 建立，沒有改真實 ledger、quota 上限或
資料保護設定，也沒有啟動真實 App。更早一次 data stage corrupt
原因仍未確認；真人 UI／VoiceOver、macOS 14 實機、外部帳號與
公證仍待。整體 partial 與 48 項分類不變。
