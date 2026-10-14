# 多份排隊保存與保存後故障驗收（2026-10-14）

## 範圍與結果

基線 `0b6c210`，產品 Sources 零差異。本批新增 writer 兩 methods／14 cases，
以真正 AppQuotaWriter、StorageQuotaLedger 與 ConversationStore／SQLite，
驗證多份等待者及保存後才回報錯誤的恢復路徑。日期固定，原 history／human inputs／
completed result／approved review 與不同 owner 的 peer chat 均作完整比較。

- 六 cases：取消三份等待者的首／中／尾 × 第一份成功／SQL 保存後 operation 失敗。
  第一份持有真正 durable quota reservation；三份後續保存自然依序排隊。
  被取消的等待者在前一份仍暫停時即回傳 CancellationError，沒有進入 operation。
  剩餘兩份各執行一次、順序不變，沒有第二份 reservationConflict 或阻塞。
  最後 canonical／replica 為最後成功版本；第一份成功時 generation 為 3，
  第一份失敗時為 2，被取消等待者不占 generation。
  重開 ledger 的 byteCount 與最後完整 payload 相符，fresh bound save 再前進一代。
- 八 cases：完整／分頁快照 × operation 保存前／SQL 保存後／quota commit 保存後／release 保存後錯誤。
  健康 predecessor 完成後，下一份在已取得真正 reservation 的 operation 等待；
  後續保存仍排隊，單次 fault 只在指定時點觸發。
  quota commit／release 故障使用既有 afterCommitPersist／afterReleasePersist 入口，
  不合成 ledger 成功或回滾。
- 保存前／release cases 的 SQL 沒有新增失敗請求的列；SQL 保存後與 quota commit 後，
  呼叫端雖收到指定錯誤，已保存的 reply／approved review 仍完整在 canonical／replica。
  release 故障保留原 operation error；quota commit 故障保留 persisted error。
  下一份真正寫入開始後先暫停，在其 SQL 保存前重開 ledger 核對原 durable record：
  commit 後故障已為 generation 2，其餘仍為 1，且只有下一份 reservation。
- 下一份完整／分頁保存保留已落盤的前一份紀錄及全部未載入 history，
  operation 各執行一次，generation 為 3／2，完整 payload byteCount 相符。
  fresh bound save 皆成功，再前進一代。原人類輸入、第一個完整完成回合、peer 不變，
  重開 SQLite／replica 相符，全部 reservations 歸零。

這是儲存層 fixture 的 receipt／queue 驗證，沒有新增或借用模型 settings approval。

## 證據

忽略的 `.build/validation/` 保存完整日誌與固定 source hashes：

- `quota-queue-failure-baseline-source.sha256` 固定五個產品 source 與原測試；
  `quota-queue-failure-baseline-commit-verified.log` 逐份與 Git `0b6c210` 相符。
  `quota-queue-failure-product-diff.log` 為產品 Sources 的空 diff。
- `quota-queue-failure-focused-v1-source.sha256`／`quota-queue-failure-focused-v1.log`：
  明確 --no-parallel，建置 8.10 秒、terminal exit 0，完整 writer 九 methods／43 cases
  （8.075 秒）全數通過；新六／八 cases 為 2.349／1.502 秒，原 29 cases 亦通過。
- `quota-queue-failure-final-source-verified.log` 與 staged diff check 核對最後 source／變更；
  固定清單保存於 `quota-queue-failure-evidence.sha256` 並逐一驗證。
  caffeinate -di 僅跟隨測試命令，不改永久設定，該測試與子程序已退出。

## 邊界

同筆巢狀 quota writes、reconcile 重疊保存、quota reservation 保存前後其他 fault points、
跨程序／repository instance 的 ownership，以及完整 AppModel 帳號切換 UI 矩陣仍待。
本批先保存 focused 驗證；後續 `0714325` 全專案串行回歸及接續修正結果，
見 [聊天配額鍵值驗收](Conversation-quota-identity-validation.md)。
沒有新 native／standalone build，未 push／launch／重啟使用者 App／Xcode 或改真實資料，
保留 file protection。Release／公證、外部帳號及最低 macOS 14 仍待，整體 partial／48 分類不變。
