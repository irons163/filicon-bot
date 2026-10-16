# 背景工作等待取消清理驗收（2026-10-16）

接續 `b90c95e`。追查上一批 workflow 等待逾時時，找到獨立可控重現的競態：
同聊天的舊取消清理尚未完成，workflow／routine 直接執行已能開始新推論；
舊清理稍後呼叫 coordinator.cancel，會取消新工作。原人工送出已有等待，
背景直接執行入口缺少這個交接。

現在兩個背景入口在發布 running／執行物件之前，等待該聊天目前與後續排隊
的取消清理完成；每次等待檢查 Task cancellation，之後再檢查原 account lease，
沿用既有 busy／binding／canonical 驗證及同一 MainActor 上的執行預留。等待
不阻塞 MainActor，亦不取消共用清理；沒有綁定的背景入口維持原處理方式。

## 重現與定向驗證

最初測試編譯因 CustomDump autoclosure 不支援 async 比對失敗；改為先 await
取得同一結果再比對，產品未改，完整 compile log／exit 1 保留。
擴充 routine 案例時另因私有 automationService 存取而未能編譯，改為沿用
既有測試的唯讀隔離歷程快照，不開放產品私有狀態；此輪 compile log／exit 1
亦保留，沒有將任何 compile failure 當作功能 red。

正式 red 一 method／兩參數 cases／10 issues（0.425 秒），terminal exit 1。
使用真正 LocalToolRuntime、具 receipts 驗證的 LocalToolProcessHost 及隔離
workspace read，將舊清理停在 local helper cancel 完成、coordinator cancel
之前。舊 workflow 已取消並退場；手動／排程的新 workflow 仍過早進入推論
並發布核准，釋放舊清理後新 run 未成功、工具未完成、通知設定未變。765
份來源逐份核對，當時產品來源未改。

原兩 cases 不改的 initial green 全過（0.480 秒），terminal exit 0、765
份來源核對；沒有放寬等待期限或歷史／profile／run 比對。

最後新增三 methods／七參數 cases：workflow 手動／排程、同聊天由舊 workflow
取消後啟動 routine 的手動／排程，以及等待期間再排一輪清理、明確取消
workflow、隔離帳號失效。核對清理完成前無新推論／核准、重新取得人工核准
後成功、已撤銷工作不啟動、舊 run 與完整 canonical 歷史／peer 不變、profile
只有預期通知變更，以及零 reservations。

最後 focused 整個 WorkflowDirectSessionTests 的 18 methods／一 suite 全通過
（54.382 秒），terminal exit 0、零 issues，765 份來源逐份核對。三個新增
methods 的七 cases 與既有 72-case 多步驟核准矩陣皆通過。

最後相關回歸沿用 root／分頁／導覽、quota／刪除、routine／workflow、背景
工作、圖庫與核准範圍，341 methods／25 suites、四 runners 全通過，terminal
exit 0、零 issues；App 290 methods／18 suites（344.218 秒），保存 638 PNG
與 hashes。Focused／related 的 765 份來源完全相同。

最後完整串行 2425 Swift Testing methods／271 suites，另 135 XCTest，terminal
exit 0、零 issues；Swift Testing 與 XCTest 各 17 runners，兩個外部 live
methods 未啟用。App 969 methods／108 suites（811.012 秒），保存 2361 PNG
與 hashes。Focused／related／full 的 765 份來源完全相同；原 72-case workflow
矩陣與新增七 cases 在這輪皆通過，未放寬原斷言或期限。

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

本批證據前綴為 `.build/validation/background-cancellation-`。固定 manifest
保存定向歷程 22 files、最後完整驗收 6 files，以及主 evidence 的 33 files；
沒有 self hash 或以 glob 混入其他批次。9 份直接 manifests 共 4201 筆
SHA-256 entries 逐筆核對，涵蓋最後來源、related 的 638 PNG、full 的
2361 PNG、三份 bundle 與固定歷程證據。提交前核對完成，提交後再核對
同一份 manifest；reports 不納入自身 hash。

獨立產物為 `.build/validation/BackgroundCancellationReleasePackageV1/Filicon.app`。

## 邊界

本批確認並修正上述清理交接競態，不宣稱上一批單次未定位的 workflow
等待逾時必然由此造成；該次紀錄仍保存於頁外歷史導覽驗收。只處理綁定
workflow／routine 的直接執行入口，不宣稱所有群組、外部入口、跨 process
或跨 store 交易均已統一。schema、配額協定、檔案保護與七語 catalog 未改。
真人 UI／VoiceOver、最低 macOS 14 runtime、外部帳號與公證等仍待。只用
隔離 fixtures，未 launch／終止／重啟使用者 App 或 Xcode、改真實帳號或
聊天、push 或發版；整體 partial／48 分類不變。
