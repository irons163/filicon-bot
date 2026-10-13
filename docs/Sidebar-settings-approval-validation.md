# 側欄設定核准驗收

## 記憶體變更與核准後的儲存等待（2026-10-13）

基線 `ea7d4bf` 的人工儲存已同步撤銷，但模型設定的原 repository lease
只觀察資料庫 mutation。實際 AppModel 在記憶體中改綁後立即還原、
legacy `hiddenAt` 改變後還原，或暫時加入再移除重複 binding，
尚未寫入 repository 時，原模型核准仍可能保存。
兩個時點皆已重現：等待人類核准，以及核准後等待 sidebar quota 預留完成。

現在實際 `conversations` 的同步變更觀察會關閉對應的原 review lease；
捕捉 lease 後、顯示核准前也比對已載入的聊天 metadata。
還原原值不復活舊核准，最後同步保存仍使用同一把原 repository lease。
已載入的 metadata 可以否定 binding，但分頁中未載入／卸載聊天不能證明 durable owner 消失；
此情況持續由 repository 判定。改名、新訊息及正常分頁載入／卸載仍能完成。
人工操作仍逐一指定聊天，不因同代理另有聊天而失效。

新一個 method／32 cases 覆蓋兩個時點、隱藏／還原兩方向，以及
帳號 binding ABA、代理 binding ABA、legacy hiddenAt ABA、duplicate ABA、
改名、新訊息、原本未載入後再載入，以及核准中卸載頁面。
使用真正 App group Send、核准、quota reservation、AgentService 同步保存與重開 App；
quota barrier 只暫停指定 sidebar record，不注入假的 tool runner。
ABA 在同一 main-actor 回合改變並還原，不借獨立 writer。
完整比較 canonical 聊天、已載入聊天、重開 profiles、可見性與其他代理，
只有成功設定可更新 owner 的通知 preference／revision／時間；quota reservations 必須歸零。

日誌在忽略的 `.build/validation/`：

- `sidebar-unsaved-red-v1.log`：原產品 source hash 相符，重建 10.91 秒、terminal exit 1。
  當時 28 cases 中，16 個 ABA cases 共 96 issues，其餘 12 個正案通過。
  最後另外加入四個分頁卸載正案，沒有移除原 cases 或放寬斷言。
- `sidebar-unsaved-regression-v1.log`：修正後 terminal exit 0；
  core 13 methods／兩 suites＋App 52 methods／兩 suites，合計 65 methods／四 suites 通過。
  新 32 cases、原完整 management suite 與人工／資料庫 ABA 回歸保留。
- 共用 quota barrier 從人工測試移至獨立測試檔，原人工 16 cases 保留。
  編譯器指出重複聊天 fixture 的 Optional contextual inference 讓 `#require` 多包一層，
  改為先要求明確非 Optional UUID，再賦值，避免建立失敗時略過該正案。
- `sidebar-unsaved-regression-v2.log`：最後 fixture source 重建 10.32 秒、terminal exit 0；
  core 13 methods／兩 suites（0.329 秒）＋App 52 methods／兩 suites（30.107 秒），
  合計 **65 methods／四 suites** 通過，新 32 cases 通過（2.744 秒）。
- `sidebar-unsaved-native-v1.log`：相同最後產品 source、重用隔離的
  `SidebarReviewNativeV1` DerivedData 進行增量 arm64 native Debug build，
  terminal exit 0／BUILD SUCCEEDED；`sidebar-unsaved-native-verify-v1.log`
  獨立 `--xcode-debug` verify terminal exit 0。既有 AppIntents dependency warning
  與 ad-hoc signing notes 保留。
- `sidebar-unsaved-package-v1.log`：事先不存在的
  `SidebarUnsavedPackageV1/Filicon.app` standalone Debug bundle 建置／封裝／內建 verify
  terminal exit 0；七語各 1,821 keys、0 missing。四個 executables、app／XPC entitlements、
  deep strict signature 與 offline KaTeX／Mermaid resources 通過。

`sidebar-unsaved-final-source.sha256` 固定最後產品、兩個 integration 測試檔與共用 barrier；
建置後 source hashes 及 diff check 通過。日誌與 source hashes 另由
`sidebar-unsaved-evidence.sha256` 固定。

本增量沒有重跑全專案無 filter suite；不是獨立 writer／跨程序 CAS，
也沒有新的 UI 文案或人工／VoiceOver 驗收。整體 partial／48 分類保持不變。
未 push、launch、重啟使用者 App／Xcode 或改真實資料。
以下為前批已提交的資料庫 binding 驗收，與本次記憶體變更補強分開記錄。

## 資料庫綁定等待期間的問題與修正（2026-10-12）

