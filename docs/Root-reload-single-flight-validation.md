# 工作區 Reload／Retry 共用執行流程驗收（2026-10-15）

接續 `5b2fdfa`。已連線時的 Reload 原本直接 begin／perform，未持有 coordinator
的 retry task。它等待配額恢復時，再按 Reload 或 Retry 會啟動另一個 root read，
把原本 reconnecting 的狀態改為 loading。上一批的舊工作 UUID 防護仍有效，但
不能涵蓋這條繞過 coordinator 的路徑。

現在兩個入口共用同一個 owned task。閒置且已連線的 Reload 會等待完成；
載入中或重試中的 Reload 保留原本立即返回的行為，並合併待重載請求。
後續讀取由同一個 task 依序 drain，保留 UUID／root generation／account
fences；失敗停止本輪，queued reload 留待下一次成功。bootstrap 由刪除日誌
修復流程重新進入時，將待重載交還 owner，避免等待自己。

## 重現與定向驗證

產品未改的 red：一個 method／四 cases／四 issues（0.648 秒）。以真正
AppModel／SQLite／ledger，暫停恢復後交錯 Reload／Retry；由 Reload 開始的
兩 cases 重現 loading 插入與另一個 root read。以 Retry 開始的兩 cases 是
正常對照，完整 canonical target／peer、charge 與零 reservations 核對。
765 份來源逐份相符。

修改產品後，同份原測試不變的 initial green：一個 method／一個 suite／
四 cases 通過（0.537 秒），765 份來源逐份相符。

擴充後的 focused v1 兩 methods／一個 suite／14 cases 通過（1.616 秒）：

- 12 cases 交錯兩個入口、取消等待 Reload 的呼叫端、重複三次 Reload／Retry、
  成功／落盤後失敗；核對狀態序列、單一恢復盤點、成功時僅一次合併重載、
  失敗時不自行續跑，以及手動重試後仍處理原 queued reload。
- bound／unbound 兩 cases 先讓持久刪除日誌不可信，確認 bootstrap 停止；
  恢復原 intent 後在 bootstrap 盤點時排入 Reload，確認不等待自己、原 target
  仍排除、完整 peer／intent／charge 保留，之後原刪除 Retry 可正常完成。

原 target／peer 完整 history、實際 ledger records 與零 reservations 核對。
產品與測試固定為同一份 765 paths。

## 相關與完整驗收

相關 v1 將 21 個 suites 的全部 methods 納入回歸，267 methods 全通過，terminal
exit 0；四 runners，App 216 methods／14 suites（198.529 秒）。涵蓋 root
recovery、quota writer sequencing、canonical identity／刪除、原生管理、圖庫、
binding、paging／search、navigation、avatar 與 attachment lifecycle 等。
保存 638 PNG 與 hashes，765 份來源逐份相符，不當作完整人工 UI 驗收。

完整 v1 跑完 2410 methods／271 suites，另 135 XCTest 通過；terminal exit 1，
兩個外部 live methods 未啟用。App 954 methods／108 suites（804.886 秒），
唯一 issue 為既有 routineNotificationSettingsRespectTaskLifetime 的
manual=false／stop／approval／enabled=false case：未找到預期 durable card。
本批新增 14 cases 皆通過；保留這輪 765 份來源、2361 PNG、hashes 與失敗日誌，
沒有當作成功完整驗收。

未改產品或 fixture 的原 44 cases 定向重跑通過（4.599 秒）。程式的 pending
清單先發布，native card 才非同步入庫；fixture 的 approval 階段原本只等清單，
可能在卡片入庫前就 stop。現在該階段先等同一 review ID 的 waiting card 真正
入庫，再變更生命週期。原 durable cancelled／approved、完整 history、profile
及未入庫 card-save 階段的比對均未放寬，產品未改。

Focused v2 將四個使用該 helper 的既有 methods 一併納入，加上本批兩個
methods，合計六 methods／兩 suites／154 cases 通過（44.963 秒）。相關
v2 擴及整個 RoutineDirectSessionTests，305 methods／22 suites 全通過；
四 runners，App 254 methods／15 suites（207.172 秒），保存 638 PNG 與
hashes，765 份來源逐份相符。完成時工具 session 已失效，terminal exit 未直接
取得；四份成功摘要與零 issues 保存於日誌。

完整 v2 跑完 2410 methods／271 suites、另 135 XCTest 通過，terminal exit 1；
App 954 methods／108 suites（1088.717 秒），兩個外部 live methods 未啟用，
保存 2361 PNG 與 hashes。原 routine issue 未重現，新增 14 cases 通過；
僅既有配額刪除兩 methods 各一 issue：重試尚未發布完成就比對 quotaUsage，
以及 ledger 快照含尚未清空的 reservation。未改來源的原
12 cases 定向重跑通過（0.833 秒），765 份來源相符。

刪除 retry 會在開始時清掉 errorMessage，原 fixture 以此當完成條件；現在先等
conversationDeletionFailures 清空，再保留原錯誤、完整用量與 peer 比對。
另一 fixture 原本只等 root phase 不為 loading，會接受 reconnecting；現在
等 connected 才開始刪除重試。原 charge、peer 完整 history、附件 bytes、
持久 intent 與零 reservations 斷言均保留，產品未再修改。最後 focused v3
八 methods／三 suites／166 cases 全通過（45.602 秒），terminal exit 0，
765 份來源相符。最後相關 v3 的 305 methods／22 suites 全通過，terminal
exit 0；四 runners，App 254 methods／15 suites（219.239 秒），保存 638 PNG
與 hashes，765 份來源相符。

最後完整 v3 串行 2410 Swift Testing methods／271 suites，另 135 XCTest，
terminal exit 0、零 issues；Swift Testing 與 XCTest 各 17 runners，兩個外部
live methods 未啟用。App 954 methods／108 suites（720.461 秒），保存
2361 PNG 與 hashes；定向、相關與完整回歸的 765 份來源完全相同。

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
coercion；建置無 errors，原始訊息保存於對應 result／build logs。

本批證據前綴為 `.build/validation/root-reload-flight-`。固定 manifest 保存
定向歷程 24 files、最後完整驗收 6 files、失敗 full v1／v2 各 5／6 files、
related v1／v2 各 5 files，以及主 evidence 的 38 files；沒有 self hash 或
以 glob 擷取其他批次的證據。17 份直接 manifests 共 10227 筆 SHA-256 entries
逐筆核對，涵蓋最後來源、三輪 related 各 638 PNG、三輪 full 各 2361 PNG、
三份 bundle 與固定歷程證據；其中前兩輪 full 保留失敗結果。提交前核對完成，
提交後再核對同一份 manifest；reports 不納入自身 hash。

獨立產物為 `.build/validation/RootReloadFlightReleasePackageV1/Filicon.app`。

## 邊界

本批統一上述 UI 入口與其排隊重載，不宣稱整個初始 bootstrap、所有 workspace
metadata／message window 都已有完整交易或 snapshot 隔離。跨 store／repository／
程序原子性、nested operations、未保存替代草稿跨重啟、最低 macOS 14 runtime、
外部帳號、公證及完整真人 UI／VoiceOver 等仍待。quota schema、SQLite schema
19、file protection 與七語 catalog 未改；整體 partial／48 分類不變。只使用
隔離 fixtures，沒有 launch／終止／重啟實際 App 或 Xcode，也未改真實資料。
只做本機 commit，未 push。
