# 初始人工輸入帳號切換驗收（2026-10-18）

接續 `ff6b450`。同帳號的初始回合已能精確取消，但 account generation
改變後，原回復路徑直接跳過 canonical cleanup，舊 assistant 可能永久
queued。另初始普通輸入的 SQL commit 未持有原 account lease，切換帳號
時尚未開始的寫入不能只靠前後的 MainActor 檢查阻止。

## 修正

帳號切換在原 workflow scope suspend 後，同步標記尚未交給 inference 的
pendingDirectInputs 為 cancelled，並釋放它們的 running reservation。
舊等待者仍只移除自己的 admission UUID，不能清掉後來輸入的 busy 狀態。
普通初始輸入保存將原 account lease 傳入 persistOrThrow，與已有 context
lease 合併成同一組票證，再由原 SQL commit guard 一次鎖定。避免在既有
continuation 持有同一 account scope 時，巢狀 commit 重入鎖。

Account teardown 後，舊輸入只用原聊天 ID、原 binding（含 nil）、原
assistant ID 進入既有 cancelUnstartedInput 原生清理。SQL transaction
重驗 canonical owner，僅能將原 queued 狀態改為 cancelled／清除 error，
沒有新推論 lease、內容保存或 composer 回復。未提交的原 IDs 確認不在
canonical 後，只從仍符合原 binding 的 UI 移除；不重放舊草稿或改新標題。

已取消的狀態僅鏡射到仍符合原 binding、同 assistant ID 且 queued 的已載入
列，不用原整份聊天覆蓋新資料。Rebound／同 ID 重建後的不同 owner 或缺列
不退休，不復活刪除的訊息。舊帳號的 attachment staged／reconciliation
語意未擴充，本批 account controls 不宣稱已完成 CAS ownership 或回收。

## 重現與測試歷程

正式 red 原一 method／32 cases 中八個 account cases 出現八 issues
（1.609 秒），terminal exit 1。涵蓋綁定／未綁定、文字／附件、正常保存／
晚期 quota error，實際保存停在 afterCommitPersist，切換 generation 後
原 assistant 仍 queued。其他 cases 通過；765 份來源核對，當時產品與
parent 相同。

原 32 cases 不改的 initial green 全過（1.764 秒），terminal exit 0。
red／green 的 765 份來源只差 AppModel。後續將 account lease 與既有 context
lease 合併，避免對同一 scope 巢狀鎖定；同時擴充提交前與新 owner controls。

Targeted v1 兩 methods／44 cases 跑完，只有新增完整 prefix 比對的八
fixture issues（2.494 秒）：初始化的 notice 尚未分配 shortAddress，新
回合依原流程分配地址；同 ID 重建的 fixture 尚未讀回 SQLite 的 Date
精度。新／舊回合、queued／cancelled、owner、標題及訊息數斷言均未失敗。
保留該輪 logs／exit／765 份來源／結果。Fixture 現先用正式 addressing
初始化 notice／重建列，保存後讀回 canonical 作完整比對基準；不移除內容
比對，也不放寬等待期限。產品未再改。

最後 targeted 兩 methods／44 cases 全過（2.543 秒），terminal exit 0、
零 issues：

- 原 32 cases 保留 Stop／立即取代／原生刪除與八個 account cases，現在
  account cases 也核對原 assistant durable cancelled。其他回歸含原 ID
  resend、附件 bytes 與 quota completion，沒有降級原斷言。
- 新增 12 cases：綁定／未綁定 × afterReservationPersist／afterCommitPersist
  × 同 owner、canonical 換 binding 或先刪除再重建同聊天 ID。後兩者是隔離
  fixture 中的受控 canonical／UI owner replacement，沒有宣稱使用原生
  owner 編輯 UI。切換只呼叫原 account teardown／generation 入口，不連接
  外部帳號或改真實憑證。
- Teardown 返回時舊 pending running 已釋放；放行舊保存前便送出新輸入。
  原 account lease 阻止尚未開始的 SQL，確認未提交 IDs 不被新保存夾帶。
  已提交且仍屬原 owner 的原 queued 列精確 cancelled；換 binding 的原列
  保持 queued，不以舊工作修改新 owner；重建不出現原 IDs。
- 新回合 provider 恰好一次，草稿不被舊工作還原，canonical 完整 prefix
  只允許原 owner 的精確取消差異，title／binding／原內容保留，新增只有
  新輸入及其成功回覆。配額 reservations 為零。

最後 focused 兩 runners／44 methods／七 suites 全過，terminal exit 0、
零 issues。底層八 methods（0.727 秒）、App 36 methods／六 suites
（29.694 秒）；包含既有精確退休、提交前回復、queued 重試、圖片、問答、
憑證與群組檔案發布。最後 targeted／focused 的 765 份來源完全相同。

