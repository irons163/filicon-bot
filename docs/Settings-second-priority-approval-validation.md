# 第二次接手收訊回合的設定核准驗收（2026-10-14）

## 範圍與結果

基線 `4a5b0b1`。第二次接手的首次 focused 128 cases 通過，但完整收訊回歸有兩個
rename／quota cases：第二個前景 run 已結束，canonical assistant 卻仍 streaming、
tool activity 仍 running；fresh send 才把它更新為 succeeded。第一個完整已完成回合仍相同。
原回歸保留四個 issues，沒有放寬終態或完整紀錄比較。

rename 與完成回合都會使用 AppQuotaWriter 保存同一個 conversation record。
檢查這條共用路徑並補入獨立實際 writer 測試，穩定重現 actor 在 reserve／operation／commit
等待期間可再入：前次仍有 durable reservation，第二次直接得到 reservationConflict，
而非排隊保存。現在以 scope／key 排序同筆寫入，涵蓋預留、operation、commit 與失敗 release，
下一份寫入才計算 generation。不同 records 繼續並行，排隊中取消的寫入移除且不執行 operation。
已在呼叫前取消的 native turn 仍可依既有 commit guards 保存自己的 terminal cleanup；
此相容性另以測試先重現、再修正，沒有讓已撤銷的模型 lease 取得新授權。
唯一產品變更為 `Sources/Filicon/StartupCoordinator.swift`，沒有 AppModel／repository／schema 修改。

新增兩個實際 App methods／64 cases，驗證第一次人類接手已完成設定後，
第二次接手唯一獲准的收訊重處理，仍使用自己的設定核准與執行期限。
沿用既有 provider／driver，保留原第一次接手的 64 cases 一起回歸。

一般矩陣 60 cases：既有／自動建立聊天 × Stop／binding ABA／hidden ABA／
task cancellation／rename 對照 × 工具前／等待核准／核准後 quota 等待 × 通知開／關。
另四個 cases 在第二次核准已接受、卡片仍未保存時，以真正 SQLite writer lock 再 Stop。
48 個撤銷矩陣及四個 writer-lock cases 拒絕第二次舊寫入；12 個 rename 對照保存成功。
全部 64 案的第一次設定與 fresh human 設定均經各自明示核准成功。

## 實際路徑與嚴格檢查

原 incoming provider 等待後，經真正 `sendButtonTapped` 接手，核准並完成第一次
notification-only 設定；初值與第一次目標相反，核對重開 agents.json 的值，
不以無變動設定代替第一次保存。第一個前景 run 完成 succeeded，再經真正 admission
取得唯一一次 redrive，沿用原 receipt／source message ID、使用不同 run ID。
該 redrive provider 尚未回覆時，第二次 native Send 接手並取消它，提出自己的設定。

- 第二次工具前 gate 刻意忽略 cancellation，仍嘗試真正 executor；
  quota barrier 等待真正 owner agent record 的持久預留。一般 auto-review 開啟、
  update_state 在 allow rule 中，每個設定仍須新的明示核准。
- 第一個完整已完成 human input／assistant anchor／approved review row、原 history、
  authoritative incoming source 與原已取消 run，在第二次開始及 fresh turn 後逐筆相等，
  包含卡片 timestamps 與 tool activities。第二個 foreground run ID 與第一個 review fence 不同。
  第二次未接受的核准自動 cancelled；已接受核准保持 approved，最後設定保存仍依原期限拒絕。
- writer-lock 同步觀察第二張 exact UI approved 卡，取得真正 `BEGIN IMMEDIATE`，
  確認同一 transaction 的 durable card 仍為 running、真正 quota reservation 已等待，才 Stop；
  rollback 空 transaction，不新增合成卡片、授權或另一個 writer。
- 第二次前景 assistant 嚴格 cancelled／succeeded；原兩個 incoming runs 都 cancelled，
  無論撤銷或 rename 成功，均沒有 incoming-2／第三個 incoming run 或 local redrive reply。
  三次 reconciliation 亦不重播。第二次與 fresh 人類輸入各保存一份，private draft 不公開保存。
- 第一個已用 review ID 不消耗第二次 pending；fresh native Send 取得第三個不同 run／review，
  延遲點擊先前兩個 review IDs 均不消耗新 pending。fresh 設定全部可經自己的核准保存。
