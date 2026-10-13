# 手動設定衝突的側欄核准收尾驗收（2026-10-13）

## 問題與修正

基線 `232d5f3` 已在聊天 binding 失效時自動取消核准。
但手動保存該聊天的 visibility、或修改其代理的通知偏好時，
原設定 CAS 雖會拒絕舊提交，畫面上的舊核准與 broker waiter 仍留到點擊或逾時。
即使最後的 boolean 與核准前相同，保存版本已改變，舊核准仍然失效。

現在原 sidebar review 同時保留完整 AgentSettingsChange 與捕捉當下的
AgentServiceSnapshot revision。原生設定 snapshot 比對相同代理的通知值／revision，
以及相同 account／agent／conversation 的完整 visibility override。
不相符就沿用 exact review ID／fence 收尾，只取消那個核准、保存 direct cancelled 卡片。
人工 updateAgent 保存後也立即投影同一完整 snapshot，通知值變更不依賴 UI boolean
或稍後的 observer timing；核准註冊前再讀一次真正 service snapshot，涵蓋註冊之前的競爭。
早於 review 的排隊 snapshot 不撤銷較新的 proposal。

正常提交在第一個 await 前關聯原 AgentSettingsChangeLifetime。
只在同一完整 change 已有同步保存收據時跳過設定 snapshot 的衝突判定，
避免自己成功保存後的通知 revision／visibility 更新將原 review 誤標為撤銷。
binding、帳號、刪除與 scope 的原撤銷 guard 保留；沒有新增 schema 或核准能力。
通知值未變的人工保存、其他代理的通知／visibility 更新不使原核准失效。
本批只處理帶 sidebar visibility 的核准；單獨通知核准沿用原生命週期與最終 CAS。

## 實際 App 測試

兩個新 methods／38 cases 使用隔離 stores、離線 interactive provider、實際 Send／broker
及 canonical transcript，不直接呼叫 private committer 或偽造保存收據：

- 30 cases：group／direct／mailbox × hide／restore × 五種人工操作。
  三種衝突為 visibility 同值保存、visibility 改後還原、通知偏好改後還原。
  不點舊核准就須自行結束；direct 舊卡片須以 cancelled 落盤。
  兩種正案為保持通知值的 unread metadata 保存、其他代理的通知及 visibility 保存。
  每案再提出 fresh request，延遲舊 ID 點擊不得影響新核准；保存值、私人指令、peer 設定、
  兩次 direct user request 各一次、fresh approved 卡片與零剩餘 quota reservations 均驗證。
- 八 cases：direct hide／restore × sidebar-only／combined notifications × quota 正常／故障。
  真正 agents.json 已保存目標 visibility 後，在真實 afterCommitPersist 暫停額度記帳，
  觀察 seeded service stream 已投影自己的保存，確認原 run 此時仍在等待。
  釋放後正常成功，或在保存後拋記帳錯誤，都須保留真實保存收據、approved 卡片、
  原 user request、重開後設定與零剩餘 reservations。沒有放寬十秒 barrier 時限。

## 日誌與驗證

日誌保留於忽略的 `.build/validation/`：

- `sidebar-manual-review-red-v1.log`：基線產品 source，重建 10.70 秒，terminal exit 1。
  30 cases 中 18 個衝突 cases 留下 pending，六個 direct cases 的舊卡片也沒有 cancelled，
  合計 24 issues；其餘 12 個正案通過。只有記錄失敗之後才拒絕舊 request 釋放 waiter，
  green path 不使用這項測試清理。基線 source hash 與重建後核對紀錄保留。
- `sidebar-manual-review-regression-v1.log`：產品修正後重建 59.38 秒，core 13 methods 通過，
  App 61 methods 中八個新 fixture issues，terminal exit 1。
  30 個人工案例已通過；八個保存收據案例錯在 barrier 內呼叫 reloadWorkspaceData，
  其 MCP config 保存也等待被暫停的 quota actor，導致每案 barrier timeout。
  `sidebar-manual-review-regression-v1.sample.txt` 保存實際測試程序的等待 stack。
  改為等待原 seeded observer 的真實投影，保留原時限、保存收據及完整結果斷言。

- `sidebar-manual-review-regression-v2.log`：最後 source 重建 9.46 秒，terminal exit 0。
  core 13 methods／兩 suites（0.328 秒）＋App 61 methods／三 suites（24.770 秒），
  合計 **74 methods／五 suites** 通過；兩個新 methods／38 cases 全數通過。
  30 個人工 cases 2.683 秒、八個保存收據 cases 0.621 秒。
  完整 AgentManagementAppIntegrationTests、AgentSettingsChangeTests、BoundConversationLookupTests、
  DirectAgentConversationCreationTests 與 AutoReviewAppIntegrationTests 的相關範圍保留。

- `sidebar-manual-review-native-v1.log`：相同產品 source，重用隔離的
  `SidebarReviewNativeV1` DerivedData 增量 arm64 native Debug build，
  terminal exit 0／BUILD SUCCEEDED；`sidebar-manual-review-native-verify-v1.log`
  的獨立 `--xcode-debug` verify terminal exit 0。
  既有 AppIntents dependency warning 與 ad-hoc signing notes 保留。
- `sidebar-manual-review-package-v1.log`：事先不存在的全新
  `SidebarManualReviewPackageV1/Filicon.app` standalone Debug bundle 建置／封裝／內建 verify，
  terminal exit 0；七語各 1,821 keys、0 missing。四個 executables、app／XPC entitlements、
  deep strict signature、KaTeX 0.16.45／20 fonts／MIT 與 Mermaid 11.16.0／72 notices／MIT 通過。

最後產品與兩個測試 source 固定於 `sidebar-manual-review-final-source.sha256`，
兩種 build 後 hashes 與 diff check 通過；日誌、程序 sample 及 hashes 保留於
`sidebar-manual-review-evidence.sha256`。沒有刪除失敗日誌或放寬 protection。

## 邊界

本批為相關回歸，不沿用較早無 filter 全專案成功作為本批 full green。
沒有新的 UI 文案、七語 render、真人／VoiceOver 或真實服務驗收。
原 repository lease 仍不是跨程序 CAS，整體 partial／48 分類不變。
沒有 push、launch、重啟使用者 App／Xcode 或修改真實資料；Release／公證與最低 macOS 14 仍待。
