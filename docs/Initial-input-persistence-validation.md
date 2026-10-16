# 人工輸入首次保存回復驗收（2026-10-17）

接續 `da9b6cc`，檢查其他訊息加入 UI 後的保存邊界。一般人工 send 首次保存
失敗時，原程式只還原草稿及移除 running，已加入的 user／queued assistant
仍留在 UI。之後另一張原生卡片保存整份聊天，會將這兩筆未提交輸入一起
寫入 canonical；推論並未開始，畫面卻留下可被後續保存的暫存訊息。

## 修正

首次人工輸入在舊取消清理與完整訊息載入後，先取得同聊天的保存權，再加入
user／assistant、退休 opted-in question，及保存／建立 CAS reachability。
首次保存或 CAS 回復沿用同一 UUID；釋放後才啟動 inference，避免新的回合與
原生卡片等待自己的保存權。既有優先人工回合的精確退休保存也沿用該 UUID。

若首次保存拋錯，且尚未回報 durable，會讀取 canonical，只有兩個新訊息 ID
均確認不存在時，才移除本次 UI／loaded IDs；原來的其他訊息保留。自動標題
只在仍等於本次指定值時還原。已提交或 store 不可讀時不能推定未提交，
因此保留原資料，不用 quota error 直接刪除 durable 輸入。

等待保存新增非同步邊界，因此每次人工輸入另有自己的 admission UUID、
帳號 generation 與取消狀態。等待前、取得保存權後及交給 inference 前重驗。
Stop 同步關閉尚未交接的輸入；舊等待者只清除自己的狀態，不得清掉後來重新
送出的 running／草稿。輸入交給正常 turn 前移除 pending admission，保留
既有 turn 的取消語意。草稿、附件與 reply 只由仍擁有原輸入的回復路徑還原。

## 重現與定向歷程

正式 red 一 method／兩 cases／四 issues（0.182 秒），terminal exit 1。
在 temporary write／reservation persist 兩種提交前故障後，原草稿已回復、
provider 尚未進入，但 UI 仍有兩個新 IDs。透過原生 notice dismiss 後，
canonical 也出現這兩筆。765 份來源逐份核對，當時產品與 parent 相同。

原測試不改的 initial green 全過（0.163 秒），terminal exit 0；765 份來源
核對，red／green 只差 AppModel。這輪有 unused binding 編譯 warning，後續
重整失敗回復的 index lookup 時移除，未保留多餘 binding。

後續補 waiting admission／取消保護與擴充測試。第一次因巢狀同步 admission
check 未明確標 MainActor 而編譯失敗；加註 actor 隔離後重跑。這份編譯
log／exit／來源保留，沒有算成產品 red。

Targeted v1 三 methods／一 suite 跑完，只有 queued cancel 在 running 已
清除、輸入 Task 尚未回復草稿時讀到空字串，一 issue（0.794 秒）。改成在
原十秒期限內同時等草稿回復及卡片 durable retired，原取消、訊息、推論、
附件與重送斷言不變，產品未再改。保留這份 log／exit／來源／結果。

擴充後三 methods／九 cases 全過（0.859 秒），terminal exit 0、零 issues：

- 四 cases 驗證兩種提交前故障 × 文字／本機附件。失敗後 UI 與後續卡片
  保存都只含原訊息，草稿、附件、reply 與原標題還原。使用原草稿再次送出，
  推論恰好一次，canonical 只有一組新輸入／回覆，附件 bytes／owner 可讀，
  配額 reservations 為零。
- 四 cases 以真實 SQLite writer lock 暫停第一張卡片，第二張卡片已排隊，
  再送出人工輸入。等待期間無新 UI 訊息或推論；放行後分別驗證首次保存
  故障、Stop、取消後立即替換輸入，以及正常成功。舊等待者不能保存輸入或
  清掉新工作的狀態，兩張卡片最終均 durable retired。
- 一 case 在首次保存的 afterCommitPersist 拋錯，確認已提交的兩個 IDs
  不被未提交回復刪除；沒有因此重跑 inference。這是 durable preservation
  control，不宣稱晚期錯誤的 queued UI／再次送出語意已完整改造。

首輪 focused 為六 suites／34 methods，全過（26.520 秒），terminal exit 0、
零 issues。包含原發布失敗／重試、圖片、問答、憑證及群組檔案發布測試；
最後 targeted 與 focused 的 765 份來源完全相同。

首輪相關回歸四 runners／410 methods／34 suites 全過，terminal exit 0、
零 issues。App 為 359 methods／27 suites（529.133 秒），保存 694 PNG 與
hashes。涵蓋優先人工回合、原生核准、背景 direct、routine／workflow、
聊天分頁／刪除／配額及歷史導覽。該輪 targeted／focused／related 的 765 份
來源完全相同。

首輪完整試跑尚未結束時，審閱發現 Stop 已釋放初始輸入的 running，原等待者
退場不應再次移除，以免清掉後來非初始輸入入口啟動的工作。主動以 SIGINT
停止自己的 test driver，terminal exit 130，停止前零 issues、765 份來源
核對，保留 758 張部分 PNG 與 hashes，不列為產品 red。未修改來源直到測試
程序全部結束。

