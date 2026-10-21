# Quota 失敗回復與附件取消清理驗收（2026-10-22）

接續 `a50b1e3`。讀取器已不再移除活躍暫存檔，但 reserve／commit／release
遇到真正的 rename 前錯誤時，仍可能把尚未落盤的狀態留在同一 actor。
重新開啟能讀到舊資料，不代表原 actor 已能正確重試。

## 修正

三條路徑在修改 State 前保存完整快照；只有 persist 拋錯時，回復 records、
reservations、completed token cache 與 ledgerGeneration，再拋出原錯誤。
既有 remove／reconcile 已採相同邊界，本批沿用該方式。

Persist 的 throw 邊界仍在 atomic rename 之前；afterReservationPersist、
afterCommitPersist、afterReleasePersist 都留在回復區塊之外。已落盤後才
回報錯誤時保留真正 durable transition，原 token replay 仍為 idempotent，
不把已成功保存的 state 回復成舊值。Quota schema、鎖與權限協定未改。

## 重現與控制

正式 red 一 method／六 cases（reserve／commit／release × rename 前／
落盤後）共 13 issues，runner 0.020 秒、terminal exit 1。所有 issues
集中於 rename 前三 cases；落盤後三 cases 均通過。當時產品與 parent
完全相同，766 份來源核對：

- Reserve 前錯誤留下 phantom reservation，原 token 的重試只回傳記憶體
  內容，沒有真正落盤。
- Commit 前錯誤留下 phantom completed receipt，原 token 重試誤判已成功，
  durable reservation 仍存在，record 未提交。
- Release 前錯誤從記憶體移除 reservation，重試變成 no-op，磁碟仍保留。
- 三者的 ledgerGeneration 都可能先於 durable authority 前進。

原六 cases 未改的 initial green 通過（0.036 秒），terminal exit 0、零
issues。Red／green 來源只差 StorageQuota.swift，quota 產品自此未再改。

最初 targeted 兩 methods／兩 suites、十 cases 全過，terminal exit 0、零
issues；底層六 cases（0.020 秒）、App 四 cases（0.119 秒）：

- 同一 ledger 失敗後與 fresh reader 的 usage 相同，rename 前原 ledger
  bytes 完全不變，peer record／已完成 token 可 replay。重試原 token 真正
  寫入一次，generation 正確，再次 replay 不增加 generation 或改變 usage。
  Reserve 重試保留一筆有效 reservation；commit／release 重試皆為零。
- 真正 AppQuotaWriter＋ConversationStore／SQLite，reserve／commit ×
  rename 前／落盤後四 cases。原錯誤仍回報失敗；只在 SQL 已執行的 commit
  cases 看見新聊天內容，不用 quota 結果偽造 SQL 回條。
- Writer 正常清理自己擁有的 reservation 後，同一 writer 明確重試成功。
  canonical 完整訊息、原 binding 與 peer history／charge 保留，operations
  精確為 first／retry 或只有 retry，最終 memory／durable 相同且零 reservations。

## 回歸

最初 focused 兩 runners／100 methods／七 suites，terminal exit 0、零 issues。
底層 quota suite 18 methods（0.128 秒）、App 82 methods／六 suites
（61.296 秒），包含完整 writer、初始輸入、刪除／root reload、quota identity、
啟動恢復與輸入欄匯入。最後 targeted／focused 的 766 份來源相同。

最初 related 四 runners／432 methods／36 suites，terminal exit 0、零 issues。
App 369 methods／28 suites（481.726 秒），保存 694 PNG 與 hashes，涵蓋
原人工優先回合、quota／刪除、root reload、背景 direct、routine／workflow、
歷史導覽與管理等路徑。最後 targeted／focused／related 的 766 份來源相同。

首輪完整試跑在未修改的原生卡片故障案例抓到 12 issues，全在
incomingCardSaveFailureRetriesWithoutDuplicateAnswerOrCredentialWrite 的
rename 前案例，且只有最後 ledgerGeneration 斷言。舊期待值固定計入四次
轉移，包含未落盤的 reserve 嘗試與其後多餘 release；修正後正確回復原
記憶體狀態，只有真正成功的 rollback save 的 reserve＋commit 兩次。
原內容／card rollback、零 reservations、重複答案與憑證寫入斷言未失敗。

