# 單獨通知核准的自動收尾驗收（2026-10-13）

## 問題與修正

基線 `94126ae` 只為含 visibility 的 settings proposal 保留原 review。
單獨 notify_on_updates 的核准雖由最終 CAS 阻止覆寫人工修改，
人工切換再還原偏好後，舊 pending／broker waiter 及 direct waiting 卡片仍殘留。
另外同一 lifetime 的兩個不同同值 proposal 原先完全相等，
新的未提交 proposal 可讀到先前 no-op 提交的保存收據。

現在每次 host 建立 AgentSettingsChange 時產生獨立、暫存的 proposalID，
設定核准與保存收據都綁定同一完整 proposal。它不是模型參數，也不寫入 agents.json，
不改 tool schema、設定檔格式或核准權限。
原 SidebarSettingsReview 推廣為 AgentSettingsReview：通知核准保留原 context、generation、
proposal、service snapshot revision、exact pending 與撤銷狀態，不取得聊天 binding lease；
含 visibility 的核准仍保留原 binding lease 直到保存，原 ABA／分頁規則保留。

手動通知保存與 service stream 依原偏好值／revision 取消失效 proposal。
核准註冊、等待結束、進入 committer 及 quota 等待後都核對同一 review reference，
不以相同 payload 尋找較新的核准。只取消原 review ID／fence，原生 cancelled 卡片落盤，
第一份 waiting 保存途中撤銷也沿用原 host context 修補。
同步保存收據仍保護自己成功提交後的 snapshot 與記帳故障；
只在相同 proposal 有真實收據時採用，不沿用先前同值請求的收據。

單獨通知 proposal 不取得 sidebar lease，手動隱藏聊天不改通知 revision；
group 可在沒有／多重 bound history 時提出通知核准，mailbox 仍保留既有 canonical route guard。
通知值未變的人工保存、其他代理更新與同回合 profile 核准保持獨立。
Stop、帳號、刪除、原 session lifetime 及最後 service CAS 保留。

## 實際測試範圍

四個新 App methods／33 cases、一個新 core method，加上原 SQLite method 的兩個通知 cases，
合計新增 36 cases；原側欄 cases 不刪除。使用隔離 stores、離線 provider、真正 Send／broker，
不直接呼叫 private committer、不偽造工具成功或保存收據：

- 24 cases：group／direct／mailbox × 開／關通知 × 人工偏好 ABA、同值保存、
  owner sidebar 保存、peer 通知及 sidebar 保存。六個 ABA cases 不點舊核准即須結束，
  direct 舊卡片 cancelled 落盤；18 個正案仍可核准。每案再提出 fresh request，
  延遲舊 ID 點擊不影響新核准，direct 兩次 user request 各保存一次，重開偏好與私人指令保留。
- 同 origin／run 同時等待通知及 profile 核准；人工通知 ABA 只撤銷前者，
  profile 改名仍可核准保存，完整 peer profile 與私人指令保留。
- group／mailbox × 沒有 bound chat／兩個 bound histories（其中一個隱藏），共四 cases。
  三個正案的通知核准可保存；mailbox duplicate 沿用原 canonical route 的拒絕，
  要求 provider 尚未進入、實際 delivery 為 failed、沒有核准或偏好寫入。
  四案原 visibility 設定均不變。
- direct 開／關 × quota 正常／afterCommitPersist 故障，共四 cases。
  真正 agents.json 已保存後暫停 quota，先觀察原 seeded stream 投影自己的偏好；
  釋放後核對 approved 卡片、唯一 user request、保存後故障仍成功、重開值與零 reservations。
  共用 AgentSettingsCommitBarrier 保留原八個 sidebar receipt cases。
- 原 SQLite writer-lock method 擴充成 sidebar／notification-only × 兩方向，共四 cases。
  通知兩 cases 在 waiting 卡片已在記憶體、尚未落盤時真正手動修改偏好再還原；
  釋放空 transaction 後 cancelled 卡片落盤，通知／visibility 與 user history 保留。
- core：兩個不同的同值 no-op proposals 共用 lifetime；第一個保存後關閉 lifetime，
  新 proposal 的提交被拒絕，且不能取得第一個的收據；原收據仍可讀。

## 證據與測試準備

日誌保留在忽略的 `.build/validation/`：

