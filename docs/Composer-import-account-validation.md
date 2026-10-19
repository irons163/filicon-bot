# 輸入欄附件匯入帳號驗收（2026-10-19）

接續 `3d94fc4`。先前修正約束 Send 的初始保存，但檔案匯入在等待 stage
返回後，仍直接寫入目前 pendingAttachments／errorMessage。帳號切換不會
撤銷舊匯入，舊批次可繼續讀取下一個檔案；每個 Task 的 defer 也直接把
isImportingAttachments 設為 false，可能覆蓋另一個仍在等待的匯入。

## 修正範圍

每次匯入取得獨立 UUID，檔案、語音接受與剪貼簿圖片共用相同 admission／
adoption／完成檢查。只有目前仍持有身分且未取消的 Task 能把 stage 結果
加入輸入欄或發布錯誤；每個檔案開始前重驗，帳號往返不能復活舊 UUID。
語音在 adoption 返回後再次檢查，才附加 transcript；只消耗仍符合原結果的
voiceComposer result，不以舊回呼取走後來的結果。

帳號 teardown 在第一個 await 前清空有效匯入身分、釋放匯入 busy，並清除
輸入欄的 pending metadata。只擷取當時輸入欄持有的確切 staged upload
tokens 作 abort；Send 已取走的附件不在此集合，不清空所有 stagedAttachments。
晚期 stage 成功返回後，撤銷的匯入只 abort 自己取得的 token，不按 blob ID
移除新帳號的 token，也不回寫輸入欄。原生 attachment repository 仍依所有
references／uploads 決定 quarantine，既有共用 bytes 不因單一 abort 移除。

完成匯入只移除自己的 UUID，busy 依剩餘有效匯入計算。檔案匯入現在回傳可
忽略的 Task handle，供呼叫者等待或取消；既有 UI 呼叫保留。檔案讀取失敗
仍允許同帳號同批次後續成功項目，重複內容仍只保留一個輸入欄 upload。

## 重現與控制

新增隔離 AppModel／實際 AttachmentLifecycle fixture，使用原生
afterUploadIndex fault barrier，沒有使用真實帳號、剪貼簿或錄音裝置。
正式 red 一 method／四 cases 共 16 issues（runner 0.566 秒），terminal
exit 1；涵蓋帳號切換與切回原帳號，分別測成功返回及 index 已寫入才拋錯。
重現舊附件加入新輸入欄、繼續第二個舊檔案、晚期錯誤覆蓋新狀態，以及舊
busy 未同步釋放。當時產品 AppModel 與 parent 完全相同，766 份來源核對。

原四 cases 未改的 initial green 全過（runner 0.249 秒），terminal exit 0。
red／initial green 來源只差 AppModel。後續補上語音 await 後重驗與可等待／
取消的檔案匯入 handle，再用 handle 等到兩個實際 Task 完成後作嚴格比較。

擴充控制首輪 targeted v1 在編譯時失敗：三處 CustomDump 同步 autoclosure
中直接 await actor 讀取。保留 log／exit／來源；改為先讀值再比較，產品
未改，不刪除斷言。最後 targeted 五 methods／十 cases 全過（0.468 秒），
terminal exit 0、零 issues：

- 四 cases：切換／切回原帳號 × 成功／晚期錯誤；只出現新帳號檔案，舊
  批次不讀第二檔，新草稿／錯誤／原聊天內容不變，新 bytes 正確。
- 兩 cases：同帳號重疊匯入，以及舊帳號晚期失敗而新匯入仍在 stage barrier。
  等舊 Task 真正完成後，新匯入 busy 仍為 true，釋放新 barrier 後才結束。
- 兩 cases：帳號切換清除已完成的 composer upload，立即用同一 bytes 重匯。
  比對確切舊 token 消失、新 token 保留；共用情境另外保留第三方 upload
  token、canonical 訊息、durable reference 及可讀取的完整 bytes。
- 同帳號缺檔／成功／同內容重複檔，保留成功且只有一個 upload；另明確取消
  匯入，等待 Task 完成後輸入欄空白、無錯誤且無 upload 遺留。

## 回歸

最後 focused 兩 runners／57 methods／九 suites，terminal exit 0、零 issues。
底層 16 methods／兩 suites（0.677 秒）、App 41 methods／七 suites
（27.008 秒），包含既有初始輸入、直接發布、圖片、問答、憑證、群組檔案、
精確 binding 與 attachment lifecycle。

最後 related 四 runners／426 methods／36 suites，terminal exit 0、零 issues。
App 367 methods／28 suites（395.478 秒），保存 694 PNG 與 hashes；涵蓋
quota／刪除、root reload、人工優先回合、原生核准、routine／workflow、背景
發布、歷史導覽與管理等路徑。最後 targeted／focused／related 的 766 份
來源完全相同。