確認失敗是這個固定期待值後，主動只停止本批 swift-test process，terminal
exit 130；沒有宣稱首輪完整跑完或通過。保留 log／exit／來源／結果、當時
830 張 PNG／hashes，以及原 gate scripts。原 focused／related 日誌與 694
張 PNG 另存，最後來源只比當時多原生卡片測試的 generation 期待值。

將原斷言改為 rename 前 +2、落盤後仍 +4，沒有移除 generation 檢查、放寬
等待或改產品。原方法 36 cases 定向重跑全過（runner 5.836 秒），terminal
exit 0、零 issues；其中其餘兩種落盤後故障各十二 cases 仍檢查原 +4。
此方法加入新的 focused／related filter，以同一組 766 份來源重跑驗收。

中間 targeted 兩 runners／兩 methods／兩 suites、十 cases 全過，terminal
exit 0、零 issues；底層六 cases（0.035 秒）、App 四 cases（0.281 秒）。

中間 focused 兩 runners／101 methods／八 suites，terminal exit 0、零 issues。
底層 18 methods（0.229 秒）、App 83 methods／七 suites（58.797 秒），包含
原生卡片 36 cases。當時 targeted／native controls／focused 的 766 份來源
完全相同；產品自 initial green 後未改。

後續 related v2 在未修改的輸入欄附件共用測試出現一 issue：只等 upload
token 移除，就檢查其後才完成的 quarantine。原生 abort 路徑先更新 DB，
再非同步移動 CAS 檔案與發布 terminal state；fixture 沒等完整清理。保留
此輪 log／exit／來源／結果與 694 PNG／hashes；只停止本批測試 process，
terminal exit 130，不宣稱該輪全部完成或通過。

Fixture 在原 ten-second deadline 內等最終 `.quarantined`，原狀態斷言與
token／shared bytes 檢查保留，不延長期限、不改產品。這個完整兩 cases
方法與原生卡片 36 cases 一起加入最後 targeted，避免只驗收新測試。
這一步只排除提早觀察的可能，並未證明底層清理本身沒有競態。

當時 targeted 兩 runners／四 methods／四 suites、48 cases，terminal exit 0、
零 issues；底層六 cases（0.020 秒）、App 42 cases（9.278 秒），包含上述
兩個舊測試的完整方法及所有原嚴格結果。

當時 focused 兩 runners／101 methods／八 suites，terminal exit 0、零 issues。
底層 18 methods（0.184 秒）、App 83 methods／七 suites（100.178 秒）；
原生卡片與輸入欄匯入完整方法皆通過，最後 targeted／focused 的 766 份
來源完全相同。

當時 related 四 runners／433 methods／36 suites，terminal exit 0、零 issues。
App 370 methods／28 suites（830.288 秒），保存 694 PNG 與 hashes；包含原生
卡片完整 36 cases 與附件最終 quarantine 兩 cases。最後 targeted／focused／
related 的 766 份來源完全相同。

完整 v2 全部 runners 跑完，terminal exit 1，2453 Swift Testing methods／
272 suites，另 135 XCTest 零失敗，兩個外部 live methods 未啟用。App 992
methods／109 suites（2029.138 秒），只有兩個未修改的方法共三 issues：
LocalImageGallery 的 webp:source-changed／local-mailbox 一 case 未出現核准；
Mermaid SVG 的 appearance 方法有 failure callback 與 `.notReady` 兩 issues。
所有 quota 新案例通過；此輪保存 2359 PNG／hashes 與 766 份來源。

兩個原方法未改的定向重跑全過，terminal exit 0、零 issues，runner 22.320 秒。
LocalFormats 完整 160 cases（20.814 秒）、Mermaid appearance 一 case
（1.505 秒），沒有延長等待或修改斷言。沒有把重跑成功當成三個 issues 的
原因已定位；完整 v2 log／exit／來源／結果／renders 與原 gate script 保留。
接著以相同 766 份來源執行完整 v3。

