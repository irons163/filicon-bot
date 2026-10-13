# 頻道失敗喚醒的設定核准紀錄驗收（2026-10-13）

## 問題與修正

基線 `2a60ff8` 已正確拒絕撤銷後的設定寫入，也保留已接受的 approved 決定。
新的實際 failure-wake 測試再核對完整 canonical review row，發現取消清理後
UI 只同步持久 lifecycle，仍保留另一個暫存 updatedAt。下一個合法人類回合
保存聊天時會把該時間寫回，讓早已完成的舊核准紀錄再次改變。

原產品 26 cases 中 14 cases 穩定重現時間差異，均為撤銷已註冊 review 後再開新回合；
其中兩個 cases 使用真正 SQLite writer lock。設定結果、核准決定、
原人類 history、原 terminal delivery、公開失敗訊息及 connector sends 的檢查均通過。

修正僅在兩個背景取消收尾分支，將 exact card ID／payload 已匹配的
canonical terminal card 的 updatedAt 與 lifecycle 一起同步至原 UI 卡片。
仍須符合原 account generation／binding；不載入整份 canonical snapshot、不新增卡片、
不改變設定授權或資料庫清理條件，也不改動已完成的人類決定。
同一分支涵蓋 incoming／failure／activity bound notices 及一般 routine／workflow，
因此相關回歸保留完整這些 suites。

## 新測試範圍

新增兩個實際 App methods／**26 cases**。
一般矩陣 24 cases：Stop／binding ABA／確認失敗通知／rename 對照 ×
工具前／等待明示核准／核准後 quota 等待 × 通知開／關。
另兩個 cases 在核准已接受但原生卡片保存尚未完成時，以 SQLite writer lock 固定時序再 Stop。

沿用原本離線 connector，真正送出唯一已核准 outbound，connector 回報 authExpired，
經 ChannelService terminal queue、AppModel transcript reconciliation、failure-wake claim
及 shared direct runner 啟動。fixture 只新增可選 root、addressed history 與 quota injector，
原七個方法及其預設行為保留。provider 的工具前 gate 刻意忽略取消，
之後仍呼叫真正 executor；quota barrier 暫停真正 owner agent record 的預留。

每案開啟一般 auto-review 並加入 update_state allow rule，notification-only 設定仍須
自己的明示核准，沒有以 allow rule 略過。核對原 owner／account／conversation／connection／
delivery／wake ID，原 settings approval fence 必須等於該 wake 的 run ID。

- 18 個撤銷 cases 拒絕舊設定；六個 rename 對照保存成功。
  未接受的舊 pending 自動消失並保存 cancelled；quota 時已接受的核准保留 approved。
  failure follow-up 與原 assistant row 嚴格 cancelled／completed、cancelled／succeeded。
- 每案接著透過真正 native Send 建立一個新的人類回合，取得不同的 run／review ID。
  延遲點擊舊 ID 不消耗新 pending，新明示核准後設定成功。
  這是新的人類回合，並非第二個 failure wake 或外部重送許可。
- 新回合後，原 canonical human rows、terminal publication row、failure assistant anchor
  及整份舊 review row（包含 timestamps）逐一相等；私人 provider draft 與 host failure facts
  不保存為公開聊天。通知值重開相符、原 persona／provider／model 與 binding 保留，
  完整 unrelated conversation 不變，sidebar visibility／agent delegation／running groups 為空。
- 唯一 connector send 與唯一 dead-letter delivery 完整保留；新回合及三次額外 reconciliation
  不再喚醒或重送。兩份 inference 都使用原 persona／conversation，不含其他聊天 history
  或 raw connector credential error；只有第一份帶原 failure notice system instructions。
  ChannelService 重開後 deliveries／follow-ups 按同一毫秒 JSON codec 完整相符，quota reservations 為零。
- 兩個 writer-lock cases 同步觀察原 UI approved publication，持有真正 `BEGIN IMMEDIATE`，
  核對同一 transaction 中 exact durable card 仍為 running、真正 quota reservation 已等待，
  才 Stop 並 rollback 空 transaction。沿用兩秒 SQLite busy timeout／十秒 quota timeout；
  無替代 writer、合成工具成功結果或授權收據。

