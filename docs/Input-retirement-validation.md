# 初始人工回合取消退休驗收（2026-10-17）

接續 `2ed6a4b`。一般人工輸入已提交、inference 尚未開始時，Stop 或取代
雖能阻止推論，卻可能留下永久 queued 的 assistant，並將已提交輸入還原
到草稿。原 user 被刪除後也可能留下同一個 queued placeholder。本批收斂
這些尚未啟動的回合，保留已提交輸入與原檔案 reachability。

## 修正

ConversationRepository 新增精確的 cancelUnstartedInput：在同一 SQL
transaction 內確認原 conversation ID、binding（包括明確 nil）、assistant
ID／role 與 queued 狀態，再只更新 delivery_status 與清除 delivery_error。
不寫入 UI snapshot、不新增訊息、不改內容／時間／卡片／unread，streaming
或 terminal 狀態不處理。刪除、換 owner、缺列與重複退休均不建立替代資料。
主機提供原 account lease 的同步 commit guard，保護真正的 SQL write。

一般初始輸入的退場持有原聊天保存權，以 canonical 確認本次兩個 IDs 是否
存在；確認完全未提交時沿用原回復。存在任何已提交列或 store 不可讀時，
不將原輸入放回草稿／附件，也不將已退休的舊 question 卡片回復。原 queued
assistant 透過精確 API 退休，UI 只更新同 ID 的 queued 狀態；不以舊 snapshot
覆蓋後來訊息。保存權結束後，後續卡片或新輸入擷取新的 snapshot。

晚期保存錯誤後的已提交輸入，即使 Stop，仍會完成原 user 的本機附件
reachability，最後的 admission 檢查則阻止 inference；account generation
或 owner 改變不能藉此續接。一般成功保存也在啟動 inference 前重驗原 user／
assistant IDs，避免保存期間原生刪除輸入後仍開始推論。優先入站人工回合
保留既有嚴格失敗／精確退休協定。

## 重現與定向歷程

正式 red 一 method／四 cases／四 issues（0.250 秒），terminal exit 1。
原 afterCommitPersist barrier 暫停實際初始輸入保存，再用原生 Stop、立即
取代或 deleteMessage。三個案例的原 assistant 仍 queued，Stop 另還原
已提交草稿；account control 沒有新增狀態斷言。765 份來源逐份核對，當時
產品與 parent 相同。

原四 cases 不改的 initial green 全過（0.235 秒），terminal exit 0。
red／green 的 765 份來源只差 AppModel、ConversationStore、ConversationRepository。
第一版編譯有不再使用的 inputIsDurable binding warning，後續移除該局部值，
原 channel human-turn 的 durable 欄位保留。另補 canonical await 後的 account
檢查與 terminal write 失敗呈現，不將未知儲存結果當成未提交。

擴充 fixture 首次因 Swift Testing 不支援四組獨立 argument collections
而編譯失敗；改用兩組 collections、內含三個 Bool 的組合，保留全部 32
cases。Compile log／exit／來源／結果保存，沒有列為產品 red。

Targeted v1 的底層 18 cases 全過（0.172 秒），App 32 cases 出現四個
一般成功保存＋delete 組合／八 issues（1.935 秒）：原 user 已刪除，卻仍
啟動 provider，placeholder 也未 cancelled。晚期錯誤路徑已有 ID 檢查，
現在正常啟動 inference 前同樣檢查本次兩個 IDs，原期限與斷言未放寬。
保留該輪 logs／exit／765 份來源／結果。

Targeted v2 兩 methods／兩 suites 共 50 cases 全過，terminal exit 0、
零 issues；底層 18 cases（0.166 秒），App 32 cases（1.733 秒）。

- App 以同一實際保存 checkpoint，驗證 Stop、立即取代、account generation
  切換與原生 delete，各乘綁定／未綁定、文字／本機附件、正常保存／晚期
  配額錯誤。原回合不開始推論，取代只啟動新回合；同帳號原 placeholder
  durable cancelled，已提交 Stop 草稿保持空白。未被使用者刪除的原 IDs
  保留，附件仍由原 user owner 讀得原 bytes，配額 reservations 為零。
  Account control 保持不跨 generation 執行本批清理，不宣稱其 queued 退休。
