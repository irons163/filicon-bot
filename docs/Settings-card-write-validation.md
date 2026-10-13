# 背景通知核准卡保存競爭驗收（2026-10-13）

## 範圍與結果

基線 `fddeff0` 的原 execution lease 已保護背景設定核准與卡片保存。
這批補驗上一批尚未獨立涵蓋的 SQLite writer-lock 場景；產品程式未變。
新增 routine method／**24 cases**，共用既有 driver，原 origin／task／delegation cases 保留。
manual／schedule × 原代理／peer／delegated group × Stop／rename 對照 × 通知開／關。

每案先以真正人工 consent 啟動 routine；轉交案例另先核准實際 SendToAgent。
共用既有 SidebarApprovalWriteHold，在 settings pending publication 同步取得真正 SQLite
`BEGIN IMMEDIATE` writer lock，確認原生 waiting 卡片已顯示、同一 transaction 尚無該 review ID。
鎖在 Stop／rename 後釋放，僅 rollback 空 transaction；未用獨立 writer 偽造核准卡、lease 或工具結果。
未修改 helper、SQLite busy timeout、兩秒取消 polling 或任何產品保存 guard。

- 12 個 Stop cases 拒絕舊設定，UI exact review 卡片 cancelled；已落盤卡片必須 cancelled，
  尚未發表的卡片可保持缺席。原 run timeline 仍嚴格要求 cancelled。
  轉交已成功的 parent delivery 與 approved delegation 保留。
- 12 個 rename 對照保留原核准並成功保存；每案 fresh run 另有新核准並成功保存。
  點擊舊 review ID 不消耗新核准，停止案例在 fresh run 後再次核對舊卡片至多一張且皆 cancelled。
- 兩個不同 admitted run IDs、實際 manual／schedule trigger、兩次真實 executor 結果、
  原人類 history、完整 unrelated conversations、原 binding、recipient 私人指令、重開通知值、
  原 consent、空 sidebar visibility 與零 quota reservations 均核對。
  轉交另核對完整 durable parent profile、兩份 canonical peer／group delegation、
  原核准紀錄、空 running groups，以及未授權人類 history／saved memory 不進入 child inference。

## 證據

忽略的 `.build/validation/` 保留：

- `settings-card-write-baseline-source.sha256` 與 `settings-card-write-baseline-verified.log`：
  `fddeff0` AppModel／repository 原產品 source 固定並在 focused 前驗證。
- `settings-card-write-focused-v1-source.sha256` 與 `settings-card-write-focused-v1.log`：
  原產品＋新測試／既有 writer-lock helper，建置 9.95 秒，terminal exit 0；
  新一 method／24 cases（28.307 秒）全數通過，沒有先前紅燈或產品修正。
- `settings-card-write-regression-source-verified.log` 與 `settings-card-write-regression-v1.log`：
  相關回歸前再次核對原產品 source，建置 0.85 秒，terminal exit 0。
  完整 AgentManagementAppIntegrationTests（37.299 秒）與
  RoutineDirectSessionTests（52.279 秒），合計 **93 methods／兩 suites**（89.578 秒）通過。
  使用 `swift test --no-parallel` 加上述兩 suites filter；新 24 cases 30.015 秒通過。

最後兩個產品 source、新 test source 及未改的 helper 固定於 `settings-card-write-final-source.sha256`。
最終來源與 staged diff check 通過；固定日誌及 hashes 清單保存於
`settings-card-write-evidence.sha256`。

## 邊界

這批只有測試與文件，沒有新 native／standalone build、全專案無 filter suite 或產品功能宣告。
前批建置紀錄不充作本批重新驗收。新矩陣只涵蓋 routine native notification-only proposals
及其 peer／delegated group 回應的卡片保存前 writer lock；不宣稱跨程序 lease、
任意 late callback 排程、workflow／channel 通知、其他 child 工具或保存後故障全部已驗證。
未 push、launch、重啟使用者 App／Xcode 或改真實資料，保留 file protection。
整體 partial／48 分類不變，Release／公證、外部帳號與最低 macOS 14 仍待。