## 證據

忽略的 `.build/validation/` 保留完整日誌與 source snapshots：

- `settings-failure-baseline-source.sha256` 固定五個原產品 source；
  `settings-failure-focused-v1-product-verified.log` 核對原測試前 source，
  `settings-failure-baseline-commit-verified.log` 再與 Git `2a60ff8` 核對相符。
- `settings-failure-focused-v1-source.sha256` 與 `settings-failure-focused-v1.log`：
  原產品＋新測試建置 8.92 秒，terminal exit 1；兩 methods／26 cases 共 7.284 秒，
  24-case matrix 的 12 cases 及兩個 writer-lock cases，合計 14 個完整 review row
  的 updatedAt 差異，其餘 12 cases 通過。未修改 fixture 斷言或將時間欄位排除。
- `settings-failure-fixed-v1-source.sha256` 與 `settings-failure-fixed-v1.log`：
  兩行產品修正後建置 28.85 秒，terminal exit 0，兩 methods／26 cases（7.584 秒）全數通過。
- `settings-failure-final-source.sha256` 固定五個產品 source、新測試及兩個既有 barrier／lock helpers。
  `settings-failure-pre-regression-source-verified.log` 核對最後 source。
- `settings-failure-regression-v1.log`：建置 0.90 秒，terminal exit 0。
  core 12 methods／兩 suites（0.358 秒）、channels 十 methods／一 suite（0.284 秒），
  App 173 methods／七 suites（241.703 秒），共 **195 methods／十 suites** 全數通過。
  新 24-case matrix 2.792 秒、兩個 writer-lock cases 4.651 秒。
  使用 `swift test --no-parallel`，保留完整 DirectAgentBindingPersistenceTests、
  ChannelFailureFollowUpTests、ChannelFailureFollowUpNoticeTests、AgentManagementAppIntegrationTests、
  AutoReviewAppIntegrationTests、RoutineDirectSessionTests、WorkflowDirectSessionTests、
  BackgroundDirectChannelPublicationAppTests、ChannelInboundAppTests 與 ChannelFailureFollowUpAppTests。
- `settings-failure-native-v1.log`：重用隔離 SidebarReviewNativeV1 DerivedData，
  native arm64 Debug build terminal exit 0／BUILD SUCCEEDED；
  `settings-failure-native-verify-v1.log` 的獨立 `--xcode-debug` verify terminal exit 0。
  既有 AppIntents dependency warning、ad-hoc signing 與 resource-signing script notes 保留。
- `settings-failure-pre-package-source-verified.log` 與 `settings-failure-package-v1.log`：
  同一最後 source、事先不存在的 SettingsFailurePackageV1/Filicon.app，
  standalone Debug build／封裝／內建 verify terminal exit 0；七語各 1,821 keys／0 missing。
  四個 executables、app／XPC entitlements、deep strict signature、
  KaTeX 0.16.45／20 fonts／MIT、Mermaid 11.16.0／72 notices／MIT 通過。

最後 source hashes 與 staged diff check 通過，保留於 `settings-failure-final-source-verified.log`
與 `settings-failure-final-diff-check.log`；固定 16 份日誌／hash files 的清單
保存於 `settings-failure-evidence.sha256` 並逐一驗證。原產品失敗證據不覆寫。

## 邊界

本批新矩陣只涵蓋原 owner notification-only failure-wake proposals。
未新增 failure-wake delegation、connection／account／persona／model ABA、分頁卸載、
第一份 waiting-card writer lock、其他設定或保存完成後故障的獨立矩陣。
未重跑全專案無 filter suite，不借先前 full green；離線 connector 不代表真實外部帳號、
Slack／Discord 傳輸或 webhook 認證完成驗收。
未 push、launch、重啟使用者 App／Xcode 或改真實資料，保留 file protection。
整體 partial／48 分類不變，Release／公證、外部帳號與最低 macOS 14 仍待。
