# 配額 authority 不可用時的原生保存與刪除（2026-10-15）

## 問題與修正

基線 `3f9ea49` 的 ledger 初始化以 try? 處理，失敗後 quotaWriter 為 nil。
persistOrThrow／quotaWrite 直接執行 storage operation，聊天 rename 或 agent
建立仍能落盤；delete 亦直接退休 projection／刪除 SQL／清理附件與意圖，
略過 quota removal。reconcileQuota 無聲返回，沒有提供 unavailable 訊息。

現在保存與 quotaWrite 的 nil 分支回報 StorageQuotaError.corruptLedger，
不執行 operation。delete 先保存原 UUID／title／binding 的持久意圖，再回報
quota unavailable，保留原 canonical／projection／附件與 Retry。正常 writer
仍先退休 UUID、等待 active saves，再於 operation 內 enqueue，原 fence 未改。
reconcileQuota 的 nil 情境沿用 quotaMessage／startupBanner／errorMessage。
沒有重設、覆寫或自行取代壞 ledger；來源修復後須重新建立模型才能取得 writer。

## 重現與測試

正式 red 的產品 Sources 相對基線零差異。兩 methods／八 cases、兩 suites，
terminal exit 1、28 issues（2.990 秒）：rename／agent create × 無效 JSON／
ledger path 是 directory，另 bound／unbound deletion × 同兩種錯誤。
真正 SQLite／JSON 顯示保存繞過配額、刪除原 history／projection 並移除意圖。

只修改 AppModel 的 initial green：兩 methods／八 cases、兩 suites 全通過
（0.228 秒），兩份原 test source 與完整比對未改。壞 ledger 或其 directory
evidence bytes、完整 original／peer history 保留，deletion intent 可持久重試。

新增共五 methods／20 cases，focused v1 六 methods／三 suites／21 cases
terminal exit 0（1.480 秒），包含既有一個 avatar unavailable method：

- 上述正式 red 八 cases。
- quota root 是 symlink 的兩 cases：拒絕 rename／agent create；foreign ledger
  的完整 bytes 與 symlink 目標不變，仍回報 quota unavailable。
- 修復原 authority 後的兩 cases：舊模型仍拒絕寫入；新模型的真正 rename／
  agent create 正常 charge。超過 8 MiB 的聊天或 agent payload 在 operation 前
  拒絕，完整 canonical／agents bytes、ledger bytes 與零 reservations 核對。
- 刪除修復八 cases：bound／unbound × 無效 JSON／directory × shared／unique
  blob。舊模型 retry 不刪除；新模型恢復原持久入口、排除原 target，retry
  回收 target charge／意圖。peer 完整 history／charge／shared bytes 不變，
  unique bytes 真正移入 quarantine，沒有刪除附件實體證據。

舊 avatar fixture 原本在破壞 ledger 後仍以 createAgent 建立 owner。現在於
authority 正常時先建立 owner，再破壞 ledger／建立受測模型；原 image 拒絕
與零 installed bytes 比對未改。focused 後收緊正常 rename 的等待條件，同時
等 SQL title、generation 2 與零 reservations，避免把 SQL 完成當作 quota 完成。

## 完整驗收與證據

相關 v1 回歸 terminal exit 0：135 methods／20 suites 全通過，含 core 55／
五 suites、App 77／13 suites（30.193 秒），以及其他相關三 methods／兩 suites。
涵蓋 writer／canonical identity／刪除 retry 與重啟、avatar、root recovery、paging／
search、binding 建立、原生管理與 sidebar settings 核准。保存 91 份既有 UI PNG
及 hashes；本批沒有 UI layout／catalog 變更，不當作完整人工 UI 驗收。
固定 765 份來源已在 related 後逐份相符；後續完整與原生 gates 的最終結果
記錄於下文。

完整 v1 已跑完 2400 methods／271 suites，terminal exit 1；唯一失敗 method
是舊 local gallery fixture 的十個 quota-unavailable cases，全部停在 sender
建立（App 944／108 suites、749.918 秒）。未改產品；fixture 現在於正常 quota
建立 sender／destination，之後開啟相同 stores 的 unavailable 模型。原圖片／
bytes／正式 publication 比對未改；direct／peer 請求可在輸入保存時更早拒絕，
peer unavailable 不等待不再產生的 delegation approval。原 80 cases 定向重跑
通過（5.538 秒）。最後相關 v2 擴大至整個 gallery helper，143 methods／21
suites 全通過，App 85／14 suites（77.789 秒）；765 sources 與 91 PNG hashes
核對。完整 v1 的 765 份來源、2361 PNG 與失敗日誌保留，沒有當作成功完整
驗收。

