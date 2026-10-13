# 頻道收訊通知核准與同意紀錄保存驗收（2026-10-13）

## 問題與修正

基線 `f61045c` 已拒絕撤銷後的設定寫入，但核准已讓工具進入 quota 等待時，
原生卡片的 approved 保存仍可能未完成。取消清理把磁碟上尚為 running 的卡片寫成 cancelled，
遺失已接受的同意紀錄；這與設定是否真正保存是兩件不同的事。

原 review 在原生卡註冊時保留該卡片。現在 settings authorizer 在 single-use execution claim 與原 review／scope 檢查成功後，
於下一次 await 前，把 exact native card ID／payload／approved 決定保留在原 background execution。
review 撤銷不再把已接受的同意投影成 cancelled；原任務收尾把該精確資料傳給既有 storage-only 清理。
repository 核對原 durable owner、registered review IDs、card ID 及 payload，
只把同一張既有 waiting／running 卡片保存為 approved，其餘未完成核准照常取消。
重複 card／review IDs、未註冊的 review 或非 approved 決定拒絕寫入；
缺少的列不新增，既有 approved／denied／cancelled 與 human rows 不重寫。
UI 仍只在原 account generation／binding 相符時投影相同 ID／payload 的 terminal card。
沒有新增工具權限、復活 lease、保存過期聊天 snapshot、改 schema 或放寬設定的最後保存 guard。

## 範圍

新增兩個實際 App methods／**52 cases**，加上一個 core method／**15 cases**，共新增 **67 cases**。
原一般 App 矩陣為 48 cases：
existing／自動建立對話 × Stop／connection ABA／binding ABA／rename 對照 ×
工具前／等待核准／核准後 quota 等待 × 通知開／關。
使用既有 incoming feed、真正 ChannelService admission／claim、原生 runner、核准卡與設定 committer。
fixture 只新增可選隔離 root 與 addressed history；既有 cases 的預設值保留。
另四個 existing／新對話 × 通知兩方向 cases，在已核准的原生 UI publication 同步取得真正
SQLite `BEGIN IMMEDIATE` writer lock。核對 UI 已 approved、同一 transaction 中 exact card
仍為 running，且工具已進入真正 quota 等待後才 Stop，再 rollback 空 transaction 釋放鎖。
僅鎖與讀取，沒有獨立 writer 偽造核准／工具結果；SQLite busy timeout 與十秒 quota timeout 不變。

## 實際流程與斷言

每案開啟一般 auto-review 並加入 update_state allow rule，通知設定仍須獨立明示核准。
provider 在工具前故意忽略取消，之後仍呼叫真正 executor；quota barrier 暫停真正 owner
agent record 的預留。connection ABA 使用 AppModel 原生停用／啟用 API，binding ABA
則經載入對話 metadata 變更後還原；沒有偽造 lease、run 或工具成功結果。

- 36 個撤銷 cases 拒絕舊設定；12 個 rename 對照可保存。
  每案下一則新 envelope 取得新 admission／run／approval 並成功，延遲舊 ID 不消耗新核准。
  connection ABA 的 fresh receipt 必須使用不同 configuration revision；其他 mutations 保持原 revision。
- 核對 exact origin conversation、owner／account／connection、receipt／run fence。
  Stop run 嚴格 cancelled，其他撤銷可為 cancelled／failed 的持久終態；原 assistant row 必須 cancelled。
  收訊原本沒有 workflow timeline 卡；保存其原有卡片值，完整取消後 row 在 fresh run 後仍相同。
  未點選核准 cancelled、quota 時已 approved 的人類決定保留。
- 兩份原生 incoming messages 的完整 canonical rows／有效 external source、原人類 history、
  完整 unrelated conversation／group、完整 peer profile、owner 私人指令、重開通知值、
  空 sidebar visibility、空 agent delegation、空 running groups 與零 quota reservations 均核對。
  inference 不得含其他聊天 history 或 peer 私人 persona，原 history 是否存在須與 fixture 相符。
- provider 的私人草稿不保存為公開回覆；既有 host reply reminder 只產生私人輸出，
  不重提設定或自動遠端回覆。每案 outgoing queue 與實際 connector sends 均為空。
  原生 channel runs 重開後完整相符。
- 四個固定 writer-lock cases 也執行 fresh envelope／新核准，原核准最後必須 approved，
  舊設定失敗且新設定成功；原輸入、其他聊天及實際 connector queue／sends 的檢查完全相同。
- core 15 cases 比對完整 canonical rows／unread 與 replay 冪等性：waiting／running 的同一決定可保存，
  wrong card／payload 不借用同意，wrong owner／missing／human／已終態不新增或改寫；
  重複 ID、未註冊 review、非 approved 決定拒絕，SQL failure 保持原 rows／unread 全部 rollback。

## 證據

忽略的 `.build/validation/` 保留：

- `settings-inbound-baseline-source.sha256` 與 `settings-inbound-baseline-verified.log`：
  AppModel、ChannelInbound 與 repository 原產品 source 固定並核對。
