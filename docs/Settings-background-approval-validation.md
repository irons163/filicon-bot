# 背景任務與代理轉交的設定原始對話驗收（2026-10-13）

## 範圍與結果

接續 `b6d90fc`，本批補上共用原始對話 lease 在 routine／peer／delegated group 的
實際 App 驗證。產品程式未變，沒有新功能修正或功能紅燈聲稱。
新增兩個 methods／**60 cases**，每案再啟動 fresh turn，核對舊 review ID 不影響新核准。

使用隔離 stores、離線 interactive provider、真正 SendToAgent／GroupService 回應、
已經人工保存 consent 的 routine manual／schedule admission、真實 update_state executor
與 broker／native approval-card intent。沒有呼叫 private committer、偽造工具成功或保存收據。
quota barrier 沿用真正 agent record 的 afterReservationPersist，在保存前暫停。

## 轉交的 36 cases

單一 peer／delegated group × 原對話 binding ABA、recipient 自己的 chat binding ABA、
原對話改名 × 工具呼叫前／等待核准／核准後 quota 等待 × 通知開／關。
每次先獨立核准原生 SendToAgent，再由實際 recipient provider 提出自己的通知設定。

12 個原對話 ABA cases 拒絕舊請求，24 個 recipient-chat／rename 對照 cases 可保存。
notification-only 的目標是 recipient profile，不能因其其他聊天綁定撤銷而錯取消。
兩次 native user request、已核准的 canonical peer／group delegation 各保存一次；
原 owner 完整 durable profile 保持相同，recipient 私人指令、原 owner binding、
通知保存值、空 sidebar visibility、exact cancelled／approved 卡片與零 reservations 均核對。

## Routine 的 24 cases

真正手動執行／到期 schedule tick × 原對話 binding ABA／改名 ×
工具呼叫前／等待核准／核准後 quota 等待 × 通知開／關。
provider 刻意在 gate cancellation 後仍呼叫真正 executor，以測 host 拒絕 late tool 的能力。

12 個 ABA cases 的原設定不得寫入，12 個改名對照 cases 可保存；
每案第二次仍使用原 consent 啟動獨立新 run，不重建或偷換人類授權。
核對兩次 provider requests／executor 結果、兩個不同真實 run IDs、manual／schedule trigger、
被拒絕的 run 非 ok、fresh／對照 run 為 ok，原 consent 保持相同。
原 canonical 人類 history 完整比對、unrelated conversation 完整不變；
routine prompt 不偽裝成保存的人類 message，也不讀其他聊天歷史。
重開通知值／私人指令、空 sidebar visibility 與零 reservations 均核對。

未點選的失效核准須自行取消；已同意但保存前失效的卡片保留 approved 人類決定，
實際寫入仍拒絕。每案 fresh 核准、延遲舊 ID 點擊及工具真實結果均分開檢查。

## 日誌與邊界

忽略的 `.build/validation/` 保留：

- `settings-background-delegation-v1.log`：建置 14.57 秒，terminal exit 0，
  36 cases／一 method／一 suite（5.383 秒），原產品 source hash 保持相同。
- `settings-background-routine-v1.log`：第一輪 focused 建置 7.34 秒，terminal exit 0，
  24 cases／一 method／一 suite（2.314 秒）通過。
  之後 fixture 在 admission 前配置 canonical shortAddress，將初版容許地址配置的比對
  收緊為整個原人類 message 相等，再執行受影響兩 suites 的完整回歸。
- `settings-background-regression-v1.log`：建置 6.57 秒，terminal exit 1，
  90 methods／兩 suites（41.550 秒），一個既有 timezone fixture issue。
  新 36／24 cases 分別 4.237／2.209 秒通過，完整人類 history 比對亦通過。
  原提醒已正確使用 Honolulu 的 `2027-01-17 22:00`，系統縮寫為 HAST，
  舊測試寫死 HST。改為核對固定的最後開啟時間與到期時間，保留精確時區換算驗證，
  避免綁定系統縮寫資料；沒有改產品 formatter 或放寬 host／quota／保存斷言。
- `settings-background-regression-v2.log`：最後 source 重建 8.80 秒，terminal exit 0，
  **90 methods／兩 suites（42.543 秒）** 通過：完整 AgentManagementAppIntegrationTests
  57 methods（35.315 秒）與 RoutineDirectSessionTests 33 methods（7.228 秒）。
  新 36／24 cases 分別 4.334／2.183 秒通過，修正的 timezone method 兩 cases 0.081 秒通過。
  未刪除既有 cases、放寬兩秒撤銷檢查或十秒 quota barrier。

原產品 source 固定於 `settings-background-baseline-source.sha256`；
最後兩個產品 source 與兩個測試 source 固定於 `settings-background-final-source.sha256`。
v1 測試 source 另存於 `settings-background-regression-v1-source.sha256`，失敗日誌保留。
最後 source hashes 與 staged diff check 通過，產品 Sources 相對 `b6d90fc` 無差異。
固定日誌與 hashes 清單保存於 `settings-background-evidence.sha256`。

本批僅測試／文件；沒有新增 native／standalone build、簽章或全專案無 filter 成功聲稱。
先前 `b6d90fc` 的產品 build 證據見 [原始對話綁定驗收](Settings-origin-approval-validation.md)。
本批未驗收 workflow、channel incoming、routine definition／persona ABA、combined visibility
或各 host 保存後的獨立收據場景；共用接線不當作所有 host 都已驗收。
未 push、launch、重啟使用者 App／Xcode 或修改真實資料，保留 file protection，
整體 partial／48 分類不變，Release／公證、外部帳號與最低 macOS 14 仍待。