基線 `624fe9e` 已有 bound direct／群組／mailbox 的
`update_state(target:"settings",action:"set",hidden_from_sidebar:...)`。
README 與協作矩陣仍寫未支援，與完成驗收入口的 2026-09-27 模型入口紀錄及程式不符；
本批更新現況說明，不把既有功能當成新實作。

真正缺陷是在核准**後**才取得 `ConversationBindingLease`。
等待期間若聊天改綁後還原、legacy `hiddenAt` 改變後還原，或新增重複 binding 後刪除，
核准後的新 lease 只看見最後狀態，原核准因此仍能提交通知與隱藏設定。

現在核准卡顯示前就取得原 binding lease，綁定原 ToolContext 與帳號 generation，
同一 lease 保留到最後同步保存，不在核准後重新取得。
repository 的既有 binding／uniqueness／legacy visibility 撤銷因而涵蓋整段等待；
單純改聊天名稱仍能核准。
拒絕、逾時或核准錯誤清理未完成的 review，成功或保存失敗在 commit 收尾清理；
刪除、帳號切換、來源核准清理與 exact run 中斷亦關閉對應 lease。
通知與可見性仍用既有同一次 agents state 保存、quota 及 durable receipt。

## 驗證

所有 App fixture 使用隔離暫存 stores 與離線 provider；
聊天 mutation 經 AppModel 自己的 repository 保存，不以獨立 writer 假冒 lease 撤銷證據。
本機為 arm64、Swift 6.4／Xcode 27.0；沒有啟動使用者 App 或修改真實帳號／聊天。
完整日誌保留在忽略的 `.build/validation/`：

- `sidebar-review-red-v1.log`：原產品 source，fresh build 後 terminal exit 1；
  新一個 method／八 cases 中六個 ABA cases 產生 36 issues，
  兩個 rename 正案通過。比對工具結果、原 canonical 聊天完整值、
  通知、可見性 snapshot 及重開結果，確認舊核准確實保存了變更。
- `sidebar-review-focused-v1.log`：產品修正後 terminal exit 0，
  core 13 methods／兩 suites＋App 10 methods／兩 suites 通過。
  六個失效 cases 與兩個 rename 正案均通過；原核准／拒絕／Stop／account／
  delete／duplicate／archive／disk／manual conflict 及聊天／搜尋恢復測試保留。
- `sidebar-review-regression-v1.log`：新增 direct／mailbox fresh approval 測試
  誤用不存在的 `selectConversation`，編譯失敗；不是產品執行結果。
- `sidebar-review-regression-v2.log`：core 通過；App 50 methods 中一個
  direct case 等不到核准。新 fixture 在建立聊天後才註冊 provider，
  沒有等待模型清單刷新，正常 Send 尚無可用模型；mailbox case 通過。
  補明確 `await refreshModels()`，未改產品 guard、時限或斷言。
- `sidebar-review-regression-v3.log`：最後 source 重建 16.06 秒，terminal exit 0。
  core 13 methods／兩 suites、App 50 methods／兩 suites（24.358 秒），
  合計 **63 methods／四 suites** 通過。完整 `AgentManagementAppIntegrationTests`
  保留 profile、memory、routine、avatar、channel、通知及七語核准 render 範圍；
  新 direct／mailbox 各經真實 Send、拒絕、fresh request、新核准及重開保存，
  不沿用已拒絕 review，也不改其他成員通知或私人指令。
- `sidebar-review-native-v1.log`：隔離 DerivedData 的 arm64 native Debug build，
  terminal exit 0／BUILD SUCCEEDED；`sidebar-review-native-verify-v1.log`
  獨立 `--xcode-debug` verify exit 0。
- `sidebar-review-package-v1.log`：事先不存在的新 standalone Debug bundle
  建置／封裝／內建 verify terminal exit 0；七語各 1,821 keys、0 missing。
  `sidebar-review-package-verify-v1.log` 再次獨立 verify exit 0。
  四個 executables、app／XPC entitlements、deep strict signature、
  offline KaTeX／Mermaid resources 通過。

`sidebar-review-final-source.sha256` 固定產品與最後測試 source。
native／standalone 使用相同產品 source；最後的改動僅補測試準備步驟及文件。
先前的失敗日誌保留，沒有刪測試或放寬保護。

## 邊界

本批是相關回歸與兩種 Debug build／verify，沒有重新執行全專案無 filter suite，
不把前一批 WebP 的全套結果套用為本批 source 的全套成功。
沒有新增 UI 文案或功能 schema，也沒有宣稱新的逐頁人工／VoiceOver 驗收。
binding lease 仍只保護核發它的 repository，不是跨程序 CAS。
外部服務、最低 macOS 14、Release／公證與整體 parity 不因此完成；
48 分類與整體 partial 保持不變。