最後來源的無 filter、明確 --no-parallel 完整 v2 terminal exit 0：2400 Swift
Testing methods／271 suites，另 135 XCTest 通過；各 17 runners。兩個外部
live methods 未啟用；App 944 methods／108 suites、710.281 秒。原 gallery
80 cases 亦在完整環境通過（5.765 秒）。765 份來源逐份相符，保存 2361 份
full PNG 與 hashes，不代表逐張人工 UI 驗收。

native Debug build 與正式 --xcode-debug verifier 均 terminal exit 0。四個
arm64 executables 的 minos 14.0、ad-hoc flags、126 份 regular bundle files
及 765 份來源 hashes 均核對；依原 Debug 設定有零 hardened-runtime slices。

native Release build 與正常嚴格 verifier 均 terminal exit 0，未用
--xcode-debug。四個 executables 各有 arm64／x86_64，八 slices 的 minos
14.0、ad-hoc 與 hardened-runtime flags 均核對，保存 126 份 regular bundle
files hashes；765 份來源逐份相符。兩種 native builds 使用隔離的
SidebarReviewNativeV1 DerivedData。Release 簽章 Runtime Version 27.0.0 是
metadata，不代表已在 macOS 14 實機執行。

standalone Release package 與內建正常嚴格 verifier 均 terminal exit 0，未用
--xcode-debug。使用事前不存在、非 symlink 的
QuotaUnavailableReleasePackageV1/Filicon.app，CONFIGURATION=release／
SIGN_IDENTITY=-／VERSION=0.1.0／BUILD_NUMBER=1，update feed／key 留空。
四個 arm64 executables 的 minos 14.0、ad-hoc 與 hardened-runtime flags 均核對，
保存 124 份 regular bundle files hashes；765 份來源逐份相符。Runtime Version
14.0.0 亦僅為 metadata。app／XPC entitlements、deep strict codesign、KaTeX
0.16.45／20 fonts／MIT、Mermaid 11.16.0／72 notices／MIT 均通過，沒有執行
script 印出的 smoke launch。

三份 bundle 七語各 1822 keys／零缺漏，所有 decoded keys／values 等於來源，
包含原本的空鍵空值。環境為 macOS 26.7／Xcode 27.0／Apple Swift 6.4。
native Debug 兩行、native Release 14 行、standalone 六行 warnings 含重複
診斷：Keychain deprecated API、AutomationIngressNormalizer 的 String?→Any
及 AppIntents metadata 略過，完整日誌保留，沒有宣稱零警告。

忽略的 .build/validation/quota-unavailable-* 保存 red／initial green／focused／
兩輪 related／gallery、完整 v1 失敗與 v2 成功、765 份來源、render／bundle
hashes 及三份 build／verify。固定 focused／failure 36 份為
quota-unavailable-focused-evidence.sha256，完整回歸固定六份為
quota-unavailable-full-evidence.sha256，本批固定 32 份總清單為
quota-unavailable-evidence.sha256。提交前逐份核對目前來源、兩輪 full 各
2361 張 PNG、兩輪 related 各 91 張 PNG、三份 bundle、固定證據與 staged
diff check，提交後再次核對。既有 UI PNG 不當作本批新增人工 UI 驗收。

## 邊界

僅關閉上述 nil writer 的 fallback，沒有宣稱全部 store operations 都經過 quota
或跨 store 原子交易。ledger 在模型啟動後遭外部修改、nested operations、跨
repository／程序 ownership、未保存替代草稿跨重啟、其餘 metadata／message
cache、最低 macOS 14 runtime、外部帳號、公證及完整真人 UI／VoiceOver 等
仍待。本批沒有 in-place authority 重建或自動刪除 retry；修復使用隔離 fixtures 與
新模型，未 launch／終止／重啟實際 App 或 Xcode，也未改真實資料。
意圖本身入庫失敗仍停止刪除，不保證未入庫請求跨重開。
quota schema、SQLite schema 19、file protection 與七語 catalog 未改；整體
partial／48 分類不變。只做本機 commit，未 push。

後續相同模型的明確重試恢復，另見
[現有視窗的配額恢復驗收](Quota-inplace-recovery-validation.md)；本頁保留本批
新模型恢復的歷史驗證範圍。
