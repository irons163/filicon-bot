# 使用者接手收訊回合的設定核准驗收（2026-10-13～14）

## 問題與修正

基線 `d2316e7`。使用者以 native Send 接手正在處理的 incoming turn 時，原收訊 run 先取消，
新輸入與前景 assistant row 保存後，由自己的 ChannelInboundHumanTurn 執行。
原產品已拒絕撤銷後的設定寫入並保留新輸入，但前景回合尚未保留已接受的 settings review receipt：
核准卡尚未保存時，取消清理可能把 durable running 卡片寫成 cancelled；
UI 與 canonical 卡片 updatedAt 不同，之後的新回合又改寫舊紀錄。

修正 fixture 的工具前 queued／streaming 邊界後，原產品 64 cases 中 32 cases／36 issues
重現：28 個矩陣卡片時間差異，四個真正 writer-lock cases 各有已接受決定遺失與 fresh row 差異。
其餘 32 cases 通過；設定拒絕、原輸入保存、重新處理次數及 fresh 設定核准檢查均已通過。

settings review 現在於第一次 await 前，保留 context run ID 相符的原 human-turn reference，
沿用至核准／settings guard／撤銷收尾。single-use execution claim 與原 review／human-turn
檢查成功後，於下一次 await 前保留原 native card 的 approved 決定。
前景取消收尾把該 receipt 傳給既有 repository 清理入口，沿用原 durable binding、
registered review IDs、card ID／payload 與既有 terminal／human rows 的規則。
只在原 account generation／binding 相符時，同步 exact terminal card 的 lifecycle／updatedAt。
沒有新增卡片、復活 lease、重播新輸入或保存過期整份聊天 snapshot，
未放寬設定的最後保存 guard，沒有 schema／repository 修改或新增外送許可。

## 新測試範圍

新增兩個實際 App methods／**64 cases**。
一般矩陣 60 cases：既有／自動建立聊天 × Stop／binding ABA／hidden ABA／task cancellation／rename 對照 ×
工具前／等待明示核准／核准後 quota 等待 × 通知開／關。
另四個 cases 為兩種聊天 × 通知兩方向，在核准已接受但卡片保存尚未完成時，
以真正 SQLite writer lock 固定時序再 Stop。

沿用既有 incoming feed／ChannelService admission／native direct host，先讓原收訊 provider 等待。
使用者經真正 sendButtonTapped 接手，原 run 完成 cancelled 後保存 native human input，
再由前景 provider 提出 notification-only settings proposal。
一般 auto-review 開啟且 update_state 在 allow rule 內，每次設定仍須自己的獨立明示核准。
前景工具前 gate 刻意忽略取消並仍呼叫真正 executor；quota barrier 暫停真正 owner agent record 的預留。

- 48 個撤銷矩陣與四個 writer-lock cases 拒絕舊設定；12 個 rename 對照保存成功。
  未接受的舊 pending 自動消失並 cancelled 落盤，quota 時已接受的核准保留 approved。
  原前景 assistant row 嚴格 cancelled／succeeded；工具前允許 native 已保存的 queued row，
  最後終態檢查仍嚴格，沒有 workflow timeline 卡片。
- 核對原 authoritative incoming source、已取消原 run、精確人類新輸入與非 external／無 reply 的來源，
  前景 assistant ID 不同於原 incoming run／人類 input ID，settings approval fence 使用原前景 run ID。
  原 human input、history、source、已取消 incoming anchor、完整前景 anchor／舊 review row，
  在 fresh turn 後逐一相等（包含 timestamps 與 tool activities）。
- 撤銷 cases 沒有重新處理原訊息；rename 對照經真正 reserve／redrive admission 只重新處理一次，
  新 child run 與原 receipt／source message ID 相符，且不同於原 incoming／foreground run ID。
  redrive 只以真正 SendMessage 保存一份 local reply，沒有遠端外送或額外設定許可；
  該完整成功 row 在 fresh turn 後保留。
- 每案最後經另外的 native Send 建立新的人類回合，取得新 run／review ID。
  延遲舊 review 點擊不消耗新 pending，全部 64 案的新明示核准均可保存；
  三次額外 reconciliation 不重播已停止的原 redrive 或形成第二個 redrive。