最後 related 四 runners／421 methods／35 suites 全過，terminal exit 0、
零 issues。App 362 methods／27 suites（449.296 秒），保存 694 PNG 與
hashes；涵蓋優先人工回合、quota／刪除、原生核准、背景 direct、routine／
workflow 及歷史導覽。最後 targeted／focused／related 的 765 份來源完全相同。

完整 v1 全部 runners 跑完，terminal exit 1，只有既有
pendingDeletionStaysExcludedAfterActualRootReload 的 hidden=false／retainPeer=false
一 case 出現三 issues：replacement 的 quota generation 尚未符合預期、
後續 fresh canonical title 未更新，以及 quota error。該方法與相關產品
刪除／root reload 路徑均未改。本次 App 985 methods／108 suites
（812.568 秒），保存 2361 PNG 與 hashes；其餘 runners 通過，135 XCTest
零失敗，兩個外部 live methods 未啟用，765 份來源核對。

原方法未改的四 cases 定向重跑全過（0.302 秒），terminal exit 0、零 issues，
同一組 765 份來源核對。沒有放寬等待或斷言，也不將重跑通過當成首次三
issues 的根因已定位或修復。完整 v1 log／exit／來源／結果／renders 保留；
後續以完全相同來源重新執行完整驗收。

最後完整 v2 串行 2442 Swift Testing methods／271 suites，另 135 XCTest，
terminal exit 0、零 issues；Swift Testing／XCTest 各 17 runners，兩個外部
live methods 未啟用。App 985 methods／108 suites（785.317 秒），保存
2361 PNG 與 hashes。原刪除／root reload 四 cases 在同輪亦通過（0.201 秒），
本批 44 cases 同輪通過。最後 targeted／focused／related／原方法重驗／
完整 v1／完整 v2 的 765 份來源完全相同，完整重跑未修改產品或測試。
首輪三個 issues 仍保留紀錄，不宣稱其根因已定位。

## 原生建置與證據

驗收於客戶端日期 2026-10-18（Asia/Taipei）完成，環境為 macOS 26.7
（25G229）、Xcode 27.0（27A266a）、Swift 6.4、arm64。測試秒數取自 runner
結果，不以主機牆鐘計算。全程 `FILICON_CODEX_LIVE_TEST=0`，未啟用外部 live
測試，也未執行套件輸出的 launch smoke。

| 建置 | executable slices | bundle regular files | warning lines | 結果 |
| --- | --- | --- | --- | --- |
| 原生 Debug，arm64 | 4 | 126 | 2 | build／verify／source hashes 通過 |
| 原生 Release，arm64＋x86_64 | 8 | 126 | 14 | build／verify／source hashes 通過 |
| 全新獨立 Release package，arm64 | 4 | 124 | 6 | build／verify／source hashes 通過 |

三份 bundle 各四個 executable，ad-hoc 簽章及 deep／strict 驗證通過；兩份
Release 的所有 slices 亦核對 hardened runtime。所有 slices 的 minOS metadata
為 14.0，不等於已在 macOS 14 實機執行。警告行數包含重複診斷；內容為
AppIntents metadata extraction、既有 optional String 到 Any 與 Keychain
deprecated API，相關產品檔未改，不宣稱零警告。

三份 bundle × 七語系，共 21 組，解碼後每組 1822 keys／values 完全對應來源、
零缺漏。獨立套件位於
`.build/validation/InputAccountReleasePackageV1/Filicon.app`，未 launch 或發版。

固定證據位於 `.build/validation/input-account-*`：九份 manifest 共
**6629 筆 SHA-256 entries** 全部核對。包含 765 份固定來源、25 files 的
red／initial green／fixture 修正／原方法重驗／focused 歷程、694 張 related
PNG、完整 v1 與 v2 各 2361 張 PNG、三份 bundle 的 126／126／124 regular
files，以及 47 files 的主證據 inventory。各階段以明確清單產生 manifest，
不使用跨批 glob、不自我雜湊；主 inventory 包含建置／語系／測試／驗證工具
與結果。來源不含文件；本批產品與測試從最後 targeted 起保持一致，提交前後
另核對相同證據，不以重跑覆蓋首輪失敗。

## 邊界

跨 generation 的操作限於原生精確 ID 狀態清理，不是新帳號執行授權，也不是
跨 process 交易。Binding-away-and-back、其他 repository 的未發布 owner
變化、未知 SQL 結果及所有 projector／account cleanup 並未統一。本批
不宣稱 account 切換的 staged attachment ownership／回收已全部完成。

先前 OCR／歷史導覽單次失敗、較早 workflow 等待逾時、多個 live store 的
repair／replica 交錯及先前中止完整試跑的確切原因，均未在本批宣稱定位。
Schema、配額協定、檔案保護及語系 catalog 未改。只使用隔離 fixtures，未
launch／終止／重啟使用者 App 或 Xcode、改真實帳號或聊天、push 或發版。

真人 UI／VoiceOver、macOS 14 實機 runtime、外部帳號與公證等仍待；整體
48 項維持 42 歷史 complete、五 partial、一不適用，整體仍為 partial。
