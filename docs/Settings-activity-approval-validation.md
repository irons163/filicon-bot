# 活動通知確認回合的設定核准驗收（2026-10-13）

## 範圍

基線 `0721340`；產品程式未變。新增兩個實際 App methods／**52 cases**。
一般矩陣 48 cases：恢復／繼續暫停 × Stop／binding ABA／hidden ABA／rename 對照 ×
工具前／等待明示核准／核准後 quota 等待 × 通知開／關。
另四個 cases 為兩種活動選擇 × 通知兩方向，在已接受核准但卡片保存未完成時，
以真正 SQLite writer lock 固定時序再 Stop。

沿用 paused activity fixture，真正建立 guard-paused routine、原綁定聊天、
owner 私人 saved fact 與 unrelated history。fixture 只新增可選 root、addressed history
及 quota injector，既有活動確認、local write 與 routine methods 的預設行為保留。
每案從 AppModel 的原生活動通知入口保存人類的恢復／繼續暫停選擇，
經持久 outbox、原 prompt 更新及 system acknowledgment receipt，才啟動原 owner 的
hidden confirmation runner。沒有合成 activity answer、成功工具結果或 execution lease。

## 實際流程與斷言

一般 auto-review 開啟且 update_state 在 allow rule 內，notification-only proposal 仍須
自己的獨立明示核准。provider 故意在取消後繼續呼叫真正 executor；quota barrier
暫停真正 owner agent record 的預留。binding／hidden ABA 經載入 metadata 變更後還原，
rename 為合法對照。

- 36 個撤銷矩陣 cases 拒絕舊設定，12 個 rename cases 成功保存；四個 writer-lock cases
  也拒絕舊設定。未接受的原 pending 自動消失並保存 cancelled，quota 時已接受的核准保留 approved。
  原確認回合的 assistant row 嚴格 cancelled／succeeded，沒有 workflow timeline 卡片。
- 活動通知的 prompt 與 system receipt 均為 succeeded、保存精確 answer／binding。
  核對原 transcript entry／guard／acknowledgment IDs、owner／account／conversation 與精確 answeredAt，
  settings approval fence 使用另外的原確認 run ID，不借用活動卡或 receipt ID。
- 在設定等待期間，先保存已接受選擇的完整 automation definitions 與 automations.json bytes。
  取消收尾及 fresh turn 後逐一相等：恢復的 routine 保持 enabled，繼續暫停保持 disabled，
  原 outbox／排程狀態不回滾。重點擊原 presentation 不產生第二次確認 inference。
- 每案接著經真正 native Send 建立新的人類回合，取得不同的 run／review ID。
  延遲舊 review 點擊不消耗新 pending，新明示核准後全部 52 cases 保存成功。
  此回合不是重新接受活動選擇或重跑舊 routine。
- 原人類 rows、已回答的活動 prompt、system receipt、確認 assistant anchor、整份舊 review row
  在 fresh turn 後均完整相等（包含 timestamps）。私人 provider draft 與 synthetic reminder
  不保存為公開聊天；新輸入恰好一份，新核准 approved。
- 原 binding、完整 unrelated conversations、私人 persona、重開通知值、原 direct／group routine consent
  保留；sidebar visibility／agent delegation／running groups 為空，quota reservations 為零。
  兩份 inference 只到原 conversation／persona，不含其他聊天 history 或舊 routine prompt；
  activity acknowledgment 含原人類 history 與精確已套用選擇 reminder，不含 saved private fact 或附件。
  fresh human inference 沒有原活動確認 system instructions。
- writer-lock cases 同步觀察 exact UI approved publication，取得真正 `BEGIN IMMEDIATE`，
  核對同一 transaction 的 durable card 仍為 running、真正 quota reservation 已等待後才 Stop，
  再 rollback 空 transaction。既有兩秒 SQLite busy timeout／十秒 quota timeout 保留，
  沒有額外 writer 偽造卡片或成功收據。

## 證據

忽略的 `.build/validation/` 保留：

- `settings-activity-baseline-source.sha256` 固定五個原產品 source，
  `settings-activity-baseline-commit-verified.log` 與 Git `0721340` 比對相符。
- `settings-activity-focused-v1-product-verified.log`、`settings-activity-focused-v1-source.sha256`
  與 `settings-activity-focused-v1.log`：原產品相符，terminal exit 1；新測試誤在
  expectNoDifference 的同步 autoclosure 中 await repository load，編譯失敗而未執行 cases。
  改成先 await canonical result，再作同一份完整比較；原失敗日誌保留。
- `settings-activity-focused-v2-product-verified.log`、`settings-activity-focused-v2-source.sha256`
  與 `settings-activity-focused-v2.log`：原產品仍相符，建置 8.81 秒，terminal exit 0。
  兩 methods／52 cases（14.055 秒）全數通過；48-case matrix 5.050 秒，四個 writer-lock cases 9.004 秒。
- `settings-activity-final-source.sha256` 固定五個產品 source、新測試及兩個既有 barrier／lock helpers；
  `settings-activity-pre-regression-source-verified.log` 核對最後 source。
  `settings-activity-product-diff.log` 為相對 `0721340` 的完整 Sources 零差異。

- `settings-activity-regression-v1.log`：最後 source 建置 0.89 秒，terminal exit 0。
  完整 BackgroundDirectChannelPublicationAppTests（6.724 秒）、ChannelFailureFollowUpAppTests
  （9.252 秒）、RoutineDirectSessionTests（61.586 秒）與 WorkflowDirectSessionTests（44.649 秒），
  共 **68 methods／四 suites**（122.213 秒）全數通過，使用 `swift test --no-parallel` 加上述四 suites filter。
  新 48-case matrix 5.044 秒、四個 writer-lock cases 8.994 秒。

最後 source hashes 與 staged diff check 通過，保留於 `settings-activity-final-source-verified.log`
與 `settings-activity-final-diff-check.log`；固定 14 份日誌／hash files 清單保存於
`settings-activity-evidence.sha256` 並逐一驗證。原編譯失敗證據不覆寫。

## 邊界

本批只新增測試與文件，未作新 native／standalone build 或全專案無 filter suite，
不借前批 build 或 full green 稱為新驗收。
新矩陣只涵蓋 paused activity 的恢復／繼續暫停、原 owner notification-only proposals；
keep／pause／neverAsk、activity delegation、account／persona／model ABA、分頁卸載、
第一份 waiting-card writer lock、其他設定或保存完成後故障未作本批獨立新矩陣。
離線 fixtures 不代表真實外部帳號或最低 macOS 14 完成驗收。
未 push、launch、重啟使用者 App／Xcode 或改真實資料，保留 file protection。
整體 partial／48 分類不變，Release／公證、外部帳號與最低 macOS 14 仍待。