- `settings-inbound-focused-v1-source.sha256` 與 `settings-inbound-focused-v1.log`：
  首版建置 19.33 秒，terminal exit 1；48 cases（4.166 秒）有 36 個 fixture issues。
  新測試誤要求 incoming assistant row 具有 workflow timeline，產品的這條路徑本來沒有該卡片。
  改為核對原生 cancelled delivery、卡片值及完整 retired row 在 fresh run 後不變，
  未修改產品或放寬設定／核准檢查，原失敗日誌保留。
- `settings-inbound-focused-v2-product-verified.log`、`settings-inbound-focused-v2-source.sha256`
  與 `settings-inbound-focused-v2.log`：原產品 source 相符，建置 56.32 秒，terminal exit 1。
  48 cases（14.306 秒）兩個真正缺陷：新對話 Stop／quota／關通知、既有對話 connection ABA／quota／開通知，
  已同意的卡片被保存為 cancelled，而應為 approved。其餘 46 cases 通過，舊寫入皆已拒絕。
- `settings-inbound-card-red-product-verified.log`、`settings-inbound-card-red-v1-source.sha256`
  與 `settings-inbound-card-red-v1.log`：原產品相符，加入真正 approved-card SQLite writer lock，
  建置 23.04 秒，terminal exit 1，四 cases（9.164 秒）全數穩定重現相同決定遺失。
  AppModel／ChannelInbound／repository／ConversationStore 原產品另固定於 `settings-inbound-card-baseline-source.sha256`。
- `settings-inbound-fixed-v1-source.sha256` 與 `settings-inbound-fixed-v1.log`：修正後建置 64.11 秒，terminal exit 0。
  core 七 methods／一 suite（0.368 秒）＋App 兩 methods／一 suite（15.439 秒），
  合計九 methods／兩 suites 通過；原 48 cases 6.411 秒、固定四 cases 9.027 秒、新 core 15 cases 0.115 秒。
- `settings-inbound-regression-v1.log`：第一版完整相關回歸建置 0.98 秒，terminal exit 0。
  core 七 methods／一 suite（0.363 秒）＋App 171 methods／七 suites（233.247 秒），
  合計 **178 methods／八 suites** 通過；新一般 48 cases 6.587 秒、固定四 cases 8.993 秒。
  完整保留 DirectAgentBindingPersistenceTests、AgentManagementAppIntegrationTests、AutoReviewAppIntegrationTests、
  RoutineDirectSessionTests、WorkflowDirectSessionTests、BackgroundDirectChannelPublicationAppTests、
  ChannelInboundAppTests 與 ChannelFailureFollowUpAppTests，使用 `swift test --no-parallel` 加上述八 suites filter。
- 收尾再將卡片來源固定為註冊時的原卡片，核准後沿用同一份資料，不從目前載入的 UI 重新尋找。
  `settings-inbound-regression-v2.log`：最後 source 建置 39.71 秒，terminal exit 0。
  core 七 methods／一 suite（0.430 秒）＋App 171 methods／七 suites（236.907 秒），
  合計 **178 methods／八 suites** 再次通過；新一般 48 cases 6.345 秒、固定四 cases 8.977 秒。

第一版與最後四個產品 source、三個修改測試 source 及既有 quota barrier，
分別固定於 `settings-inbound-final-source.sha256` 與 `settings-inbound-final-source-v2.sha256`。

- `settings-inbound-native-v2.log`：重用隔離 SidebarReviewNativeV1 DerivedData，
  同一產品 source 的 native arm64 Debug build terminal exit 0／BUILD SUCCEEDED。
  `settings-inbound-native-verify-v2.log` 的獨立 `--xcode-debug` verify terminal exit 0。
  既有 AppIntents dependency warning、ad-hoc signing 及 resource-signing script notes 保留。
- `settings-inbound-package-v2.log`：事先不存在的 SettingsInboundPackageV2/Filicon.app，
  standalone Debug build／封裝／內建 verify terminal exit 0；七語各 1,821 keys／0 missing。
  四個 executables、app／XPC entitlements、deep strict signature、
  KaTeX 0.16.45／20 fonts／MIT、Mermaid 11.16.0／72 notices／MIT 通過。

第一版 `native-v1`／`native-verify-v1`／`package-v1` 的成功日誌與獨立 bundle 亦保留，
對應第一版 source；最後建置與回歸均使用 v2 source。

兩種 build 後 source hashes 與 staged diff check 通過，原四個產品 hashes 亦對照 `f61045c` 驗證。
固定日誌與 hashes 清單保留於 `settings-inbound-evidence.sha256`；所有 fixture／真正缺陷失敗日誌均保留。

## 邊界

本批為相關回歸，未重跑全專案無 filter suite，不借先前 full green。
新矩陣只涵蓋 native incoming channel 的 owner notification-only proposals；
delegated child 設定、failure follow-up 設定、account／persona／model ABA、第一份 waiting-card writer lock、
卡片分頁／卸載時的核准時序、其他設定或保存後故障未作本批獨立新矩陣。
離線 fixtures 不代表真實外部帳號、Slack／Discord 傳輸或 webhook 認證完成驗收。
未 push、launch、重啟使用者 App／Xcode 或改真實資料，保留 file protection。
整體 partial／48 分類不變，Release／公證、外部帳號與最低 macOS 14 仍待。