## 附件取消清理競態

完整 v3 在同來源的附件 shared=false case 仍出現一 issue：等滿原期限後
狀態是 `.active`，不是 `.quarantined`。因此不是僅補 fixture 等待就能
解決。主動只停止本批測試，exit 130；保留 log／exit／來源／結果與當時
1400 PNG／hashes，沒有將中止輪次當成完整通過。

穩定重現的原因是舊 abort 完成 quarantine 後，看見新 upload 就恢復檔案；
但 restore 的 await 期間，該 upload 又被撤銷。舊路徑仍無條件 markActive，
覆蓋新的 quarantine-pending，留下零 references／uploads 的 active blob。

為精確控制 restore 後的邊界，先只在該分支加入既有 afterRestoreFileMove
fault callback，沒有改變原判斷。這份 red 一 method／兩 cases 共三 issues
（runner 0.075 秒），只有撤銷 replacement 的 case 失敗，保留 upload 的
控制通過。測試以真實 CAS／SQLite API 建立 replacement，並於既定 barrier
直接退休其 authority token；不是聲稱透過真人 owner 編輯 UI 操作。

現在 SQL 以同一 UPDATE 原子重驗 reference 或 upload，只有仍 reachable
才發布 active。若 restore 後已失去 owner，回到 quarantine 完成原清理；
若 index row 已退休，保留檔案於 quarantine，由 reconciliation 接管。
不以舊 callback 覆蓋新的不可達狀態，所有 bytes 仍依原 grace period 保留。

原 red 測試不改的 green 通過（runner 0.059 秒）；只改 AttachmentLifecycle
與 AttachmentReferenceRepository，quota 產品保持原修正。之後擴充 retained
upload、正式 reference、retired upload 三 controls，及 index row 已刪的
獨立 case，檢查不恢復舊 row、可由 reconciliation 收回 unindexed bytes。

最後 targeted 兩 runners／六 methods／五 suites、52 cases，terminal exit 0、
零 issues；底層十 cases（0.116 秒）、App 42 cases（7.999 秒）。包含原生
卡片 36 cases 與輸入欄附件完整兩 cases；所有產品從附件 green 起未再改。

合併修正後最後 focused 兩 runners／111 methods／九 suites，terminal exit 0、
零 issues；底層 28 methods／兩 suites（0.491 秒）、App 83 methods／七 suites
（61.363 秒）。包含完整 quota／附件 lifecycle、writer、原生卡片與 composer
方法，最後 targeted／focused 的 766 份來源完全相同。

合併修正後最後 related 四 runners／435 methods／36 suites，terminal exit 0、
零 issues；App 370 methods／28 suites（569.477 秒），保存 694 PNG／hashes。
包含附件清理、原生卡片、quota／root reload、routine／workflow 與歷史導覽。
最後 targeted／focused／related 的 766 份來源相同，所有產品自附件 green
起保持一致。

## 最後完整測試與 OCR 邊界

最後完整 v4 全部 runners 跑完，terminal exit **1**：2455 Swift Testing
methods／272 suites，另 135 XCTest 零失敗；Swift Testing／XCTest 各 17
runners，兩個外部 live methods 未啟用。底層 1117 methods／122 suites
全過（57.354 秒），App 992 methods／109 suites（1212.410 秒）只剩一個
未修改 OCR 方法的 issue，其他 runners 通過；沒有宣稱完整測試全綠。

失敗為 incomingImageReviewRendersActualPreviewInTheNativeDirectTranscript
的 zh-Hant／dark／320 case，Vision OCR 把 `EXACT` 認為 `EXAT`，因而不符合
原 exact text 斷言。直接檢視該 PNG，可見完整的
`EXACT_CURRENT_IMAGE_PEER_TASK`；原圖與辨識輸出均保留，不放寬文字斷言。
短暫抽樣也確認測試程序有檔案作業與正常 run-loop 活動，保留 sample log，
未因重複輸出而誤中止或重啟使用者 App。

