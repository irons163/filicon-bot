# Quota 紀錄 generation 上限驗收

接續 `7775973`，ledger 接受 generation 為 UInt64.max 的合法紀錄，
但 AppQuotaWriter 直接以 current + 1 產生下一版本，可能觸發算術
溢位。2026-10-26 的修正先檢查是否還有可用 generation；到達
上限時回 generationExhausted，保留原紀錄，仍允許刪除與其他寫入。

## 隔離子程序重現

在產品只加入尚未使用的 generationExhausted error case 後，使用
原 AppQuotaWriter 執行正式 red。一個 method／八 cases 回報
**一 issue**（0.847 秒、terminal exit 1）：max／perform 子程序
因 signal 5 終止，沒有 response，父測試程序繼續並完成其他七個
情境。子程序 log 未輸出算術溢位 stack trace，原因由未檢查的
current + 1 與這個極值控制定位，不宣稱取得了該診斷文字。

使用真實 xcrun xctest 選定 worker class，子程序環境只允許固定
PATH、request 路徑與既有測試所需的白名單鍵。每個 child 有
15 秒退出上限與自己的 log／request／exit／response；只終止本次
擁有的程序。Parent 的 worker suite 平時不啟用，不把子程序的
XCTest 計入 parent methods。

初步版本 red 為一 issue（1.071 秒）、green 為零 issues（0.706 秒）。
最後檢查補強 parent：非零退出已記錄失敗後才返回；正常退出若
缺少 response，必須讀取失敗，不能直接略過。補強後重新執行
red／green 與完整核心／相關 App，保留先前 logs 與 artifacts，
不把初步結果混入最終方法數。

## 上限前拒絕遞增

讀取同筆已提交 generation 後，在加一之前檢查 current < max，
否則拋 StorageQuotaError.generationExhausted。檢查位於建立新
reservation token 與 operation 之前；既有 permit 的 defer 仍會
執行，讓同 writer 可 retire 此紀錄，接著寫入另一個 identity。

不重設或環繞 generation，不把合法最大值紀錄當成損壞 ledger。
Ledger 本身的格式、上限驗證與 global ledgerGeneration 既有檢查
維持；這批處理的是 record generation 的 writer 遞增。

正式 red 的測試完全不改，八 cases 全過（0.667 秒、terminal exit
0、零 issues），所有 child 均正常回報；產品與測試自 initial green 凍結。

## 八個情境

| 控制 | Cases | 核對 |
| --- | ---: | --- |
| 缺失／1／max-1／max × perform／retire | 8 | 缺失可建立 generation 1，1 可遞增，max-1 可寫至 max；max 寫入回型別錯誤、不執行 operation，原 bytes／usage 不變；retire 可移除，peer 保留、無預留殘留、同 writer 可繼續 |

每個 worker 用正式 reconcile 建立可驗證的 ledger，再重新開啟
檢查結果。最大值只在暫存測試資料中建立，沒有改真實使用者 ledger。

## 正式回歸

FiliconTests **1183 Swift Testing methods／122 suites，加 16 XCTest**
全過（63.222 秒、terminal exit 0、零 issues），一個外部 live 方法
未啟用。七個既有雙 Swift 程序情境／14 個 worker 再次通過，12
個正常回報均 consoleLocked=false，兩個 holder 預期終止；125 個
本批程序 artifacts 核對共用 CAS／SQLite、owner、token 與容量。

Generation worker 在補強前後的 red、initial green 與 App 回歸
共啟動 48 次，46 次正常回報，兩次 red 的 max／perform 為預期
重現的 signal 5；保存 238 個固定 artifacts。每階段八個情境，
不將 child XCTest 計入 parent methods 或重複計為本批通過方法。

相關 App **90 methods／七 suites** 全過（63.988 秒），84 PNG。
追加 foreground channel publication **六 methods／一 suite** 全過
（44.393 秒），56 PNG；本批相關 App 合計 **96 methods／八 suites、
140 PNG**，兩組方法互不重複，其餘 App suites 未重跑。

Debug、雙架構 Release 與獨立 ad-hoc Release package 的建置及
正式 verify 均通過，terminal exit 0。建置在 parent 回報檢查補強前
完成；補強只改 Tests，472 份產品／建置輸入雜湊完全相同，未重建
產品。Deep strict 簽章、entitlements、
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

證據使用 `.build/validation/quota-generation-limit-` 前綴。十三份
固定 manifests 共 **2025 筆 SHA-256 entries** 核對，含 766 份
最終來源、46 份歷史紀錄／來源快照、488 個兩類程序 artifacts、
280 PNG、376 個 bundle 檔案與 69 個主清單項目。程序 artifacts
分為兩輪 Lifecycle 各 125 個與 generation 的 238 個；PNG 分為
兩輪各 140 張，不重複計入最終通過方法，也不將 red crash 當成通過。

驗證器確認 red writer 與 baseline 相同，ledger 只宣告未使用的
新 error case；red 到 initial green 只改 StartupCoordinator，
正式八 cases 測試完全相同。最終 Core 與兩組 App 使用相同的
766 份凍結來源；三份建置的 472 份產品輸入與最終版本相同。
來源與 manifests 在提交前／後再次核對；僅取明確列出
的本批檔案與產物，沒有跨批次 glob 或 manifest 自身的循環雜湊。

## 驗收邊界

到達上限的同筆紀錄不再接受更高 generation；本批不提供自動
遷移、重編號或跨 writer 修復。來源不可變快照與跨程序恢復仍
沿用既有邊界，沒有修改 quota 上限或資料保護設定。

沒有啟動真實 App。更早一次 data stage corrupt 原因仍未確認；
真人 UI／VoiceOver、macOS 14 實機、外部帳號與公證仍待。
整體 partial 與 48 項分類不變。
