# 背景任務停止後的原生核准卡收尾驗收（2026-10-13）

## 問題與修正

基線 `956c804` 的 task Stop／停用後還原／定義修改後還原已能阻止通知設定寫入，
但取消的 background execution lease 不能再保存整份聊天 snapshot。
普通 routine／workflow 缺少 bound wake 原有的 storage-only retirement，
磁碟可殘留 waiting 核准與 running 執行卡；延遲的非同步取消有時才保存完成。

現在原 BackgroundDirectExecution 記錄相同 origin／run fence 實際註冊的 review IDs。
普通 routine／workflow 停止或 execution lease 撤銷後，在釋放 running 前沿用原生精確 ID 清理：
repository 比對原 durable account／agent binding，只收尾原 run ID、原 review IDs 的未完成列，
不保存過期聊天 snapshot、不增加內容或重取執行權限。
卡片 snapshot 即使在 finalizing 期間也保持原 execution lease，
不以 account lease 替代，阻止較晚快照把已取消的 timeline 寫回 running。
UI 只在原 account generation／binding 仍相同時投影該 run 狀態及相同 ID／payload 的 cancelled 卡片。
原 bound wake／channel human turn 的既有分支保留。

repository 同時收尾相同 run ID 的 unfinished timeline；已保存回覆的 succeeded message、
已完成 timeline、approved 人類決定、其他 timeline／review 與聊天內容保持不變。
已公開回覆後、背景工作尚未完成的 timeline 可取消，成功回覆仍保存。
工具權限、設定 CAS、保存收據、設定格式與 UI 文案均不變。

## 實際測試範圍

新一個 App method／**44 cases**，加上既有 core method 的一個 published case，
共新增 **45 cases**。原 routine 通知 24 cases 改用同一 driver，未刪除既有案例。

- manual／schedule × 通知開／關 × Stop、enabled ABA、同代理的其他 routine enabled ABA，
  各測工具前／核准中／核准後 quota 等待，共 36 cases。
- manual／schedule × 通知開／關 × 真正人工編輯 prompt 後還原，
  測工具前／核准中，共八 cases。人工 definition 保存本身使用 quota，未假稱測到被同一 quota 阻塞的保存後場景。
- 32 個 task 撤銷 cases 拒絕舊工具；12 個其他 routine 對照 cases 可保存，且其他 routine 不被排程執行。
  每案 fresh request 成功，舊 ID 點擊不影響新核准。
  enabled／definition ABA 另以舊 consent 實際重試，必須在 provider 前被拒絕；
  重新人工檢視後才啟動新 run。未變定義的 Stop／對照沿用原 consent。
- 真正 executor 結果、兩個不同已 admitted run IDs、manual／schedule trigger、
  cancelled 原 task anchor／timeline、exact cancelled／approved 卡片、完整 canonical 人類 history、
  完整 unrelated conversation、私人指令、重開偏好、空 visibility 與零 quota reservations 均核對。
- core 原八 cases 增補 exact timeline／其他 timeline／approved review 保護；
  新 published case 保留成功 body／delivery，同時取消未完成的原 timeline。
  wrong owner／run、human row、completed row、rebound／deleted owner、SQL failure rollback、
  replay 冪等性與 unread 完整比對保留。

## 重現與測試準備

忽略的 `.build/validation/` 保留：

- `settings-task-lifetime-focused-v1.log`：原產品建置 8.65 秒，terminal exit 1。
  原 24 cases 通過，新 44 cases／3.999 秒共 12 個 waiting → cancelled 差異。
  immediate 讀取可能受非同步保存時序影響，因此未把全部差異直接當持久缺陷。
- `settings-task-lifetime-focused-v2.log`：原產品 source hash 相同，建置 9.84 秒，terminal exit 1。
  每個 cancelled 卡片給兩秒真正 durable polling；44 cases／21.647 秒仍八個 waiting 缺陷。
  其餘四個先前差異可在非同步保存後完成，失敗日誌均保留。
