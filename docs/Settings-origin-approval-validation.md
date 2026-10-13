# 原生對話設定請求的原始綁定驗收（2026-10-13）

## 問題與修正

基線 `d7869bf` 已能撤銷人工偏好衝突，但 notification-only review 沒有
保留原生 Send 當下的對話 lifetime。原對話 account／agent binding 改掉再還原後，
只檢查當前 routing 會讓舊請求繼續取得核准並保存通知偏好。
改動可發生在模型呼叫工具前、等待核准中，或核准後等待 quota 預留時。

現在 native startTurn 在任何 Task／await 前捕捉原 scope lease，
由 management session closure 傳入 settings review，直到最終同步保存。
不在工具呼叫或核准後重新捕捉，不依 payload 或較新的 turn 尋找替代 lease。
原 conversations metadata 撤銷同步移除該失效 review，沿用 exact ID／fence
取消 broker waiter 與未點選的 waiting 卡片；fresh turn 保留獨立的新核准。

AgentService 在真正同步保存時持有原 origin scope lock。
含 visibility 的保存順序為 binding lease → origin scope → settings lifetime → disk save，
鎖內沒有 repository call／await。這也保護 MainActor 檢查至 service actor 寫入間的空隙。
group／mailbox 保留原 session／routing 規則，notification-only 不取得 sidebar unique binding lease。
不新增模型參數、工具權限、持久設定格式或 UI 文案。

已核准卡片的 approved 記錄人的同意，並非保存成功的收據：
同意後、保存前失效會拒絕寫入，但仍保留同意紀錄。
真正保存完成後才發生 origin 撤銷或 quota 記帳故障，則保留原 proposal 的同步保存收據及設定。

## 實際測試範圍

新增兩個 methods，並擴充兩個既有 receipt methods，共新增 **44 cases**。
使用隔離 App stores、離線 interactive provider、真正 Send／broker、原生卡片 intent
及 quota fault point，不直接呼叫 private committer、不捏造工具成功或保存收據：

- 30 cases：原對話 account ABA／agent ABA、改名、peer binding ABA、暫時 duplicate history，
  各測工具呼叫前／等待核准／核准後 quota 等待與通知開／關。
  12 個原對話 ABA cases 必須拒絕舊請求；18 個對照 cases 仍可核准。
  每案再送 fresh request，延遲舊 review ID 點擊不得影響它。
  核對真實 executor 結果、canonical 卡片、兩次 user request 各保存一次、
  原 owner binding／私人指令、完整 durable peer profile、通知值、空 visibility 及零 quota reservations。
- core 兩 cases：notification-only／combined settings 的原 lease 已失效，
  同一 scope 的 fresh lease 同時有效。service 必須拒絕舊 lease、沒有收據或偏好寫入；
  fresh lease 可保存，原 lease 仍失效，重開偏好／visibility 正確且原 conversation 完整不變。
- 既有 sidebar receipt method 由八擴充至 16 cases，notification receipt method 由四至八 cases。
  真正 agents.json 保存後暫停 quota，先觀察原 seeded stream 的設定投影，
  新增 origin binding ABA，再釋放正常或 afterCommitPersist 故障。
  原工具結果、approved 卡片、重開設定與零 reservations 仍成立，共新增 12 cases。

共用 reservation helper 改名為 AgentSettingsReservationBarrier，新增 agent record key，
仍在真實 quota ledger 已持久預留、service 尚未保存時暫停；原 sidebar reservation cases 保留。
未放寬兩秒撤銷檢查或十秒 barrier timeout。

## 重現與回歸證據

忽略的 `.build/validation/` 保留所有日誌：

- `settings-origin-red-v1.log`：原產品 source、新測試建置 35.54 秒，terminal exit 1。
  macOS 鎖定令 protected agents.json 重新開啟出現 EPERM／Code 257，未到核准場景。
  這是環境阻擋，不能當功能紅燈。使用者解鎖後重跑，保留原 file protection。
- `settings-origin-red-v2.log`：相同原產品 source hashes 相符，使用 v1 已建置的測試程式，
  terminal exit 1，30 cases／10.915 秒。12 個原對話 ABA cases 共 48 issues，
  實際 stale pending、錯誤保存與 executor 結果均重現；18 個對照 cases 通過。
  僅在記錄失敗後點選殘留舊核准，以同時驗證實際保存並釋放 waiter；
  green path 必須自行收尾。
- `settings-origin-regression-v1.log`：最後 source 重建 64.96 秒，terminal exit 0。
  core **28 methods／三 suites（0.455 秒）**，App **66 methods／三 suites（31.884 秒）**，
  合計 **94 methods／六 suites**，新增 44 cases 全數通過。
  原對話 30 cases 2.817 秒、core 兩 cases 0.017 秒，
  sidebar／notification receipts 16／八 cases 分別 1.302／0.623 秒。
  保留既有其他測試的 redundant `#require` 編譯 warnings。

相關回歸完整保留 AgentManagementAppIntegrationTests、AgentSettingsChangeTests、
AgentManagementSessionTests、BoundConversationLookupTests、DirectAgentConversationCreationTests
與 AutoReviewAppIntegrationTests，執行方式為 `swift test --no-parallel` 加上述六 suites filter。

## 建置與邊界

- `settings-origin-native-v1.log`：同一產品 source、重用隔離的
  SidebarReviewNativeV1 DerivedData，native arm64 Debug build terminal exit 0／BUILD SUCCEEDED。
  `settings-origin-native-verify-v1.log` 獨立 `--xcode-debug` verify terminal exit 0。
  既有 AppIntents dependency warning、ad-hoc signing 與 resource-signing script notes 保留。
- `settings-origin-package-v1.log`：事先不存在的 SettingsOriginPackageV1/Filicon.app，
  standalone Debug build／封裝／內建 verify terminal exit 0；七語各 1,821 keys／0 missing。
  四個 executables、app／XPC entitlements、deep strict signature、
  KaTeX 0.16.45／20 fonts／MIT、Mermaid 11.16.0／72 notices／MIT 通過。

最後兩個產品 source、四個測試／helper source 固定於 `settings-origin-final-source.sha256`，
兩種 build 後 hashes 及 staged diff check 通過；固定清單的本批日誌與 hashes
保留於 `settings-origin-evidence.sha256`。環境失敗與真正紅燈日誌均保留，未降低 protection。

本批為相關回歸，未重跑全專案無 filter suite，不沿用較早 full green。
沒有真人／VoiceOver、外部帳號、routine／delegated host 的獨立新驗收；
原生共用接線不等於每個 host 都完成驗證。原 repository lease 不改成跨程序 CAS，
整體 partial／48 分類不變。未 push、launch、重啟使用者 App／Xcode 或修改真實資料；
Release／公證與最低 macOS 14 仍待。