- 原 source 只一份，兩份 native 人類輸入各一份，private provider draft 不公開保存。
  每份 inference 使用原 conversation／persona，own history 是否存在與 fixture 相符，
  不含 unrelated history／peer 私人指令。
  原完整 peer profile／unrelated conversation／group、owner 私人指令與 binding 保留，
  sidebar visibility／agent delegation／running groups 為空，重開通知值及持久 channel run history 相符，
  真正 outgoing queue／connector sends 均為空，quota reservations 為零。
- writer-lock cases 同步觀察 exact UI approved publication，取得真正 `BEGIN IMMEDIATE`，
  核對同一 transaction 的 durable card 仍為 running、真正 quota reservation 已等待才 Stop，
  再 rollback 空 transaction。沿用兩秒 SQLite busy timeout／十秒 quota timeout，
  沒有額外 writer、合成成功結果、授權收據或 native card。

## 證據

忽略的 `.build/validation/` 保留完整日誌與 source snapshots：

- `settings-priority-baseline-source.sha256` 固定四個原產品 source，
  `settings-priority-baseline-commit-verified.log` 與 Git `d2316e7` 比對相符。
- `settings-priority-focused-v1-product-verified.log`、`settings-priority-focused-v1-source.sha256`
  與 `settings-priority-focused-v1.log`：原產品相符，建置 25.64 秒，terminal exit 1。
  首版把工具前的 native 前景 assistant row 誤限定為 streaming；實際可能仍是 queued，
  20 個 before-tool cases 提早在 fixture require 失敗。另有 36 個真正核准紀錄 issues，
  合計兩 methods／64 cases（16.084 秒）56 issues，原日誌保留。
  改為捕捉 queued／streaming 的同一原生 row，沒有放寬最後 cancelled／succeeded 的檢查。
- `settings-priority-focused-v2-product-verified.log`、`settings-priority-focused-v2-source.sha256`
  與 `settings-priority-focused-v2.log`：原產品仍相符，建置 31.87 秒，terminal exit 1。
  60-case matrix 9.576 秒，28 cases／28 issues；四個 writer-lock cases 9.042 秒，四 cases／八 issues。
  合計 64 cases（18.620 秒）中 32 cases／36 issues 失敗，其餘 32 cases 通過。
- `settings-priority-fixed-v1-source.sha256` 與 `settings-priority-fixed-v1.log`：
  修正後建置 47.68 秒，terminal exit 0；兩 methods／64 cases（18.054 秒）全數通過。
  60-case matrix 9.074 秒，四個 writer-lock cases 8.980 秒。
- `settings-priority-final-source.sha256` 固定四個產品 source、新測試及兩個既有 barrier／lock helpers；
  `settings-priority-pre-regression-source-verified.log` 核對最後 source。
- `settings-priority-regression-v1.log`：首輪建置 0.94 秒，terminal exit 1。
  core 12 methods／兩 suites（0.386 秒）與 channels 十 methods／一 suite（0.304 秒）通過；
  App 179 methods／七 suites（779.063 秒）有 215 issues：failure follow-up 一項等待逾時，
  incoming 214 issues，包含大量 native review 無法開始及重開 protected agents.json 的
  NSCocoaError 257／NSPOSIXError 1。新 64 cases 仍通過（矩陣 7.788 秒、writer-lock 8.995 秒）。
  該程序從 10/13 22:57 跨越夜間睡眠到 10/14，不能當成有效完整回歸成功；
  `settings-priority-environment-interruption.log` 保存 pmset Sleep／Wake 及原讀取拒絕證據。
  早上檢查已無 screen-lock flag，保持 completeFileProtectionUnlessOpen，沒有修改保護設定。
- `settings-priority-pre-regression-v2-source-verified.log` 核對相同 source 後重跑；
  僅以 caffeinate -di 在該測試命令存活期間暫時防止閒置睡眠／螢幕關閉，不改永久系統設定。