- `settings-task-lifetime-core-red-v1.log`：原 repository、增補後的 core fixture，建置 9.43 秒，
  terminal exit 1，八 cases／0.081 秒中一個 exact timeline 沒有取消的差異。
- `settings-task-lifetime-regression-v1.log`：第一版修正建置 38.69 秒，terminal exit 1。
  core 六 methods／一 suite（0.252 秒）通過，新 44 cases 4.654 秒通過；
  App 95 methods／三 suites（48.338 秒）中，原 binding ABA method 新增的 run 終態斷言有八個 fixture issues。
  單一 proposal 撤銷可令仍有效的 host task 以 failed 結束，並不一定是 cancelled。
  測試保留精確 cancelled 核准卡，僅對該既有提案情境允許 failed／cancelled 的持久終態；
  真正 Stop／definition 撤銷仍嚴格要求 cancelled run。另補公開回覆與未完成 timeline 的獨立清理案例。
- `settings-task-lifetime-regression-v2.log`：增補 published case 與終態 fixture 後，
  建置 45.06 秒，terminal exit 1；core 六 methods／一 suite（0.241 秒）通過。
  App 113 methods／五 suites（65.018 秒）一個真正 late snapshot issue：
  manual Stop／等待核准／開通知的原執行 timeline 已取消後又被保存為 running。
  根因為 finalizing card snapshot 改用 account lease，繞過已撤銷的 execution lease。
  移除該替代路徑，保留原 lease 與精確 ID retirement，不放寬 timeline 終態檢查。
- `settings-task-lifetime-regression-v3.log`：最後 source 重建 30.45 秒，terminal exit 0。
  core 六 methods／一 suite（0.231 秒）＋App 113 methods／五 suites（58.390 秒），
  合計 **119 methods／六 suites** 通過，新增 45 cases 全數通過。
  原 routine 通知 24 cases 2.339 秒、新 task lifecycle 44 cases 4.090 秒。
  完整保留 DirectAgentBindingPersistenceTests、AgentManagementAppIntegrationTests、
  AutoReviewAppIntegrationTests、RoutineDirectSessionTests、WorkflowDirectSessionTests
  與 BackgroundDirectChannelPublicationAppTests，使用 `swift test --no-parallel` 加上述六 suites filter。

## 建置與邊界

最後兩個產品 source 與兩個測試 source 固定於 `settings-task-lifetime-final-source.sha256`。

- `settings-task-lifetime-native-v1.log`：同一產品 source，重用隔離 SidebarReviewNativeV1
  DerivedData，native arm64 Debug build terminal exit 0／BUILD SUCCEEDED。
  `settings-task-lifetime-native-verify-v1.log` 的獨立 `--xcode-debug` verify terminal exit 0。
  既有 AppIntents dependency warning、ad-hoc signing 與 resource-signing script notes 保留。
- `settings-task-lifetime-package-v1.log`：事先不存在的 SettingsTaskLifetimePackageV1/Filicon.app，
  standalone Debug build／封裝／內建 verify terminal exit 0；七語各 1,821 keys／0 missing。
  四個 executables、app／XPC entitlements、deep strict signature、
  KaTeX 0.16.45／20 fonts／MIT、Mermaid 11.16.0／72 notices／MIT 通過。

兩種 build 後 source hashes 及 staged diff check 通過，固定日誌與 hashes 清單
保存於 `settings-task-lifetime-evidence.sha256`。原紅燈、fixture 修正與 late snapshot 失敗日誌均保留。

本批為相關回歸，未重跑全專案無 filter suite，不借先前 full green。
新設定矩陣只驗收 routine native run fence；workflow／background channel 沿用完整既有回歸，
不當作其通知、delegated child、外部服務與保存後故障都已獨立新驗收。
未 push、launch、重啟使用者 App／Xcode 或改真實資料，保留 file protection，
整體 partial／48 分類不變；Release／公證、外部帳號與最低 macOS 14 仍待。
