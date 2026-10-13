# Workflow 通知設定核准與原任務驗收（2026-10-13）

## 範圍

基線 `ab86eef`；產品程式未變，新增兩個實際 App methods／**144 cases**。
原代理 48 cases、peer／delegated group 96 cases，共用新的 workflow settings driver。
manual／event／schedule／replay × Stop／rename 對照 ×
工具前／等待核准／核准後 quota 等待 × 通知開／關；轉交另乘 peer／group。
既有 workflow fixture 只增加可選的 addressed history、隔離 root 與 quota fault injector，
原有各 case 的預設值及斷言保留。

## 實際路徑與斷言

每案先保存真正人工 workflow direct-session consent，從 App 的既有四種入口呼叫 runner。
事件使用既有 authenticated-event fixture 入口；排程使用實際 next due tick。
重播先完成真正 manual seed run，再重播該 seed；fresh request 重播第一個測試 run，
遵守同一 run ID 只可 replay 一次的既有規則，沒有合成成功 run。

settings provider 即使 Stop 後仍嘗試真正 update_state executor，不能以 provider 自行取消冒充 host 拒絕。
轉交案例先核准真正 SendToAgent，再讓 recipient provider 提案；各核准 ID／卡片分開。
quota barrier 暫停真正 recipient agent record 的預留，仍使用既有十秒 timeout。

- 72 個 Stop cases 的舊工具／設定失敗，72 個 rename 對照可保存；每案 fresh request 都成功。
  等待核准及 quota cases 的延遲舊 ID 點擊不能消耗 fresh approval。
- 核對兩個不同 admitted run IDs 與 exact manual／event／schedule／replay origin；
  Stop 的 durable run status／原 timeline 嚴格為 cancelled。
  原代理核准 fence 是原 runtime run ID，轉交 child fence 必須不同，仍保持原對話 context。
- 24 個 Stop／等待核准 cases 的 exact child／own waiting 卡片 cancelled 落盤，
  使用兩秒 durable polling；quota 時已 approved 的設定卡與全部 approved delegation 保留。
  已成功送達的 parent delegation 可保持 succeeded，不取消已完成的送達紀錄。
- 完整原人類 history、unrelated conversations、原 binding、私人指令、重開通知值、
  原 consent、空 sidebar visibility、空 running groups 及零 quota reservations 均核對。
  轉交另比對完整 durable parent profile、兩份 canonical peer／group delegation，
  並確認 child inference 不含原人類／其他聊天 history 或未授權的 owner／peer saved memory。
  原代理 inference 含已人工檢視的對話 history，但無 unrelated history 或未同意的 saved memory。

## 證據

忽略的 `.build/validation/` 保留：

- `settings-workflow-baseline-source.sha256` 與 `settings-workflow-baseline-verified.log`：
  AppModel、WorkflowAppIntegration 與 repository 原產品 source 固定並核對。
- `settings-workflow-focused-v1-source.sha256` 與 `settings-workflow-focused-v1.log`：
  新測試首次編譯 terminal exit 1，未進入執行。
  五處 async 讀取被放入 CustomDump 的同步 autoclosure；改為先 await 到本地值再比對，
  沒有修改產品或放寬任何斷言。
- `settings-workflow-focused-v2-product-verified.log`、`settings-workflow-focused-v2-source.sha256`
  與 `settings-workflow-focused-v2.log`：原產品 source 相符，建置 9.29 秒，terminal exit 0。
  原代理 48 cases（5.987 秒）＋轉交 96 cases（17.492 秒），
  兩 methods／一 suite（23.480 秒）全數通過。
- `settings-workflow-regression-product-verified.log` 與 `settings-workflow-regression-v1.log`：
  原產品 source 再次相符，建置 0.99 秒，terminal exit 0。
  完整 BackgroundDirectChannelPublicationAppTests（7.287 秒）、RoutineDirectSessionTests
  （48.104 秒）與 WorkflowDirectSessionTests（26.347 秒），
  合計 **56 methods／三 suites**（81.740 秒）通過，使用 `swift test --no-parallel` 加上述三 suites filter。
  新原代理 48 cases 6.057 秒、轉交 96 cases 18.235 秒通過。

最後三個產品 source、新 test source 與既有 quota barrier 固定於 `settings-workflow-final-source.sha256`。
最終 source hashes、相對基線的完整 Sources 零差異與 staged diff check 通過；
固定日誌與 hashes 清單保存於 `settings-workflow-evidence.sha256`。

## 邊界

本批只有測試與文件，未作新的 native／standalone build 或全專案無 filter suite，
不借前批建置或 full green 稱新驗收。矩陣使用一個 prompt step，只驗收 notification-only proposals；
其他 workflow 定義／綁定 ABA、多 step 設定、writer-lock、其他 child 核准、
背景 channel 通知設定與保存後故障未作本批獨立新矩陣。
事件及 channel 使用離線 fixtures，未驗證真實外部帳號或 webhook 認證。
未 push、launch、重啟使用者 App／Xcode 或改真實資料，保留 file protection。
整體 partial／48 分類不變，Release／公證、外部帳號與最低 macOS 14 仍待。