- 每案正好五份 inference requests，使用原 conversation／owner persona 與相符 own history，
  不含 unrelated history／peer 私人指令。原 peer profile、unrelated conversation／group、
  owner 私人指令與 binding 保留；sidebar visibility／agent messages 為空。
  重開持久 channel runs 相符，outgoing queue／connector sends 與 quota reservations 均為零。

另外新增 AppQuotaWriterTests 四 methods／五 cases，使用真正 ledger／ConversationStore：
前次成功／operation 失敗時，同筆後續保存必須等待並完成 generation 2／1，
canonical／replica 保留完整 accepted human input／approved review 與完成工具結果；
不同 key 不被阻擋；排隊取消不執行 operation、不阻擋下一份；
已取消回合可保存自己的 cancelled anchor／failed activity，全部 reservations 歸零。

## 證據

忽略的 `.build/validation/` 保存 source snapshots 與完整日誌：

- `settings-second-priority-baseline-source.sha256` 固定六份基線產品／測試／helper；
  `settings-second-priority-baseline-commit-verified.log` 逐份與 Git `4a5b0b1` 相符。
- `settings-second-priority-focused-v1-source.sha256` 與 `settings-second-priority-focused-v1.log`：
  建置 22.94 秒、terminal exit 0，四 methods／128 cases（36.298 秒）全數通過。
  原 60-case matrix 7.412 秒、原四個 writer-lock cases 8.954 秒；
  新 60-case matrix 10.698 秒、新四個 writer-lock cases 9.232 秒。
- `settings-second-priority-final-source.sha256` 固定四個產品 source、新測試、
  兩個既有 barrier／lock helpers、完整 channels inbound 與 core binding tests，共九份。
  `settings-second-priority-pre-regression-source-verified.log` 核對相同 source 後執行完整相關回歸。
- `settings-second-priority-regression-v1.log`：建置 1.07 秒、terminal exit 1。
  core 七 methods／一 suite（0.184 秒）、channels 21 methods／一 suite（0.510 秒）通過；
  完整 incoming 52 methods／一 suite（201.671 秒）有上述兩 cases／四 issues，
  其餘 79 methods 通過。新四個 approved-card writer-lock cases 亦通過。
- `settings-second-priority-quota-red-v1-source.sha256`／log：原 AppQuotaWriter，
  建置 8.96 秒、terminal exit 1，三 methods／四 cases（0.399 秒）有三 cases／六 issues，
  同筆重疊保存及排隊取消均重現 reservationConflict；不同 record 對照通過。
- `settings-second-priority-quota-fixed-v1-source.sha256`／log：首版 CheckedContinuation
  型別推斷觸發 Swift compiler diagnostic（terminal exit 1），改為明確 Void／Error 型別。
- `settings-second-priority-quota-fixed-v2-source.sha256`／log：建置 44.14 秒、terminal exit 1。
  原／新四個 App methods／128 cases 通過（36.881 秒）；排序／取消檢查已通過，
  新 writer fixture 的兩 cases 有四個 createdAt 精度比較差異。
  改用固定 Date(timeIntervalSince1970: 1000)，保留完整 canonical／replica 比較。
- `settings-second-priority-quota-fixed-v3-source.sha256`／log：只有日期 fixture 與產品註解變更；
  建置 11.33 秒、terminal exit 0，writer 三 methods／四 cases（0.415 秒）通過。
- `settings-second-priority-final-source-v2.sha256` 固定上述中間版本共 11 份 source。
  `settings-second-priority-regression-v2.log` 為漏寫明確 --no-parallel 的擴大回歸：
  native suites／cases 同時啟動，出現 quota barrier timeout、輪詢逾時與四個 gallery pixel 差異。
  保留完整部分日誌，送 SIGINT 停止自己的 swift-test，terminal exit 130；不作全綠或產品根因判定。
  測試用 caffeinate 及其子程序均已退出，未動其他使用者程序。
- `settings-second-priority-pre-regression-v3-source-verified.log`／`settings-second-priority-regression-v3.log`：
  明確 --no-parallel 後，core／channels 與代理管理等已完成部分均通過；
  程式檢查發現已取消回合仍需保存 native terminal cleanup，為補測試主動中止，terminal exit 130。
  這不是完整回歸，也不借作最後產品版本的驗收。