此輪原生卡片 36 cases、composer 清理兩 cases、quota writer 四 cases 與
原刪除／root reload 四 cases 都通過；前一輪失敗的 LocalFormats 160 cases
與 Mermaid appearance 也通過。保存 2361 PNG 與 hashes，766 份來源核對。

OCR 原方法未改的 28 cases 定向重驗全過（runner 21.710 秒），terminal
exit 0、零 issues，另保存 28 PNG／hashes。沒有延長等待、修改 OCR 校正或
更改產品字型。定向通過不覆蓋完整輪次 exit 1，也不宣稱 OCR 不穩定性已修復。
最後 targeted／focused／related／full／OCR 原方法重驗的 766 份來源完全相同。

## 原生建置與證據

驗收於客戶端日期 2026-10-22（Asia/Taipei）完成，環境為 macOS 26.7
（25G229）、Xcode 27.0（27A266a）、Swift 6.4、arm64。秒數採 runner
結果，不以主機牆鐘推算。全程 `FILICON_CODEX_LIVE_TEST=0`；原生建置獨立
接續完整測試的已記錄 exit 1，不將建置成功當成完整測試通過。

| 建置 | executable slices | bundle regular files | warning lines | 結果 |
| --- | --- | --- | --- | --- |
| 原生 Debug，arm64 | 4 | 126 | 2 | build／verify／source hashes 通過 |
| 原生 Release，arm64＋x86_64 | 8 | 126 | 14 | build／verify／source hashes 通過 |
| 全新獨立 Release package，arm64 | 4 | 124 | 6 | build／verify／source hashes 通過 |

各 bundle 四個 executable 的 ad-hoc 簽章、deep／strict 驗證均通過；兩份
Release 所有 slices 亦核對 hardened runtime。所有 slices 的 minOS
metadata 為 14.0，不等於已在 macOS 14 實機執行。警告行數包含重複診斷，
為 AppIntents metadata extraction、既有 optional String 到 Any 與 Keychain
deprecated API，相關來源未改，未宣稱零警告。

三份 bundle × 七語系共 21 組，每組 1822 keys／values 解碼後完全對應
來源、零缺漏。獨立套件為
`.build/validation/QuotaRollbackReleasePackageV1/Filicon.app`；沒有執行套件
輸出的 launch smoke，未 launch 或發版使用者 App。

固定證據位於 `.build/validation/quota-rollback-*`。十五份 manifests 共
**11042 筆 SHA-256 entries** 核對通過，包括 766 份來源、93 files 的 red／
green／控制／中止與原方法重驗歷程、694 張最後 related PNG、2361 張最後
full PNG、28 張 OCR 重驗 PNG、三份 bundle 的 126／126／124 regular files，
以及原 related／中止／失敗各輪的 694／830／694／2359／694／1400 PNG。
主 inventory 固定 53 files，包含原生獨立 gate、sample log、各工具與結果。

清單不使用跨批 glob、不自我雜湊，保留每個 source transition 的精確差異。
Quota 產品自 initial green 後未改，所有產品自附件 green 後未改；最後
targeted／focused／related／full／OCR 重驗來源完全相同。文件不在 766 份
來源清單中，提交前後另核對同一組證據與 Git HEAD。

## 邊界

本批修正單一 ledger 的三條 state transition，沒有把 SQLite operation 與
quota 落盤變成同一交易。Commit 前 quota 錯誤時，SQL 可能已保存而 quota
仍維持先前 charge；既有 caller 的錯誤／收據／盤點協定仍負責後續處理。
也未新增 writer 對持續 cleanup I/O 失敗的重試政策，未宣稱跨 writer、跨
process 的邏輯 authority 或所有歷史偶發 issues 已統一。

附件修正限於 quarantine 完成／restore 的可達性重驗；未將檔案移動與 SQL
變成共同交易，也未宣稱所有 reconciliation／projector 的 state 更新已
統一。先前圖片核准與 Mermaid 完整測試三個 issues 的原因仍未定位。

只使用隔離 roots／fixtures。真人 UI／VoiceOver、macOS 14 實機 runtime、
外部帳號與公證等仍待；48 項維持 42 歷史 complete、五 partial、一不適用，
整體仍為 partial。
