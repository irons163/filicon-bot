# 背景任務子回合通知核准的清理驗收（2026-10-13）

## 問題與修正

基線 `cfa9d1e` 只把與原背景 run fence 相同的 review ID 納入清理。
真正 SendToAgent 的 peer／delegated group 回應使用獨立 tool run ID，
所以 Stop 已拒絕子回合的設定寫入，原對話仍可保存一張 waiting 通知核准。

現在 settings proposal 在第一次 await 前保留原 BackgroundDirectExecution reference，
沿用原 origin lease，不從相同 payload、後來的 run 或目前選取聊天重新尋找執行。
設定核准檢查會核對同一 execution reference 與原 lease；註冊 native pending 前再次核對完整 review。
只有仍屬於該原執行的設定提案，才將自己獨立的 review ID 納入原 native run 清理，
不要求子 tool run ID 等於 parent run ID。
停止後沿用上一批的 storage-only exact-ID retirement，保留原 binding、已核准轉交、
已同意的設定卡及已保存送達結果，不重取權限或寫入過期聊天 snapshot。
未改工具參數、設定格式、核准要求或 repository 清理能力。

## 實際測試範圍

新增一個 method／**48 cases**，共用既有 routine settings driver，原 24／44 cases 保留。
manual／schedule × peer／delegated group × Stop／rename 對照 ×
工具呼叫前／等待核准／核准後 quota 等待 × 通知開／關。

每案由已人工保存 consent 的 routine 真正呼叫 SendToAgent，先獨立核准轉交，
再由實際 peer provider 呼叫 update_state。核對 parent 原 run fence 與 child 獨立 run fence、
相同原對話 context，不直接呼叫 private committer 或偽造 executor 成功。
quota barrier 暫停真正 recipient agent record 的預留，未放寬兩秒 durable polling／十秒 timeout。

- 24 個 Stop cases 拒絕舊設定，24 個 rename 對照可保存；每案 fresh run 與新核准仍可成功。
  延遲舊 review ID 點擊不能干擾新核准。
- 八個 Stop／approval cases 的未點選 child 核准 cancelled 落盤。
  已同意的 parent delegation 與 quota cases 的 child approved 卡片保留人類決定。
  原 run timeline 取消，成功的 delegation message 送達狀態保留。
- 每案兩個不同已 admitted run IDs、真正 manual／schedule trigger、兩次 peer requests／executor 結果，
  兩份 canonical peer／group delegation、原人類 history、完整 unrelated conversation、
  完整 durable parent profile、recipient 私人指令與重開通知值均核對。
  子 inference 不含原對話人類 history、其他聊天 history 或未授權的 owner／peer saved memory。
  原 consent、空 sidebar visibility、空 running groups 及零 quota reservations 保留。

## 重現與回歸證據

忽略的 `.build/validation/` 保留：

- `settings-child-lifetime-focused-v1.log`：原產品建置 8.40 秒，terminal exit 1，
  48 cases／22.817 秒共 24 issues。其中八個 waiting → cancelled 真正卡片缺陷；
  另 16 個是 fixture 誤把已成功的 delegation delivery 強制視為 cancelled。
  這些成功紀錄正是上一批 published receipt 應保留的結果，不能改產品來取消它們。
- `settings-child-lifetime-focused-v2.log`：原產品 source hashes 相符，建置 10.46 秒，
  terminal exit 1，48 cases／22.828 秒僅八個 waiting 卡片缺陷；其餘 cases 通過。
  測試保留精確 cancelled timeline／核准，允許成功 delegation delivery 保留，
  並增加兩次 canonical delegation 的實際保存比對，沒有放寬任何寫入／原 consent 檢查。
- `settings-child-lifetime-regression-v1.log`：最後 source 重建 37.45 秒，terminal exit 0。
  core 六 methods／一 suite（0.239 秒）＋App 114 methods／五 suites（72.971 秒），
  合計 **120 methods／六 suites** 通過；新 delegated routine 48 cases／10.666 秒全數通過。
  完整保留 DirectAgentBindingPersistenceTests、AgentManagementAppIntegrationTests、
  AutoReviewAppIntegrationTests、RoutineDirectSessionTests、WorkflowDirectSessionTests
  與 BackgroundDirectChannelPublicationAppTests，使用 `swift test --no-parallel` 加上述六 suites filter。

## 建置與邊界

產品 AppModel 及既有 repository、最後 test source 固定於 `settings-child-lifetime-final-source.sha256`。

- `settings-child-lifetime-native-v1.log`：同一產品 source，重用隔離 SidebarReviewNativeV1
  DerivedData，native arm64 Debug build terminal exit 0／BUILD SUCCEEDED。
  `settings-child-lifetime-native-verify-v1.log` 的獨立 `--xcode-debug` verify terminal exit 0。
  既有 AppIntents dependency warning、ad-hoc signing 與 resource-signing script notes 保留。
- `settings-child-lifetime-package-v1.log`：事先不存在的 SettingsChildLifetimePackageV1/Filicon.app，
  standalone Debug build／封裝／內建 verify terminal exit 0；七語各 1,821 keys／0 missing。
  四個 executables、app／XPC entitlements、deep strict signature、
  KaTeX 0.16.45／20 fonts／MIT、Mermaid 11.16.0／72 notices／MIT 通過。

兩種 build 後 source hashes 及 staged diff check 通過，固定日誌與 hashes 清單
保存於 `settings-child-lifetime-evidence.sha256`。原紅燈及成功送達紀錄的 fixture 修正均保留。

本批為相關回歸，未重跑全專案無 filter suite，不借先前 full green。
新矩陣只驗收 routine native parent → peer／group 的 notification-only proposals；
其他種類 child 核准、workflow／channel 通知與 late-registration writer-lock 場景未作獨立新驗收。
未 push、launch、重啟使用者 App／Xcode 或改真實資料，保留 file protection。
整體 partial／48 分類不變，Release／公證、外部帳號與最低 macOS 14 仍待。