- `settings-second-priority-cleanup-red-source.sha256`／log：新相容性測試建置 7.18 秒、
  terminal exit 1，一 method（0.035 秒）重現首版排隊邏輯拒絕 native cleanup 的 CancellationError。
  `settings-second-priority-cleanup-fixed-source.sha256`／log：保留呼叫前已取消的既有清理語意，
  建置 26.08 秒、terminal exit 0，完整 writer 四 methods／五 cases（0.432 秒）通過。
- `settings-second-priority-final-source-v3.sha256` 固定最後 11 份 source，
  `settings-second-priority-pre-regression-v4-source-verified.log` 核對後，
  以明確 --no-parallel 執行最後完整相關回歸至新的 SettingsSecondPriorityImageReviewV4。
- `settings-second-priority-regression-v4.log`：建置 0.90 秒、terminal exit 0，
  core 22 methods／三 suites（0.399 秒）、channels 31 methods／兩 suites（0.885 秒）、
  App 205 methods／11 suites（317.910 秒），合計 **258 methods／16 suites** 全數通過。
  包含完整代理管理、auto-review、incoming、failure follow-up、background channel、
  routine／workflow、啟動恢復、avatar quota、repeated gallery、storage quota 與持久 binding。
  新 60-case matrix 13.517 秒、四個 writer-lock cases 9.238 秒；
  原 60-case matrix 7.286 秒、四個 writer-lock cases 8.932 秒。
  最後 writer 四 methods／五 cases（0.429 秒）全部通過，gallery 的原嚴格 pixel 比較亦通過。
- `settings-second-priority-native-v1.log`／`settings-second-priority-native-verify-v1.log`
  為中間產品 build／獨立 verify，各 terminal exit 0，已由最後版本取代。
  `settings-second-priority-native-v2.log`：最後產品、隔離 SidebarReviewNativeV1 DerivedData，
  native arm64 Debug terminal exit 0／BUILD SUCCEEDED；
  `settings-second-priority-native-verify-v2.log` 的獨立 --xcode-debug verify terminal exit 0。
  既有 AppIntents dependency warning、ad-hoc signing／resource-signing notes 保留。
- `settings-second-priority-pre-package-source-verified.log`／`settings-second-priority-package-v1.log`：
  最後 source、事先不存在的 SettingsSecondPriorityPackageV1/Filicon.app，
  standalone Debug／封裝／內建 verify terminal exit 0；七語各 1,821 keys／0 missing。
  四個 executables、app／XPC entitlements、deep strict signature、KaTeX 0.16.45／20 fonts／MIT、
  Mermaid 11.16.0／72 notices／MIT 均通過。
- `settings-second-priority-image-review-v1.sha256`～`v4.sha256` 分別固定 72／418／405／443 份 PNG。
  前三輪為失敗／中止的保留證據，不代表完整回歸成功；最後 443 份為全綠序列回歸產物。
  最後 repeated-gallery 原始輸出另複製至新的 SettingsSecondPriorityGalleryReviewV4，
  `settings-second-priority-gallery-review-v4.sha256` 固定四份原生 PNG。

`settings-second-priority-quota-baseline-product-verified.log` 核對原 quota writer 與 Git 基線相符；
原 `settings-second-priority-product-diff.log` 為加入產品修正前的空 diff，
最後 `settings-second-priority-final-product-diff.log` 僅有 StartupCoordinator 的產品修改。
`settings-second-priority-final-source-v3-verified.log` 與 staged diff check 核對最後 source／變更。
`settings-second-priority-validation-outcomes.log` 記錄各次實際 terminal exits；
固定證據清單保存於 `settings-second-priority-evidence.sha256` 並逐一驗證，另核對全部 PNG hashes。
測試使用 caffeinate -di，只在命令存活期間暫時防止閒置睡眠／螢幕關閉，
不改永久設定；本次測試與 caffeinate 子程序均已退出。

## 邊界

本批只補第二次接手的原 owner notification-only proposals，未新增 delegation、
connection／account／persona／model ABA、分頁卸載、第一份 waiting-card writer lock、
其他設定或保存完成後故障矩陣。沒有更動 schema，
未重跑全專案無 filter suite，不借先前全綠結果。
未 push／launch／重啟使用者 App／Xcode 或改真實資料，保留 file protection。
離線 connector 不代表真實外部帳號／傳輸完成驗收；整體 partial／48 分類不變，
Release／公證、外部帳號與最低 macOS 14 仍待。
