# 人工輸入晚期保存錯誤驗收（2026-10-17）

接續 `59f1133`。該批確認未提交的初始輸入會回復，也以 control 保留已提交
的資料；但首次聊天寫入成功、後續 quota commit 才拋錯時，原流程仍會退出，
不開始 inference。已提交的 assistant 留在 queued，原草稿又還原，使用者
再次按 Send 可能新增另一組相同輸入。本批補這條有效提交後的續接路徑。

## 修正

每次首次輸入保存有自己的 DirectInputCommitReceipt。它只在該次實際
repository commit guard 的同步 write 成功返回後，以 NSLock 記下結果。
回條不由後續 canonical 相符列或其他卡片 snapshot 推定，也不改一般
persistOrThrow 的錯誤語意。

一般人工輸入首次保存拋錯且這個回條為真時，才允許原流程重新檢查 admission
UUID、account generation、取消狀態，及本次兩個訊息 ID 仍在 UI。全部通過後，沿用原保存權完成 CAS ownership、釋放保存權，
再交給原 inference turn。原錯誤沿用 quota message 呈現；後續回合保存仍
走原 quota writer。首次 SQL 未完成時，仍回復未提交資料，不把這次錯誤
轉成已送出。

有效晚期提交不還原已送出的草稿或附件，保留原 user／assistant IDs，完成
同一個回覆。Stop、取代、帳號切換或刪除原輸入時，回條不能恢復舊工作。
刪除檢查限於晚期錯誤的恢復入口，不宣稱所有輸入編輯／刪除時序已統一。

## 重現與定向歷程

正式 red 一 method／一 case／五 issues（0.181 秒），terminal exit 1。
在 afterCommitPersist 注入錯誤，canonical 已有 user／assistant，但 provider
零次、草稿已還原、回覆空白且 queued。將既有 preservation control 擴充成
完成原回合、空草稿、唯一輸入／回覆及再按空 Send 不重送的驗證，實際失敗。
765 份來源核對，當時產品與 parent 相同。

原測試不改的 initial green 全過（0.132 秒），terminal exit 0；red／green
的 765 份來源只差 AppModel。擴充成文字／附件成功，以及保存後 Stop、
取代及 account generation 切換，共兩 methods／五 cases 全過（0.262 秒）。
該試跑保存 765 份預先來源快照；之後擴充測試前後核對其餘 764 份來源，
沒有把已改動的測試檔宣稱為最後相同來源。

另加入原生 deleteMessage 在 quota finalization 暫停時刪除原 user 的
control。在第一版回條修正下，四個撤銷 cases 只有 delete 一 case 仍進入
provider，一 issue（0.323 秒）。765 份來源核對，保留 logs／exit／結果。
晚期恢復現在還要確認原兩個 IDs 仍在 UI，原四 cases 及成功案例再驗。

縮限前定向兩 methods／六 cases 全過（0.330 秒），terminal exit 0、零 issues：

- 文字與本機附件各驗證 afterCommitPersist 故障後，provider 恰好一次，
  canonical 仍只有原一組 user／assistant，回覆 succeeded 且有原結果，
  草稿及 pending attachments 為空，再按空 Send 不產生推論。附件 bytes／
  原 owner 可讀，quota reservations 為零，projected／committed bytes 相等。
- 四個撤銷 controls 以真實 quota fault hook 暫停在 SQL 與 quota commit
  已完成、錯誤尚未回傳時；先確認原輸入 canonical 已存在且推論零次，再
  Stop、立即取代、切換 account generation 或原生刪除 user。放行後用
  原生 notice dismiss 的 durable retired 作完成觀察。舊回合均不啟動推論，
  取代只啟動新回合一次；未被使用者刪除的原 canonical IDs 保留。

首輪 focused 六 suites／35 methods 全過（27.283 秒），terminal exit 0、零
issues，包含原提交前失敗回復、排隊／取消、發布重試、圖片、問答、憑證與
群組檔案發布。最後 targeted／focused 的 765 份來源完全相同。