- `notification-retirement-red-v1.log`：原產品 source 重建 10.76 秒，terminal exit 1。
  core 收據混用一個 issue；App 兩 methods／25 cases 共 25 issues。
  真正 pending 殘留與兩個 direct cancelled 狀態缺陷重現；
  另外兩個 direct sidebar 正案因隱藏後 selection 已移走，測試點擊路由不正確。
- `notification-retirement-red-v2.log`：修正上述 fixture 路由，產品 source hash 不變，terminal exit 1。
  core 一個 issue；24 個 App cases 六個 ABA 共八 issues，18 個正案通過。
  同 run case 的一個 pending issue 及一個 peer 比對 fixture issue 保留。
  後者是 persisted JSON 毫秒 Date 與原記憶體 Date 的精度差異；
  改成在 run 前讀取原 durable peer，保留完整 profile 比對。
- `notification-retirement-red-v3.log`：原產品 source hash 相符，重建 10.35 秒，
  同 run case terminal exit 1／一個真正 pending 殘留 issue，完整 peer 比對通過。

失敗基線只在記錄 pending 殘留後拒絕舊 request，避免等待五分鐘；
green path 必須自行收尾。沒有放寬兩秒撤銷檢查或十秒 quota barrier。

- `notification-retirement-regression-v1.log`：產品修正後重建 107.99 秒，core 27 methods／
  三 suites 通過，App 65 methods／三 suites 中一個新 fixture issue，terminal exit 1。
  mailbox duplicate 在原 canonicalPeerContext 的 unique binding lookup 就被拒絕，
  fixture 誤等一個不會出現的工具核准。改為核對 provider 未進入、delivery failed、
  沒有 pending／設定寫入，沒有放寬原 routing guard。其餘新通知撤銷、SQLite 及收據 cases 通過。
  此次大範圍重建亦保留既有其他測試的 Optional-context `#require` 編譯 warnings。

- `notification-retirement-regression-v2.log`：最後 source 重建 10.68 秒，terminal exit 0。
  core 27 methods／三 suites（0.441 秒）＋App 65 methods／三 suites（27.240 秒），
  合計 **92 methods／六 suites** 通過，新增 36 cases 全數通過。
  24 個人工通知 cases 2.094 秒、同 run profile 核准 0.042 秒、四個 routing cases 0.166 秒、
  四個通知保存收據 cases 0.298 秒；原 SQLite method 擴充後四 cases 0.244 秒。
  完整 AgentManagementAppIntegrationTests、AgentSettingsChangeTests、AgentManagementSessionTests、
  BoundConversationLookupTests、DirectAgentConversationCreationTests 與 AutoReviewAppIntegrationTests 保留。

- `notification-retirement-native-v1.log`：相同產品 source、重用隔離的
  `SidebarReviewNativeV1` DerivedData 增量 arm64 native Debug build，
  terminal exit 0／BUILD SUCCEEDED；`notification-retirement-native-verify-v1.log`
  的獨立 `--xcode-debug` verify terminal exit 0。
  既有 AppIntents dependency warning、ad-hoc signing 與 resource-signing script notes 保留。
- `notification-retirement-package-v1.log`：事先不存在的全新
  `NotificationRetirementPackageV1/Filicon.app` standalone Debug bundle 建置／封裝／內建 verify，
  terminal exit 0；七語各 1,821 keys／0 missing。四個 executables、app／XPC entitlements、
  deep strict signature、KaTeX 0.16.45／20 fonts／MIT、Mermaid 11.16.0／72 notices／MIT 通過。

最後兩個產品 source、三個測試 source 固定於 `notification-retirement-final-source.sha256`，
兩種 build 後 hashes 與 diff check 通過；全部本批日誌與 hashes 保留於
`notification-retirement-evidence.sha256`，沒有刪除失敗日誌或降低 protection。

## 邊界

本批為相關回歸，未重跑全專案無 filter suite，不借較早 full green 作為本批成功。
沒有新增 UI 文案、真人／VoiceOver、外部帳號或新核准能力驗收。
原 repository lease 不改成跨程序 CAS，整體 partial／48 分類不變。
未 push、launch、重啟使用者 App／Xcode 或改真實資料；Release／公證與最低 macOS 14 仍待。
