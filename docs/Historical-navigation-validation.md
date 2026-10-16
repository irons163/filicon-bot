# 頁外歷史導覽驗收（2026-10-16）

接續 `2de748b`。原 Back／Forward 會先改歷史 index、route 與 selection，再
讀取訊息；聊天若已被 root 分頁移出 UI，就沒有可接收訊息的 Conversation，
導致空白對話。現在缺少 UI metadata 的歷史目的地先做精確 metadata 查找，
成功後才提交歷史位置並載入正常訊息視窗。已載入的視窗仍重用，保留未保存
文字與原 composer；補入資料依原 metadata 順序合併，不製造重複列。

Pending history 不落盤，但提供快速連按 Back／Forward 的下一個位置；一般
路由操作、選取／歷史變更與帳號切換會使舊請求失效。metadata、訊息視窗與
composer callbacks 都核對原導覽 generation／帳號。明確缺失只移除該歷史
目的地並回到 Search；metadata 讀取錯誤保留已提交畫面、歷史與草稿，可修復
後再試，不將錯誤當作缺失。

## 重現與定向驗證

產品未改的 red：一 method／四 cases／四 issues（22.538 秒）。兩個較舊
聊天在 55 個較新聊天之後，先實際載入 20／240 則歷史與各自 composer，
再讓 root 分頁移出目的地；Back／Forward 均無法恢復該視窗。765 份來源
逐份核對。原測試不變的 initial green 全通過（3.307 秒），source hashes
核對；未調整原 800 次／5 ms 等待或任何歷史／草稿比對。

Focused v1 整個 WorkspaceNavigationBridgeTests 的八 methods 全通過
（14.355 秒），terminal exit 0；新增五 methods／16 參數 cases，加上原三個
methods，765 份來源核對：

- 四 cases 經 Back／Forward 補入頁外 metadata，保留原 history entries、精確
  index、100 則 bounded window／older cursor 與各自 composer。下一頁仍為
  原 57 筆且不重複，240 則可載入到 200 則；原生改名後完整 SQL 歷史、短
  位址保留紀錄、另一聊天及 55 個 peers 完整，零 reservations。
- 缺失目的地兩 cases 保留來源視窗／composer，歷史只移除缺失 ID，目標
  的舊草稿文字仍保存；不重建已刪除 SQL row，其他歷史目的地與 peers 不變。
- 損壞 metadata 兩 cases 不提交歷史或切換畫面，保留來源視窗／composer／
  箭頭狀態；還原原 metadata 內容後可用相同方向成功再試，SQL 歷史完整。
- 六 cases 在不讓舊請求先開始的受控 burst 中，交錯 Back／Back、Back／Forward、
  切 Plugins、隔離帳號失效及刪除另一／原目的地。最後請求生效，舊目的地
  不被補回；刪除與歷史修改亦撤銷 pending snapshot，未刪除聊天及 peers 完整。
- 兩 cases 經 Forward／Back 重用已載入視窗，未保存文字修改與目前 composer
  不被磁碟舊值覆蓋；loadAllMessages 保留未載入歷史，SQL 在明確保存前不變。

## 相關與完整驗收

沿用上一批 root／分頁／引用導覽、quota／刪除、routine／背景工作、圖庫與
核准的 24 suites 範圍及四個 channel priority methods。Related v1 的 323
methods／24 suites、四 runners 全通過，terminal exit 0、零 issues；App
272 methods／17 suites（275.566 秒），保存 638 PNG 與 hashes。Focused／
related v1 的 765 份來源完全相同。

完整 v1 跑完全部 runners，terminal exit 1；只有原有 workflow 的
laterWorkflowSettingsPreserveCompletedStep 中 manual／self／stop／approval／
false 一 case 等待預期邊界逾時，記錄兩 issues（App 966 methods／108 suites，
851.468 秒），保存 2361 PNG 與 hashes。原 helper 只回報共用等待函式，
無法定位實際呼叫點；不宣稱已找出原因或修復此逾時。未改來源的原 72 cases
定向重跑全過（19.253 秒）。helper 僅補 SourceLocation，800 次／5 ms 期限、
測試本文及所有核准／已完成 step／完整 SQL 歷史比對不變；三次定向 72 cases
全過（20.646／23.655／26.010 秒）。

最後 focused v2 九 methods／兩 suites 全通過（39.501 秒），terminal exit 0，
納入原 workflow 72 cases；歷史導覽五個新增 methods／16 參數 cases 保留。
相較 v1 的 765 份來源僅 workflow helper 呼叫位置資訊改變，產品與導覽測試
不變。最後 related v2 納入整個 WorkflowDirectSessionTests，338 methods／
25 suites、四 runners 全通過，terminal exit 0、零 issues；App 287 methods／
18 suites（318.790 秒），保存 638 PNG 與 hashes。Focused v2／related v2 的
765 份來源完全相同。

最後完整 v2 串行 2422 Swift Testing methods／271 suites，另 135 XCTest，
terminal exit 0、零 issues；Swift Testing 與 XCTest 各 17 runners，兩個
外部 live methods 未啟用。App 966 methods／108 suites（852.523 秒），保存
2361 PNG 與 hashes。Focused v2／related v2／full v2 的 765 份來源完全相同。
這輪原 workflow 72 cases 亦通過；首次逾時仍保留為未定位紀錄。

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
Debug／Release／獨立 package 的 warning lines 分別為 1／13／6，包含
AppIntents metadata extraction、Keychain deprecated constant 與 String?→Any
coercion；建置無 errors，完整訊息保存於 result／build logs。

本批證據前綴為 `.build/validation/history-navigation-`。固定 manifest 保存
定向歷程 34 files、兩輪完整驗收 12 files、related v1 的 6 files，以及主
evidence 的 34 files；沒有 self hash 或以 glob 混入其他批次。12 份直接
manifests 共 7225 筆 SHA-256 entries 逐筆核對，涵蓋最後來源、兩輪 related
各 638 PNG、兩輪 full 各 2361 PNG、三份 bundle 與固定歷程證據。提交前
核對完成，提交後再核對同一份 manifest；reports 不納入自身 hash。

獨立產物為 `.build/validation/HistoryNavigationReleasePackageV1/Filicon.app`。

## 邊界

本批補 Back／Forward 的歷史 metadata 水合與相應視窗／composer callbacks，
未統一所有 public selectRoute、deep link 或任意背景入口。沿用既有精確
metadata API 及正常 history loader，不宣稱初始匯入、transcript reconcile、
bootstrap 已沒有完整歷史掃描，亦不宣稱全部 metadata／message window
snapshot 或跨 store／process 原子性。schema、配額協定、檔案保護及七語
catalog 未改；真人 UI／VoiceOver、最低 macOS 14 runtime、外部帳號與公證
等仍待。只用隔離 fixtures，未 launch／終止／重啟使用者 App 或 Xcode、
改真實帳號或聊天、push 或發版；整體 partial／48 分類不變。