首輪相關回歸四 runners／411 methods／34 suites 全過，terminal exit 0、
零 issues；App 360 methods／27 suites（442.848 秒），保存 694 PNG 與
hashes。該輪 targeted／focused／related 的 765 份來源完全相同。

首輪完整試跑在 App runner 輸出長時間未更新，取樣自己的 test helper 後，
主執行緒在 run loop、worker threads 無明顯鎖死。原 log 最後只有尚未寫完
的方法名稱，不能把它當成確定停住的位置。審閱另發現共用恢復也套用到
ChannelInboundHumanTurn：既有優先人工回合協定明定保存拋錯時不得進入
人工推論或 redrive，原測試也會等待失敗退場，這個協定不應由 SQL 回條改變。

主動以 SIGINT 停止自己的 test driver，exit 130；停止前沒有 recorded issue，
765 份來源核對，保留 830 張部分 PNG、hashes 及一秒的 stack sample。
不將該試跑列為通過，也不以取樣宣稱已確定定位停滯原因。恢復入口現明確
限制 humanTurn 為 nil；優先人工輸入沿用原嚴格保存失敗／精確退休協定。
測試程序完全結束後才改產品，並加入原文未改的優先人工保存失敗 24 cases
作定向及相關回歸，再跑完整驗收。

縮限後最後定向三 methods／兩 suites 共 30 cases 全過（2.270 秒），包含
六個一般輸入 cases 與原優先人工保存失敗 24 cases。最後 focused 六 suites／
35 methods 全過（25.589 秒）。最後相關回歸四 runners／412 methods／
34 suites 全過，App 361 methods／27 suites（427.090 秒），保存 694 PNG
與 hashes。Terminal exits 均為 0、零 issues；最後 targeted／focused／
related 的 765 份來源完全相同。

最後完整串行 2440 Swift Testing methods／271 suites，另 135 XCTest，
terminal exit 0、零 issues；Swift Testing／XCTest 各 17 runners，兩個外部
live methods 未啟用。App 984 methods／108 suites（841.579 秒），保存
2361 PNG 與 hashes。原優先人工保存失敗 24 cases 在完整測試同輪通過
（2.163 秒）。最後 targeted／focused／related／full 的 765 份來源完全相同，
完整測試期間未修改產品或測試。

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

本批前綴為 `.build/validation/input-commit-`。固定 history 保存 37 files，
主 evidence 保存 50 files。十份直接 manifests 共 5807 筆 SHA-256 entries，
包含 765 份最後來源、兩輪相關回歸各 694 PNG、主動停止的部分 830 PNG、
完整 2361 PNG、三份 bundle、stack sample 與測試歷程。沒有 self hash 或
以 glob 混入其他批次。提交前逐筆核對通過，提交後再核對同一組 manifests；
verify reports 不納入自身 hash。

獨立產物為 `.build/validation/InputCommitReleasePackageV1/Filicon.app`。


## 邊界

回條只確認這次同步 storage operation 已成功返回，不是跨 process 的
交易、quota journal 修復或對後續外部副作用的保證。沒有回條或原輸入已
失效時仍 fail closed；明確 Stop／刪除後既有 queued UI 的完整退休語意、
所有 mailbox／peer projector 及其他編輯入口，不在本批宣稱完成。

前批 OCR／歷史導覽單次失敗、較早 workflow 等待逾時與多個 live store 的
repair／replica 交錯，均沒有在本批宣稱定位或修復。Schema、配額協定、
檔案保護與語系 catalog 未改。僅使用隔離 fixture，未 launch／終止／重啟
使用者 App 或 Xcode、改真實帳號或聊天、push 或發版。

真人 UI／VoiceOver、macOS 14 實機 runtime、外部帳號與公證等仍待；整體
48 項維持 42 歷史 complete、五 partial、一不適用，整體仍為 partial。