- `settings-priority-regression-v2.log`：相同產品 source 建置 1.93 秒，terminal exit 1。
  core 12 methods／兩 suites（0.365 秒）、channels 十 methods／一 suite（0.277 秒）通過；
  App 179 methods／七 suites（354.965 秒）只有既有 workflow event／group／Stop／approval／通知開的一案，
  在收尾後找不到 review card。其餘 186 methods／九 suites 通過，包含完整 incoming
  （145.424 秒）、failure follow-up（9.498 秒）、routine（71.963 秒）。
  新 64 cases 亦通過，矩陣 8.306 秒、writer-lock 8.915 秒。
  workflow 原 fixture 在 pending UI 出現即 Stop，未確認第一次 SQL 保存；
  這個矩陣的既有終態斷言要求已存在的 parent／settings cards，
  因此只補 stage=approval 的 canonical card existence 等待，再做原 Stop／核准。
  原取消／已核准、history、工具結果與設定檢查均保留，未允許缺卡通過或讓撤銷 lease 新增 row。
- `settings-priority-final-source-v2.sha256` 另固定上述唯一 workflow fixture 變更；
  四個產品 source 與新 64-case test 均與上一份 snapshot 相同。
  `settings-priority-pre-workflow-source-verified.log` 與 `settings-priority-workflow-regression-v3.log`：
  完整 WorkflowDirectSessionTests 建置 9.41 秒，terminal exit 0，15 methods／一 suite（42.796 秒）全數通過。
  原 v2 其餘 186 methods／九 suites，加上只修改 fixture 後的完整 workflow 15 methods／一 suite，
  合計 **201 methods／十 suites** 通過；不宣稱首輪或 v2 單一命令全綠。
  caffeinate 僅跟隨測試命令，完成後已確認相關程序退出。
- `settings-priority-native-v1.log`：同一產品 source、隔離 SidebarReviewNativeV1 DerivedData，
  native arm64 Debug build terminal exit 0／BUILD SUCCEEDED；
  `settings-priority-native-verify-v1.log` 的獨立 `--xcode-debug` verify terminal exit 0。
  既有 AppIntents dependency warning、ad-hoc signing 與 resource-signing script notes 保留。
- `settings-priority-pre-package-source-verified.log` 與 `settings-priority-package-v1.log`：
  最後 v2 source、事先不存在的 SettingsPriorityPackageV1/Filicon.app，
  standalone Debug build／封裝／內建 verify terminal exit 0；七語各 1,821 keys／0 missing。
  四個 executables、app／XPC entitlements、deep strict signature、
  KaTeX 0.16.45／20 fonts／MIT、Mermaid 11.16.0／72 notices／MIT 通過。
  最後只有 workflow test fixture 變更，native 與 standalone 的產品 source 完全相同。
- 兩次完整相關回歸均啟用既有 render output，分別至全新的 SettingsPriorityImageReviewV1／V2。
  `settings-priority-image-review-v1.sha256` 固定首輪 392 份渲染 PNG（不代表失敗回歸通過），
  `settings-priority-image-review-v2.sha256` 固定重跑 443 份渲染 PNG，包含管理與收訊的原生 UI。

原七個 source hashes 與最後擴充的八個 source hashes、staged diff check 通過，保留於
`settings-priority-final-source-verified.log`、`settings-priority-final-source-v2-verified.log`
與 `settings-priority-final-diff-check.log`。固定 28 份日誌／hash files 清單保存於
`settings-priority-evidence.sha256` 並逐一驗證，另核對兩輪全部渲染 PNG hashes。
原 fixture／產品／環境／回歸失敗證據不覆寫。

## 邊界

本批新矩陣只涵蓋第一次接手 incoming turn 的原 owner notification-only proposals。
未新增二次接手、delegation、connection／account／persona／model ABA、分頁卸載、
第一份 waiting-card writer lock、其他設定或保存完成後故障的獨立矩陣。
未重跑全專案無 filter suite，不借先前 full green；離線 connector 不代表真實外部帳號、
Slack／Discord 傳輸或 webhook 認證完成驗收。
未 push、launch、重啟使用者 App／Xcode 或改真實資料，保留 file protection。
整體 partial／48 分類不變，Release／公證、外部帳號與最低 macOS 14 仍待。
