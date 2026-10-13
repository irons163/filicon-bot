# Workflow 第二步設定核准與完成紀錄驗收（2026-10-13）

## 範圍

基線 `365d9d0`；產品程式未變，新增一個實際 App method／**72 cases**。
manual／schedule × 原代理／peer／delegated group × Stop／rename 對照 ×
工具前／等待核准／核准後 quota 等待 × 通知開／關。
沿用上一批 driver，新增可選的兩步流程；原 144 個四入口 cases 的預設行為及斷言保留。

## 實際流程與斷言

每案從已保存人工 direct-session consent 的真正 workflow runner 啟動。
第一步先透過原生卡片核准自己的通知設定，再以真正 SendMessage 保存回覆。
第二步才提出目標通知設定；轉交案例先另行核准 SendToAgent，再由 recipient provider 提案。
provider 即使 Stop 後仍嘗試真正 executor，quota 等待也沿用真正 recipient reservation barrier。
第一步與原代理第二步的 fence 保持同一 runtime run ID，核准 ID 各自不同；
peer／group 第二步的 child fence 仍是獨立 run ID。

到達第二步邊界後，確認只有一張 running workflow timeline，
其 assistant message ID 與 runtime run ID 不同。
從 canonical store 讀出完整第一步回覆與 approved review rows，
先確認回覆內容、succeeded delivery／timeline 及 approved 核准，再完整保留到每次執行收尾。

- 36 個 Stop cases 拒絕第二步舊設定，原 workflow status 及精確第二步 timeline cancelled。
  12 個 Stop／等待核准 cases 的原核准 cancelled 落盤，保留兩秒 durable polling。
  quota 時已 approved 的卡片及已完成的 delegation delivery 保留。
- 第一個已完成的 step 不被原 runtime run ID 的取消誤傷；完整回覆、執行卡、
  核准 row 在取消後及 fresh run 後均逐一相等，兩次第一步真實工具／publication 結果都成功。
- 36 個 rename 對照可保存；每案 fresh run 都成功，舊 review ID 點擊不消耗新核准。
  兩個不同 admitted runtime run IDs、exact manual／schedule origin、原 consent、
  原 binding、人類 history、完整 unrelated conversations、recipient 私人指令、
  重開通知值、空 visibility、空 running groups 及零 quota reservations 均核對。
  轉交另核對完整原 owner profile、兩份 canonical delegation 與既有 child history／memory 隔離。

第一步原 owner 初始值設為第二步目標值的相反值；它的第一次設定核准是同值提案，
仍須獨立明示核准。fresh 原代理流程的第一步可把前次成功值改回，
第二步再經新核准保存目標值；每次都核對實際 executor 結果，未合成成功 receipt 或 run。

## 證據

忽略的 `.build/validation/` 保留：

- `settings-workflow-step-baseline-source.sha256` 與 `settings-workflow-step-baseline-verified.log`：
  AppModel、WorkflowAppIntegration 與 repository 原產品 source 固定並核對。
- `settings-workflow-step-focused-v1-source.sha256` 與 `settings-workflow-step-focused-v1.log`：
  原產品＋新 test source／既有 quota barrier，建置 9.45 秒，terminal exit 0。
  新一 method／72 cases（20.650 秒）首次全數通過。
- `settings-workflow-step-regression-product-verified.log` 與 `settings-workflow-step-regression-v1.log`：
  原產品 source 再次相符，建置 1.08 秒，terminal exit 0。
  完整 BackgroundDirectChannelPublicationAppTests（7.953 秒）、RoutineDirectSessionTests
  （49.768 秒）與 WorkflowDirectSessionTests（44.429 秒），
  合計 **57 methods／三 suites**（102.152 秒）通過，使用 `swift test --no-parallel` 加上述三 suites filter。
  新 72 cases 19.440 秒；原單步 48／96 cases 分別 6.296／16.848 秒通過。

最後三個產品 source、新 test source 與既有 quota barrier 固定於 `settings-workflow-step-final-source.sha256`。
最終 source hashes、相對基線的完整 Sources 零差異及 staged diff check 通過；
固定日誌與 hashes 清單保存於 `settings-workflow-step-evidence.sha256`。

## 邊界

本批只有測試與文件，未作新的 native／standalone build 或全專案無 filter suite，
不借前批建置或 full green 稱新驗收。新矩陣是兩個 prompt steps 的 manual／schedule
notification-only proposals；event／replay 多步、第三步以上、定義／綁定 ABA、writer-lock、
其他 child 核准及背景 channel 通知設定未作本批獨立新矩陣。
離線 fixtures 不代表真實外部帳號、channel 傳輸或 webhook 認證完成驗收。
未 push、launch、重啟使用者 App／Xcode 或改真實資料，保留 file protection。
整體 partial／48 分類不變，Release／公證、外部帳號與最低 macOS 14 仍待。