完整 v1 全 runners 跑完，terminal exit 1，只有未修改的
lateInitialSaveReceiptCannotReviveRevokedInput 中，原生 delete／綁定聊天／
附件／晚期保存錯誤一 case 在最後仍觀察到 reservationCount 1（預期 0）。
其他原訊息／owner／取消／bytes 斷言未失敗。App 990 methods／109 suites
（839.658 秒），全輪 2447 Swift Testing methods／272 suites，另 135 XCTest
零失敗，兩個外部 live methods 未啟用，保存 2361 PNG／hashes；766 份來源
核對。本批新增五 methods／十 cases 在此輪也全過（suite 0.346 秒）。

原方法未改的 32 cases 定向重跑全過（1.874 秒），terminal exit 0、零 issues，
同 766 份來源核對。未放寬等待或斷言，也未把重跑成功當成 reservation
issue 的根因已定位。首輪完整 log／exit／來源／結果／renders 與 gate script
均保留。

最後完整 v2 串行 **2447 Swift Testing methods／272 suites，另 135 XCTest**，
terminal exit 0、零 issues。Swift Testing／XCTest 各 17 runners，兩個外部
live methods 未啟用；App 990 methods／109 suites（815.790 秒），保存
2361 PNG 與 hashes。原方法 32 cases 在同輪亦通過（1.909 秒），新增五
methods／十 cases 全過。最後 targeted／focused／related／原方法重驗／
完整 v1／完整 v2 的 766 份來源完全相同。完整重跑未修改產品或測試，
首輪 reservation issue 的根因仍未定位。

## 原生建置與證據

驗收環境為 macOS 26.7（25G229）、Xcode 27.0（27A266a）、Swift 6.4、arm64，
日期採客戶端 2026-10-19／Asia/Taipei。秒數取 runner 結果，不以主機牆鐘
推算。測試全程 `FILICON_CODEX_LIVE_TEST=0`，沒有執行套件輸出的 launch smoke。

| 建置 | executable slices | bundle regular files | warning lines | 結果 |
| --- | --- | --- | --- | --- |
| 原生 Debug，arm64 | 4 | 126 | 2 | build／verify／source hashes 通過 |
| 原生 Release，arm64＋x86_64 | 8 | 126 | 14 | build／verify／source hashes 通過 |
| 全新獨立 Release package，arm64 | 4 | 124 | 6 | build／verify／source hashes 通過 |

各 bundle 四個 executable 的 ad-hoc 簽章、deep／strict 驗證均通過；兩份
Release 的所有 slices 亦核對 hardened runtime。所有 slices 的 minOS
metadata 為 14.0，不等於已在 macOS 14 實機執行。警告行數包含重複診斷，
內容為 AppIntents metadata extraction、既有 optional String 到 Any 與
Keychain deprecated API，相關來源未改，不宣稱零警告。

三份 bundle × 七語系共 21 組，每組解碼後的 1822 keys／values 完全對應
來源、零缺漏。獨立套件為
`.build/validation/ComposerImportReleasePackageV1/Filicon.app`。

證據固定於 `.build/validation/composer-import-*`。九份 manifest 共
**6631 筆 SHA-256 entries** 核對通過：766 份來源、22 files 的 red／initial
green／編譯修復／targeted／原方法重驗與首輪 gate 歷程、694 張 related
PNG、完整 v1／v2 各 2361 張 PNG、三份 bundle 的 126／126／124 regular
files，以及 51 files 的主證據 inventory。主 inventory 包含測試／建置／
語系工具與結果、完整 v1 紀錄；固定清單不使用跨批 glob、不自我雜湊。
文件不在來源清單內，產品自 targeted v1 起未改，編譯修復後的產品與測試
自最後 targeted 起保持一致。提交前後另核對同一組證據與 Git HEAD。

## 邊界

本批實際執行檔案匯入、帳號 teardown 與 attachment repository 的隔離整合
案例；語音／剪貼簿接入同一防護，未宣稱執行過真人錄音或操作真實剪貼簿。
聊天切換、整體 composer draft 隔離與完整 voice controller 生命週期不在
本批完成範圍。已送出附件的跨 account staged ownership／recovery，以及
binding ABA／跨 repository 或 process 交易仍未統一。

Stage 在回傳 upload 前就拋錯時，呼叫者沒有可 abort 的 token；本批保留
既有 index／startup reconciliation 與到期政策，不宣稱立即清完這類未知
結果。Abort I/O 失敗亦依既有恢復路徑處理，不以忽略錯誤冒充已刪除。

Schema、quota 協定、file protection 與語系 catalog 未改。真人 UI／VoiceOver、
macOS 14 實機、外部帳號與公證等仍待；48 項維持 42 歷史 complete、五 partial、
一不適用，整體仍為 partial。
