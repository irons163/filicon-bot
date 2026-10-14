# 配額排隊後的原始保存檢查（2026-10-14）

## 範圍與結果

基線 `c2b8f67`，本批只有測試與文件，產品 Sources 零差異。
新增 AppQuotaWriterTests 三 methods／24 cases，直接串接真正 AppQuotaWriter、
StorageQuotaLedger、ConversationStore／SQLite 與原生 execution／binding commit guards。
排隊等待不重新取得 lease；恢復原值或另外取得新 lease，也不讓舊保存重新有效。
呼叫前已取消的 Task 可進入既有 native terminal cleanup 路徑，但其模型寫入仍受原 guard 拒絕。

fixture 先保存八份舊 history、第一次完整 human input／成功 assistant／approved review，
以及第二次 accepted human input／streaming assistant／running review，另有不同 owner 的 peer chat。
所有日期固定；先讓第一份真正 conversation write 完成 SQL，在其 quota commit 前等待，
第二份以相同 scope／key 自然排隊。保留真正 durable reservation，不合成 writer 或 commit 成功。

- 14 cases：完整／分頁快照 × turn generation ABA、account suspend／resume、
  agent binding ABA、account binding ABA、hidden ABA、unrelated chat rename、unchanged。
  原 execution lease 與 binding lease 在排隊前捕捉。十個撤銷 cases 雖進入真正 operation，
  在原 commit guard 拒絕，canonical／unread state 完整不變；四個對照完成保存，
  分頁保存保留未載入的完整 history。
- 六 cases：完整／分頁快照 × unchanged／binding ABA／account ABA。
  Task 在呼叫 writer 前已取消，仍排隊並真的嘗試原模型 operation；
  原 execution commit guard 全部拒絕，沒有借用 cleanup admission 保存模型結果。
- 上述 20 cases 最後另取得新 account／execution／binding leases，執行新的保存請求。
  新請求全數成功，重開 SQLite／replica 的完整內容相等；第一組撤銷 cases 的舊 lease 仍失效。
  這是儲存層的新 dispatch，沒有新增或借用 settings approval。
- 四個 native cleanup cases：相同 owner、binding 已改變、較新的 terminal 結果、聊天已刪除。
  已取消的 cleanup Task 自然排隊後，canonical 又加入新 accepted input、unrelated waiting review
  與舊 history 的人類 reaction，再執行既有 exact run ID／review IDs 清理入口。
  相同 owner 只取消原 unfinished assistant／activity，保留 exact accepted review 的 approved 決定；
  新 input／其他 review／reaction／第一次完整完成紀錄與 peer 不變。
  較新的 succeeded result／denied review／timestamp 保留，binding 已改變或已刪除時回傳 nil，
  不重新建立聊天。canonical／replica／unread state 完整核對，全部 reservations 為零。

## 證據

忽略的 `.build/validation/` 保存完整日誌與固定 source hashes：

- `quota-queue-lifetime-baseline-source.sha256` 固定五個產品 source 與原測試，
  `quota-queue-lifetime-baseline-commit-verified.log` 逐份與 Git `c2b8f67` 相符。
  `quota-queue-lifetime-product-diff.log` 為相對基線 Sources 的空 diff。
- `quota-queue-lifetime-focused-v1-source.sha256`／`quota-queue-lifetime-focused-v1.log`：
  建置 10.43 秒、terminal exit 0；完整 writer 七 methods／29 cases（3.927 秒）全數通過。
  新 14／六／四 cases 分別為 2.035／0.871／0.600 秒，原五個 cases 亦通過。
- `quota-queue-lifetime-final-source.sha256` 固定上述產品／測試與五個相關 suite sources，共 11 份；
  `quota-queue-lifetime-pre-regression-source-verified.log` 核對最後 source 後，
  明確以 --no-parallel 執行完整相關回歸，渲染輸出使用新的 QuotaQueueLifetimeImageReviewV1。
- `quota-queue-lifetime-regression-v1.log`：建置 1.01 秒、terminal exit 0。
  core 19 methods／三 suites（0.513 秒），App 73 methods／三 suites（45.569 秒），
  合計 **92 methods／六 suites** 全數通過，包含完整 writer、原 commit guards、
  direct binding persistence、storage quota、啟動恢復與代理管理。
  新 24 cases 與原五個 writer cases 均通過，完整 writer suite 為 3.913 秒。
- `quota-queue-lifetime-image-review-v1.sha256` 固定本次管理介面的 371 份原生渲染 PNG。
  `quota-queue-lifetime-final-source-verified.log` 與 staged diff check 核對最後 source／變更；
  固定證據清單保存於 `quota-queue-lifetime-evidence.sha256` 並逐一驗證，另核對全部 PNG hashes。
  測試使用 caffeinate -di，只跟隨該命令暫時防止閒置睡眠／螢幕關閉，不改永久設定，
  完成後已確認本次測試與其 caffeinate 子程序退出。

## 邊界

本批聚焦排隊等待與原保存 guard／原生 storage-only cleanup 的串接。
完整 AppModel Send／帳號切換 UI 的新矩陣、connection／provider／model ABA、
同筆巢狀 quota writes、reconcile 期間重疊保存、保存完成後故障與真實外部帳號仍待擴充。
本批僅測試／文件，未作新的 native／standalone build 或全專案無 filter suite。
未 push／launch／重啟使用者 App／Xcode 或改真實資料，保留 file protection；
整體 partial／48 分類不變，Release／公證、外部帳號與最低 macOS 14 仍待。