- 底層綁定／未綁定各驗 queued、streaming、completed、human role、缺 ID、
  刪除、換 owner、commit guard 拒絕及真實 SQLite trigger 失敗。只有原
  queued assistant 可退休，重複呼叫無效果；完整 canonical 比對只改兩個
  狀態欄位，title／body／卡片／peers／unread 等保留，SQL 失敗原資料不變。

首輪 focused 43 methods／七 suites 全過；底層八 methods（0.562 秒）、App
35 methods／六 suites（29.968 秒）。Related v1 四 runners／420 methods／
35 suites 跑完，terminal exit 1，只有新增 bound／文字／正常保存＋delete
一 case 在原生卡片與 cancelled 都已 canonical 後，看見 reservationCount 1，
一 issue。App 361 methods／27 suites（447.375 秒），保存 694 PNG 與 hashes；
其他 runners 通過，完整 logs／exit／765 份來源與結果保留。

卡片保存與 deleteMessage 的獨立 Task 不共享同一完成訊號，canonical
可先更新、配額結算稍後才結束。Fixture 現於原十秒期限內每次重新讀取唯讀
ledger，等待 reservations 為零，再保留原零 reservations 與 bytes 相等
斷言。沒有放寬期限或資料斷言，產品自 targeted v2 後未再改。另補八個
Stop 組合在 cancelled 後以原生 resend 重試：provider 恰好一次、沿用原
訊息 IDs、原 assistant succeeded，不新增第二份輸入。

最後 targeted 兩 methods／兩 suites 共 50 cases 全過；底層 18 cases
（0.148 秒）、App 32 cases（1.723 秒）。最後 focused 43 methods／七 suites
全過，底層八 methods（0.522 秒）、App 35 methods／六 suites（24.758 秒）。
最後 related 四 runners／420 methods／35 suites 全過，App 361 methods／
27 suites（387.171 秒），保存 694 PNG 與 hashes。以上 terminal exits
均為 0、零 issues，逐份核對相同 765 份來源。

最後完整串行 2441 Swift Testing methods／271 suites，另 135 XCTest，
terminal exit 0、零 issues；Swift Testing／XCTest 各 17 runners，兩個外部
live methods 未啟用。App 984 methods／108 suites（762.932 秒），保存
2361 PNG 與 hashes。原 32 App cases 與底層 18 cases 在同輪亦通過。
最後 targeted／focused／related／full 的 765 份來源完全相同，完整測試
期間未修改產品或測試。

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
Debug／Release／獨立 package 的 warning lines 分別為 2／14／6，建置無
errors，完整訊息保留於各 build／result logs。

本批前綴為 `.build/validation/input-retirement-`。固定 history 保存 33 files，
主 evidence 保存 47 files。九份直接 manifests 共 4970 筆 SHA-256 entries，
包含 765 份最後來源、兩輪相關回歸各 694 PNG、完整 2361 PNG、三份 bundle
與測試歷程。沒有 self hash 或以 glob 混入其他批次。提交前逐筆核對通過，
提交後再核對同一組 manifests；verify reports 不納入自身 hash。

獨立產物為 `.build/validation/InputRetirementReleasePackageV1/Filicon.app`。

## 邊界

本批是同 AppModel 的初始人工回合取消清理與精確 canonical 狀態更新，不是
跨 process 的工作認領、quota journal 修復或所有 projector 的統一交易。
Account generation 已改、binding 已換或 storage 不可讀時保守停止，不宣稱
這些狀況的 queued 退休都已完成。既有退休 API 不變；本批精確狀態清理沿用
原 native cleanup 的角色，不新增推論／外部工具授權。

前批 OCR／歷史導覽單次失敗、較早 workflow 等待逾時、多個 live store 的
repair／replica 交錯及先前中止完整試跑的確切原因，均未在本批宣稱定位。
Schema、配額協定、檔案保護與語系 catalog 未改。僅使用隔離 fixture，未
launch／終止／重啟使用者 App 或 Xcode、改真實帳號或聊天、push 或發版。

真人 UI／VoiceOver、macOS 14 實機 runtime、外部帳號與公證等仍待；整體
48 項維持 42 歷史 complete、五 partial、一不適用，整體仍為 partial。