後續編譯亦曾主動停止（exit 130），將同一條件完整套用到優先人工輸入。
最後 cleanup 只有仍擁有 admission、且未被取消的輸入能移除 running。
兩次主動停止均保存 logs／exit／source／結果；產品條件不是以測試失敗
反推，記為審閱補強。完成後重新執行定向、focused、相關及完整驗收。

補強後最後 targeted 三 methods／九 cases 全過（0.650 秒），focused 六
suites／34 methods 全過（28.845 秒），terminal exits 0、零 issues。
最後相關回歸為四 runners／410 methods／34 suites，terminal exit 0、零
issues；App 359 methods／27 suites（431.836 秒），保存 694 PNG 與 hashes。
最後 targeted／focused／related 的 765 份來源完全相同。

補強後第一份完整完成的試跑，terminal exit 1，App 983 methods／108 suites
（890.947 秒），共有兩 issues：既有入站圖片核准卡片在 zh-Hans／dark／320
一 case 的 Vision OCR 將 EXACT 辨識成 EXAT；另既有歷史導覽的 240 rows／
forward 一 case 在等待 canonical 改名、quota generation 2 與零 reservations
時逾時。兩個測試方法及其 OCR／導覽實作均未改。完整 logs／exit／765 份來源／
2361 PNG／hashes 保留，不將這輪列為通過。

已檢視失敗的圖片 PNG，完整 EXACT_CURRENT_IMAGE_PEER_TASK 字串可見，
沒有裁切；但沒有將視覺檢視當成 OCR assertion 通過，也未放寬文字斷言或
原等待期限。其餘回歸包含新增九 cases 在該完整試跑皆通過；135 XCTest
零失敗，Swift Testing 與 XCTest 各 17 runners 均跑完。

原兩個方法未改的定向重跑（28 OCR cases＋四歷史導覽 cases）全過：兩
methods／兩 suites，16.415 秒，terminal exit 0、零 issues，保存 28 PNG
與 hashes，逐份核對同一組 765 份來源。沒有將重跑通過視為這兩個單次失敗
的確切原因已定位或修復。之後以同來源重新執行完整驗收。

最後完整串行 2439 Swift Testing methods／271 suites，另 135 XCTest，
terminal exit 0、零 issues；Swift Testing 與 XCTest 各 17 runners，兩個
外部 live methods 未啟用。App 983 methods／108 suites（839.318 秒），
保存 2361 PNG 與 hashes。原 OCR 28 cases（13.307 秒）與歷史導覽四 cases
（3.067 秒）同輪亦通過。最後 targeted／focused／related／原方法重驗／
兩份完成的 full 均使用同一組 765 份來源，最後完整重跑未修改產品或測試。
前述兩個單次失敗仍保留紀錄，不宣稱根因已定位。

## 原生建置、語系與固定證據

macOS 26.7／25G229、Xcode 27.0／27A266a、Swift 6.4。原生 Debug、雙架構
Release build／verify 與全新獨立 ad-hoc Release package 全部 terminal
exit 0；各建置前後的 765 份來源均核對相同。四個執行檔為 App、local
tool helper、update helper 與 local tool XPC service。

| Bundle | 架構 | 執行檔 slices | hardened runtime slices | regular files |
| --- | --- | ---: | ---: | ---: |
| 原生 Debug | arm64 | 4 | 0 | 126 |
| 原生 Release | arm64、x86_64 | 8 | 8 | 126 |
| 獨立 Release | arm64 | 4 | 4 | 124 |

全部 slices 的 minos 為 14.0，ad-hoc flags 與 deep／strict codesign 檢查
通過。這是 metadata 與簽章驗證，不代表已在 macOS 14 實機執行。三份 bundle
各七語／1822 keys、零缺漏，21 組 decoded keys／values 完全對應來源。
Debug／Release／獨立 package 的 warning lines 分別為 1／13／6，建置無
errors，完整訊息保留於各 build／result logs。

本批前綴為 `.build/validation/initial-input-`。固定 history 保存 45 files，
主 evidence 保存 55 files。十二份直接 manifests 共 8137 筆 SHA-256
entries，包含 765 份最後來源、兩輪相關回歸各 694 PNG、主動停止的部分
758 PNG、兩份完整試跑各 2361 PNG、原方法重驗 28 PNG、三份 bundle 與
完整測試歷程。沒有 self hash 或以 glob 混入其他批次。提交前逐筆核對
通過，提交後再核對同一組 manifests；verify reports 不納入自身 hash。

獨立產物為 `.build/validation/InitialInputReleasePackageV1/Filicon.app`。


## 邊界

本批修正一般人工輸入的首次保存與程序內等待生命週期，不宣稱所有 mailbox／
peer projector、其他卡片回答入口或跨 process／repository 交易已統一。
不可讀 store 仍保守保留，晚期保存錯誤沿用原流程；不是將所有初始發送錯誤
都視為未提交。既有單次 workflow 等待逾時與多個 live store 的 repair／
replica 交錯，均未在本批宣稱定位或修復。

schema、配額協定、檔案保護及語系 catalog 未改。僅使用隔離 fixture，未
launch／終止／重啟使用者 App 或 Xcode、改真實帳號或聊天、push 或發版。
真人 UI／VoiceOver、macOS 14 實機 runtime、外部帳號與公證等仍待；整體
48 項維持 42 歷史 complete、五 partial、一不適用，整體仍為 partial。
