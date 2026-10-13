# 失效側欄核准的自動收尾驗收（2026-10-13）

## 問題與修正

基線 `931c073` 已阻止失效的 sidebar binding lease 保存設定，
但同步撤銷只關閉 lease，沒有取消 PendingApprovalBroker 的等待。
群組／mailbox 仍顯示失效核准，工作可等待到五分鐘逾時；
direct 原生卡片則仍是 waiting，甚至尚在保存的舊 waiting snapshot 仍可能落盤。

現在 review 保留同一個 host-owned reference、exact PendingApproval 與撤銷狀態。
AppModel 撤銷該 review 時同步移除核准、將對應原生卡片標為 cancelled，
再用原 review ID／fence 取消那一個實際 broker waiter。
不取消整個 origin／run 的其他核准。核准註冊的前後 actor hop 都檢查原 reference；
若第一份 waiting 卡片保存途中撤銷，待原保存結束後再保存 cancelled 狀態。
正常成功提交關閉 lease 的清理與撤銷狀態分開，避免把合法的新核准標為取消。
已刪除聊天或切換帳號不嘗試修補舊卡片。
保存使用原 execution／card continuation／human turn 的 host context，
實際磁碟錯誤仍顯示，未放寬背景寫入的 ownership guard。

## 測試範圍

三個新 methods／21 cases 使用隔離暫存 stores、離線 interactive provider、
真正 Send、核准 broker、原生 transcript 與重開 App／agents store：

- 18 cases：group／direct／mailbox，binding／legacy hiddenAt／duplicate ABA，
  隱藏與還原兩方向；不點舊核准就自動結束，direct 取消卡片須落盤。
  每個 case 隨後提出 fresh request；延遲點擊原 ID 不影響新核准，fresh approval 可保存。
  direct 另確認兩次 user request 都只保存一次，新卡片為 approved，私人指令與 peer 通知保留。
- 一個 case：同一 origin、同一 run 同時等待 sidebar 與通知核准，
  失效只移除 sidebar；通知核准仍可獨立完成並持久保存。
- 兩個 cases：在原生 pending publication 時取得真正 SQLite `BEGIN IMMEDIATE` writer lock，
  先確認 waiting 卡片已在 AppModel、尚未落盤，再撤銷 binding。
  釋放空 transaction 後，真正的原保存與取消保存自行收尾，最後 SQLite 仍為 cancelled。
  只有鎖與讀取，沒有用獨立 writer 偽造卡片、lease 或工具結果。

失敗基線有明示的測試收尾：記錄殘留核准後才拒絕舊 request，
避免真正 waiter 等待五分鐘；green path 不使用這項清理，須自行完成。
取消後的 fresh approval、原保存中失效及同 run 的其他核准均保留精確斷言。

## 證據與測試準備修正

完整日誌保留在忽略的 `.build/validation/`：

- `sidebar-retirement-red-v1.log`：原產品 source、兩個 methods，terminal exit 1／29 issues。
  三個 direct restore fixtures 因人工隱藏後已切換 selection 而沒有送到目標聊天。
- `sidebar-retirement-red-v2.log`：原產品 source、三個 methods，terminal exit 1／22 issues。
  新 fixture 又同時啟動 `selectRoute` 的非同步 refresh 與手動 refresh，八個 direct cases
  尚未可 Send；改用同步指定 route／selection 後只等待一次模型刷新，沒有更動產品 guard。
- `sidebar-retirement-red-v3.log`：原產品 source hash 相符，重建 9.10 秒，
  三個 methods／21 cases，terminal exit 1／47 issues。
  舊 pending／waiting 卡片及 SQLite 保存途中撤銷缺陷均已重現；
  其中同 run 的兩個通知值 issues 來自新 fixture 的 throwing async-let tuple
  自己取消 sibling，並非 host 廣泛取消的證據。
- `sidebar-retirement-focused-v1.log`：產品修正後，18 個一般 cases 與兩個 SQLite cases 通過；
  同 run fixture 的兩個通知值 issues 仍在，terminal exit 1。
  對預期撤銷的呼叫單獨捕捉錯誤，使 sibling 保留 structured concurrency 並獨立完成。
- `sidebar-retirement-regression-v1.log`：改成 unstructured Task 捕捉 non-escaping
  `execute`，編譯失敗；改用不拋錯的本地 async helper，沒有讓 callback 逃逸。
- `sidebar-retirement-regression-v2.log`：core 通過、App 59 methods 中六個 fixture issues，
  新卡片實際為原生 auto-review 的 approved，fixture 誤寫通用 succeeded。
  修正精確期望為 approved，保留 user messages／舊 cancelled 卡片與保存斷言。

- `sidebar-retirement-regression-v3.log`：最後 source 重建 31.11 秒、terminal exit 0。
  core 13 methods／兩 suites（0.314 秒）＋App 59 methods／三 suites（20.553 秒），
  合計 **72 methods／五 suites** 通過。新三 methods／21 cases 全數通過：
  18 cases 1.456 秒、同 run 的獨立核准 0.039 秒、兩個 SQLite cases 0.118 秒。
  上批完整 management／人工／資料庫與記憶體 ABA、direct creation，以及既有 auto-review app 回歸保留。
- `sidebar-retirement-native-v1.log`：相同產品 source、重用隔離的
  `SidebarReviewNativeV1` DerivedData 增量 arm64 native Debug build，
  terminal exit 0／BUILD SUCCEEDED；`sidebar-retirement-native-verify-v1.log`
  的獨立 `--xcode-debug` verify terminal exit 0。
  既有 AppIntents dependency warning 與 ad-hoc signing notes 保留。
- `sidebar-retirement-package-v1.log`：事先不存在的全新
  `SidebarRetirementPackageV1/Filicon.app` standalone Debug bundle 建置／封裝／內建 verify，
  terminal exit 0；七語各 1,821 keys、0 missing。四個 executables、app／XPC entitlements、
  deep strict signature 及 offline KaTeX／Mermaid resources 通過。

最後產品與兩個測試 source 固定於 `sidebar-retirement-final-source.sha256`，
兩種 build 後 hashes 與 diff check 通過；日誌及 hashes 保留於
`sidebar-retirement-evidence.sha256`。先前失敗日誌沒有刪除，也未放寬時限或 protection。

## 邊界

本批為相關回歸，未重跑全專案無 filter suite，不沿用前批 full green。
沒有新增核准能力、UI 文案、schema 或功能分類，也沒有新的真人／VoiceOver 驗收。
lease 仍只保護核發它的 repository；不是跨程序 CAS。
整體 partial／48 分類、外部服務、最低 macOS 14、Release／公證邊界保持不變。
未 push、launch、重啟使用者 App／Xcode 或改真實資料。
