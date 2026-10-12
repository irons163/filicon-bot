# 側欄設定核准驗收（2026-10-12）

## 問題與修正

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
