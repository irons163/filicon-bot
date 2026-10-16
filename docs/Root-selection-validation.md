# Root 重載保留頁外選取驗收（2026-10-16）

接續 `5df648d`。上一批保留同頁訊息視窗，但目前選取的聊天若在第一頁之外，
Reload／Retry 仍會移除該 Conversation，selection／route 卻指向原 ID，畫面
因此空白。現在以原 metadata page 加上目前選取 ID 的精確 metadata 查找，
保留該聊天與既有訊息視窗，不為保留選取而另讀整段歷史；原 cursor 與下一頁
仍沿用分頁結果，重複的選取 ID 由既有分頁合併去除，再依原更新時間／ID
排序，保留現有訊息視窗。

選取在查找期間改變時重新核對目前 ID，root／account ticket 失效時不發布。
明確缺失的對象會退出選取；先保存原 composer 文字，再載入替代聊天與其
自己的草稿。導覽只移除這個已確認缺失 ID，不用第一頁的有限集合判斷其他
歷史對象失效。讀取／解碼錯誤則回報 root failure，保留舊選取、視窗與草稿，
原最後聊天替代草稿的保護仍保留。

## 重現與定向驗證

產品未改的 red：一 method／四 cases／四 issues（4.644 秒），20／240 則
原歷史各交錯 Reload／Retry，在 55 個較新聊天之後選取原聊天，重載後
selectedConversation 為 nil。765 份來源逐份核對。

第一輪產品修正驗證三 cases 通過，一 case 出現未定位的 eventually
CancellationError 等待逾時（6.269 秒）。日誌、exit、765 份來源保留。
測試 helper 改為回報逾時呼叫位置，保留原 400 次／5 ms 的等待、原斷言及
產品；四 cases 重跑全通過（2.601 秒），不推定第一次逾時的原因。

Focused v1 四 methods／兩 suites／12 cases 全通過（5.497 秒），terminal
exit 0，765 份來源相符：

- 四 cases 保留頁外選取、原 20／100 則視窗與未送出 composer，更新新的
  canonical 標題；一般情況第一頁 50 加選取一筆為 51，下一頁去重後為原
  56 筆，cursor 正常結束。240 則情況可載入到 200 則，原生改名後全部
  240 則 canonical 歷史、短位址保留紀錄與 55 個 peers 完整，零 reservations。
- Reload／Retry 各一 case 在原選取被刪除後切到有效聊天，保存舊 composer
  文字並恢復新聊天自己的草稿，Back 不再回到缺失 ID；沒有重建已刪除 row，
  55 個 peers 完整。
- Reload／Retry 各一 case 注入損壞 metadata，root 回報失敗而不清空目前
  56 筆 UI／100 則視窗／草稿；還原原 metadata 內容後 Retry 恢復，SQL 歷史與
  55 個 peers 完整。
- 四 cases 驗證精確 metadata API：目標／其他聊天的訊息 JSON 損壞，或
  其他聊天 metadata 損壞，均不阻止健康目標的 metadata 查找；目標 metadata
  損壞回傳原 PersistenceError，缺失 ID 明確回 nil。相同 fixtures 的完整
  conversation read 仍拋出精確錯誤，原損壞 bytes 保留，沒有假裝修復。

## 相關與完整驗收

相關回歸沿用上一批 24 suites 的完整範圍與四個 channel priority methods，
包括 root／quota／刪除、分頁／引用導覽、routine／背景工作、圖庫及核准。
Related v1 的 318 methods／24 suites、四 runners 全通過，terminal exit 0；
App 267 methods／17 suites（273.546 秒），保存 638 PNG 與 hashes，765 份
來源核對。

追加與 repository 原始 metadata query 的排序比對，完整歷史 case 亦涵蓋
相同 updatedAt 的 peers。產品仍為 related v1 時，四 cases／四 issues
重現選取對象被插在後續頁面的較新對象之前（3.440 秒）。合併現在使用相同
updatedAt／ID 降冪順序，不替換已載入視窗，不改原 cursor；排序斷言及其他
歷史／草稿比對均保留。最後 focused v2 四 methods／兩 suites／12 cases
全通過（5.541 秒），terminal exit 0。最後 related v2 的 318 methods／24
suites、四 runners 全通過，terminal exit 0；App 267 methods／17 suites
（264.939 秒），保存 638 PNG 與 hashes。Focused v2／related v2 的 765 份
來源完全相同。

最後完整串行 2417 Swift Testing methods／271 suites，另 135 XCTest，terminal
exit 0、零 issues；Swift Testing 與 XCTest 各 17 runners，兩個外部 live
methods 未啟用。App 961 methods／108 suites（837.704 秒），保存 2361 PNG
與 hashes。Focused v2／related v2／full 的 765 份來源完全相同。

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
Debug／Release／獨立 package 的 warning lines 分別為 2／14／6，包含
AppIntents metadata extraction、Keychain deprecated constant 與 String?→Any
coercion；建置無 errors，完整訊息保存於 result／build logs。

本批證據前綴為 `.build/validation/root-selection-`。固定 manifest 保存
定向歷程 25 files、最後完整驗收 6 files、related v1 的 6 files，以及主
evidence 的 34 files；沒有 self hash 或以 glob 混入其他批次。11 份直接
manifests 共 4849 筆 SHA-256 entries 逐筆核對，涵蓋最後來源、兩輪 related
各 638 PNG、full 的 2361 PNG、三份 bundle 與固定歷程證據。提交前核對
完成，提交後再核對同一份 manifest；reports 不納入自身 hash。

獨立產物為 `.build/validation/RootSelectionReleasePackageV1/Filicon.app`。

## 邊界

新 API 在已開啟並完成匯入的 repository 上只讀精確 metadata；不解碼訊息
或重新產生 transcript。原首次開啟／遷移、metadata page 的 transcript
reconcile、其他完整 history API 未改，不宣稱整個 root 流程已沒有歷史掃描。
一般重載保留目前耐久選取，不代表任意頁外歷史導覽、所有未保存草稿、nested
bootstrap、metadata／message window 全 snapshot 或跨 store／process 交易
隔離已完成。schema 19、配額協定、檔案保護與七語 catalog 未改；真人 UI／
VoiceOver、最低 macOS 14 runtime、外部帳號、公證等仍待。只使用隔離 fixtures，
未 launch／終止／重啟使用者 App 或 Xcode、改真實帳號或聊天、push 或發版；
整體 partial／48 分類不變。
