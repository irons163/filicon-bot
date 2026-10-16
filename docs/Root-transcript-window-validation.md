# Root metadata 更新保留訊息視窗驗收（2026-10-16）

接續 `3c60547`。工作區 Reload／Retry 取得的是純 metadata 分頁，原本直接
替換 AppModel 的 Conversation，將已載入 messages 清空，卻保留 loaded IDs、
完整歷史標記與舊 cursor。再次載入會被「已載入」防護略過；接著原生改名保存，
便將空視窗誤解為已載入訊息遭刪除。實際隔離紅燈中，20 則完整歷史變成零則，
240 則分頁歷史只剩未載入的 140 則；兩個入口均重現，peer 完整歷史保留。

現在 metadata 仍更新標題等欄位，同 ID 的目前 messages 與本機短位址保留
紀錄一併保留；短位址衝突沿用已保存的 authority。移出本輪 metadata page 的
聊天則同步移除 loaded IDs、cursor、完整歷史與 loading bookkeeping，之後
經分頁回訪時重新載入。原退休 UUID 與最後聊天替代草稿的防護不變。

完整回歸另揭露舊取消清理會影響新人工工作的核准；現在同聊天的取消清理
依序完成，新人工 send 在註冊工具與核准前等待既有清理，原 60 cases 不變通過。

## 重現與定向驗證

僅新增測試、未改產品的 red v1：一個 method／四 cases／12 issues，0.640 秒；
分別核對重載後視窗、再次載入及真正原生改名後的完整 SQL history。red v2
加入頁外回訪，兩 methods／六 cases／15 issues，2.094 秒。原生 route 本身會
排入非同步 load；fixture 補等該讀取後，最後 red 為兩 methods／六 cases／
14 issues，6.560 秒。每輪的 765 份來源逐份核對，產品均未改。

初版 fixture 缺少 actor usage 的 await，編譯失敗而未執行測試，保存為
compile-v1，不當產品紅燈。產品修正後初次驗證的四個改名 cases 原測試不變
即通過；擴充分頁 fixture 有一 issue：訊息已發布，但 native loading 尚未
結束就要求 older page，實際按鈕此時仍停用。fixture 現等待畫面同一 loading
條件結束；原完整訊息、200 則 older window 與全部 peers 比對均保留。
產品未再修改，兩 methods／六 cases 全通過（1.926 秒）。

Focused v1 三 methods／一 suite／八 cases 全通過（3.018 秒），terminal
exit 0，765 份來源核對：

- 20／240 則歷史，Reload／Retry 兩個入口，保留已載入的 20／100 則視窗，
  原生改名後所有 canonical messages、地址保留紀錄與完整 peer 不變。
- 在 55 個較新聊天之後載入原聊天，再切回較新聊天並重載第一頁；回訪時
  重新讀取原視窗，240 則情況可再載入到 200 則，原聊天及 55 個 peers 完整。
- 未保存的文字修改、已移除的 loaded message、串流草稿與新短位址，在兩個
  入口後均保留，新的 canonical 標題仍更新；單純 metadata refresh 不保存
  草稿。之後 loadAllMessages 保留未載入 140 則及目前修改，真正原生改名後
  核對完整 SQL messages、退休地址不重用、peer 不變與零 reservations。

## 相關與完整驗收

相關回歸納入原 22 個 suites 的全部 methods，另加 DirectReferenceNavigationTests，
以驗證舊訊息連結與完整歷史載入。Related v1 的 310 methods／23 suites、四 runners
全通過，terminal exit 0、零 issues；App 259 methods／16 suites（290.978 秒）。
保存 638 PNG 與 hashes，765 份來源與 focused v1 完全相同。

完整 v1 在既有 secondPriorityHumanSettingsKeepFirstCompletedTurn 的
existing=false／task-cancel／approval／enabled=true case 出現兩個 issues：
前一個人工工作取消後，新人工工作已核准的設定仍未保存。已驗證的自己的
swift-test 與 test helper 以 SIGINT 中止（exit 130），保留 1381 PNG、765
份來源與中止紀錄，不當作完整通過。該輪 135 XCTest 通過；完成的 Swift
Testing runners 為 14 個、1399 methods，不將尚未完成的 App runner 補算。

未修改來源的該 method 60 cases 定向重跑也失敗，10 issues（93.167 秒）；
其中新 pending approval 可被移除。程式的舊工作取消清理是非同步、以整個
conversation 為對象，新工作可能在其完成前已啟動。現在每個 conversation
的取消清理依序銜接，UUID owner 控制 slot 清除，新的人工 send 先等待既有
清理完成再讀取歷史／註冊工具與核准；取消等待者不取消共用清理。原 60 cases
不變，全通過（17.715 秒），765 份來源相符。最後 focused v2 將四個共用該
helper 的 methods 一併納入，加上三個訊息視窗 methods，七 methods／兩
suites／136 cases 全通過（52.238 秒），terminal exit 0。最後 related v2 亦
擴及這四個 methods，314 methods／24 suites、四 runners 全通過，terminal
exit 0；App 263 methods／17 suites（300.067 秒），保存 638 PNG 與 hashes。
最後完整 v2 串行 2413 Swift Testing methods／271 suites，另 135 XCTest，
terminal exit 0、零 issues；Swift Testing 與 XCTest 各 17 runners，兩個外部
live methods 未啟用。App 957 methods／108 suites（848.057 秒），保存
2361 PNG 與 hashes；focused v2／related v2／full v2 的 765 份來源完全相同。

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

本批證據前綴為 `.build/validation/root-transcript-window-`。固定 manifest
保存定向歷程 41 files、最後完整驗收 6 files、中止 full v1 的 7 files、
related v1 的 6 files，以及主 evidence 的 35 files；沒有 self hash 或以
glob 混入其他批次。13 份直接 manifests 共 6254 筆 SHA-256 entries 逐筆
核對，涵蓋最後來源、兩輪 related 各 638 PNG、full v1 的 1381 PNG、最後
full v2 的 2361 PNG、三份 bundle 與固定歷程證據。提交前核對完成，提交後
再核對同一份 manifest；reports 不納入自身 hash。

獨立產物為 `.build/validation/RootTranscriptWindowReleasePackageV1/Filicon.app`。

## 邊界

本批不改 schema、配額協定、檔案保護或七語 catalog；只使用隔離 fixtures，
沒有啟動、終止或重啟使用者 App／Xcode、改真實帳號或聊天、push 或發版。
保留原首個 metadata page 與分頁上限，不宣稱頁外選取的完整 root 重建、
所有 metadata／message window 的 snapshot／交易隔離或外部修改後的完整
transcript 同步。跨 store／process 原子性、最低 macOS 14 runtime、外部帳號、
公證及真人 UI／VoiceOver 等仍待，整體 partial／48 分類不變。
