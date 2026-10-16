# 背景 admission 私人身分驗收（2026-10-16）

接續 `2e4a844`。綁定的 workflow／routine 等待舊取消清理時，尚未建立執行
物件；agent 的私人 persona 或模型改動再還原後，最終 binding digest 仍能
通過，舊工作便可重新進入推論。原推論身分 lease 在實際開始 turn 才取得，
無法涵蓋前面的 metadata 與清理等待區間。

AgentService 新增以 agentID 原子取得 profile 與既有 direct turn identity
lease 的 overload，在同一 actor turn 完成。兩個背景直接執行入口在讀取
canonical metadata 前取得此配對，將該 lease 與原帳號／run lease 合併，
等待清理後重驗，並傳入原 BackgroundDirectExecution，讓後續驗證、事件、
工具與同步 commit 沿用原私人身分。私人 persona／模型／封存變更不能藉
還原值恢復舊 lease；沿用既有 presence／unread／通知設定的判定規則。

## 重現與定向驗證

正式 red 一 method／四參數 cases／16 issues（1.016 秒），terminal exit 1。
以真正 LocalToolRuntime／具 receipts 驗證的 LocalToolProcessHost，將舊清理
暫停在 local helper cancel 完成、coordinator cancel 之前。手動／排程的
新 workflow 已進入等待，再經原生 updateAgent 改私人 instructions 或 model
並還原；原 binding digest／身分比對通過，舊工作仍進入推論並完成通知設定
修改。765 份來源逐份核對，當時產品未改。

原四 cases 不改的 initial green 全過（0.728 秒），terminal exit 0、765
份來源核對；沒有放寬等待或歷史／profile／run 比對。

擴充為四 methods／20 參數 cases，包含 workflow／routine 的手動／排程：

- 十二 cases 在私人 persona、模型或封存狀態改動再還原後，舊工作取消，
  無新推論／核准、無設定效果，舊 run／完整 canonical 訊息及 peers 不變。
- 四 cases 更新在線狀態與未讀數，原工作仍能等清理完成，經人工核准後成功。
- 四 cases 撤銷再建立內容相同但 UUID 不同的 session 同意，拒絕舊 admission；
  隨後新 run 能取得自己的核准並成功，舊 run ID 不被補入 canonical 歷史。
  所有 cases 亦檢查沒有降級到 text-only inference，以及零 reservations。

最後 focused 整個 WorkflowDirectSessionTests 的 25 methods／一 suite 全通過
（52.167 秒），terminal exit 0、零 issues；新增 20 cases 與原有各工作／核准
矩陣皆通過，765 份來源逐份核對。

最後相關回歸沿用 root／分頁／導覽、quota／刪除、routine／workflow、背景
工作、圖庫與核准範圍，348 methods／25 suites、四 runners 全通過，terminal
exit 0、零 issues；App 297 methods／18 suites（327.939 秒），保存 638 PNG
與 hashes。Focused／related 的 765 份來源完全相同。

最後完整串行 2432 Swift Testing methods／271 suites，另 135 XCTest，terminal
exit 0、零 issues；Swift Testing 與 XCTest 各 17 runners，兩個外部 live
methods 未啟用。App 976 methods／108 suites（782.842 秒），保存 2361 PNG
與 hashes。Focused／related／full 的 765 份來源完全相同；新增 20 cases
與原有工作／核准矩陣在這輪皆通過。

## 建置、語系與固定證據

macOS 26.7／25G229、Xcode 27.0／27A266a、Swift 6.4。原生 Debug、雙架構
Release build／verify，以及全新獨立 ad-hoc Release package 全部 terminal
exit 0，建置前後的 765 份來源核對一致。四個執行檔為 App、local tool helper、
update helper 與 local tool XPC service：

| Bundle | 架構 | 執行檔 slices | hardened runtime slices | regular files |
| --- | --- | ---: | ---: | ---: |
| 原生 Debug | arm64 | 4 | 0 | 126 |
| 原生 Release | arm64、x86_64 | 8 | 8 | 126 |
| 獨立 Release | arm64 | 4 | 4 | 124 |

全部 slices 的 minos 為 14.0，ad-hoc flags 與 deep／strict codesign 檢查通過；
這是 metadata 與簽章驗證，不代表已在 macOS 14 實機執行。三份 bundle 的
七語 catalog 各 1822 keys、零缺漏，逐份解碼 map 與來源完全相同。
Debug／Release／獨立 package 的 warning lines 分別為 1／13／6，建置無
errors；完整訊息保存於 result／build logs。

本批證據前綴為 `.build/validation/background-identity-`。固定 manifest 保存
定向歷程 14 files、最後完整驗收 6 files，以及主 evidence 的 33 files；
沒有 self hash 或以 glob 混入其他批次。9 份直接 manifests 共 4193 筆
SHA-256 entries 逐筆核對，涵蓋最後來源、related 的 638 PNG、full 的
2361 PNG、三份 bundle 與固定歷程。提交前核對完成，提交後再核對同一份
manifest；reports 不納入自身 hash。

獨立產物為 `.build/validation/BackgroundIdentityReleasePackageV1/Filicon.app`。

## 邊界

這批僅補原子 profile／私人 turn lease 在綁定 workflow／routine admission
中的傳遞；沿用既有 private turn identity 語意，不宣稱所有 profile 欄位、
聊天身分變更、排隊入口或跨 store／process snapshot／交易均已統一。
schema、配額協定、檔案保護與七語 catalog 未改。上一批單次 workflow
等待逾時的確切原因仍未宣稱定位。真人 UI／VoiceOver、最低 macOS 14 runtime、
外部帳號與公證等仍待。只用隔離 fixtures，未 launch／終止／重啟使用者 App
或 Xcode、改真實帳號或聊天、push 或發版；整體 partial／48 分類不變。
