# Quota live reader 暫存檔驗收（2026-10-20）

接續 `f2db868`，追查先前完整測試在刪除／root reload 後偶爾看見 quota
reservation 未歸零的情況。本批定位並穩定重現一條能造成相同 durable／
memory 不一致的路徑；歷史失敗沒有留下當時的 tempfile／rename trace，
不把所有舊 issue 一概歸因於此，既有紀錄保留。

## 問題與修正

StorageQuotaLedger.load 原本每次開啟都刪除 `.storage-quota-*.tmp`。
另一個 ledger 正在 persist 時，這可能是已寫入、fsync 完成但尚未 rename
的有效暫存檔。可重現的交錯是：

1. Commit 先從記憶體移除 reservation、加入 completed，寫出下一份 ledger。
2. 在 atomic rename 前開啟另一讀取器，load 清理把該暫存檔 unlink。
3. 原 commit 的 rename 失敗，磁碟仍為舊 reservation，記憶體卻已完成。
4. AppQuotaWriter 的 catch 呼叫 release，但該 token 已不在記憶體，因此不會
   再寫入。反覆開 fresh reader 仍可持續讀到磁碟 reservation。

現在暫存檔生命週期與 load 清理共用 `storage-quota-v1.lock`。Persist 在
建立暫存檔前取得 BSD exclusive flock，持有至原 rename／directory fsync
結束；檔案 descriptor 在正常返回或拋錯時關閉並釋放鎖。Loader 嘗試
nonblocking exclusive flock；若有 writer 持鎖，跳過整段暫存檔清理，
繼續讀取最後的 canonical snapshot，不等待 writer。

閒置時 loader 仍回收先前 crash 留下的暫存檔。Lock 以 O_NOFOLLOW／
O_CLOEXEC 開啟，檢查為單一 link 的 regular file，維持 0600；拒絕 symlink、
hardlink 與目錄，且不修改外部 target。原 quota 目錄 0700、ledger 0600、
JSON schema、reserve／commit／release 協定與 token 語意均保留。

這把鎖只協調遵守本版協定的暫存檔操作；沒有把兩個獨立 ledger writer
持有的記憶體 state 變成共同交易，也沒有宣稱跨版本／跨 process 的邏輯
quota authority、所有 I/O 失敗回復或所有歷史偶發 issue 已統一。

## 重現與控制

正式 red 原產品與 parent 相同，新增一 method／兩 cases（一次／八次 fresh
reader）共十 issues，runner 0.027 秒、terminal exit 1。原生 commit 停在
afterTemporaryWriteBeforeRename，確認已有真正暫存檔；fresh reader 讀到
原 reservation，同時移除了活躍暫存檔。釋放 barrier 後 commit 拋錯，重開
仍有 reservation 1／committed bytes 0，與記憶體 reservation 0／bytes 7
不一致。766 份來源核對，沒有使用 sleep 機率碰撞代替該檔案邊界。

原測試不改的 initial green 通過（runner 0.021 秒），terminal exit 0、零
issues。Red／green 來源只差 StorageQuota.swift。產品自此保持一致。

擴充控制 targeted v1 只有整合 fixture 的 updatedAt 在 SQLite roundtrip
精度不同，共兩 issues；quota、訊息內容、owner 與鎖斷言均未失敗。保留
log／exit／來源，fixture 以固定日期取代 mutator 的 wall clock，保留完整
Conversation 比較與原等待期限；產品未改。

最後 targeted 兩 runners／五 methods／兩 suites、九 cases 全過，terminal
exit 0、零 issues。底層四 methods（0.025 秒）、App 一 method（0.064 秒）：

- 一次／八次 reader 在 commit 尚未釋放時返回正確的舊 snapshot，活躍
  暫存檔仍存在；commit 之後 durable／memory usage 相同且原 token 可 replay。
- 另一個 descriptor 持鎖時保留 orphan 暫存檔，釋放後才回收；後續 reserve／
  commit 正常。既有 pre-rename crash recovery 仍納入後續完整 quota suite。
- Symlink／hardlink／directory lock 全拒絕，外部 target bytes／mode 不變；
  原權限測試另外確認 lock 0600。
- 真正 AppQuotaWriter＋ConversationStore／SQLite 的刪除保存，正常成功／
  afterCommitPersist 晚期錯誤兩 cases。SQL 完成後、quota rename 前開八個
  fresh readers，釋放後 quota generation 2／零 reservations，canonical
  完整內容、peer、精確刪除與 cancelled 狀態保留，原生 operation 恰好一次。
  晚期錯誤仍嚴格回報失敗，不以 SQL 已保存冒充正常成功收據。

## 回歸

最後 focused 兩 runners／98 methods／七 suites，terminal exit 0、零 issues。
底層完整 quota suite 17 methods（0.094 秒）、App 81 methods／六 suites
（39.025 秒）；包含完整 writer、初始人工輸入、刪除／root reload、quota
identity、啟動恢復與輸入欄匯入。最後 targeted／focused 的 766 份來源相同。

最後 related 四 runners／430 methods／36 suites，terminal exit 0、零 issues。
App 368 methods／28 suites（430.705 秒），保存 694 PNG 與 hashes；涵蓋
原人工優先回合、quota／刪除、root reload、background direct、routine／
workflow、歷史導覽與管理等路徑。最後 targeted／focused／related 的 766
份來源完全相同。

最後完整串行 **2451 Swift Testing methods／272 suites，另 135 XCTest**，
terminal exit 0、零 issues；Swift Testing／XCTest 各 17 runners，兩個外部
live methods 未啟用。App 991 methods／109 suites（993.031 秒），保存
2361 PNG 與 hashes。原初始輸入取消／刪除方法 32 cases 在同輪通過
（2.486 秒），原刪除／root reload 四 cases 亦通過（0.229 秒）；新增
canonical 刪除／quota 完成兩 cases 同輪通過（0.055 秒）。最後 targeted／
focused／related／full 的 766 份來源完全相同。

## 原生建置與證據

驗收於客戶端日期 2026-10-20（Asia/Taipei）完成；環境為 macOS 26.7
（25G229）、Xcode 27.0（27A266a）、Swift 6.4、arm64。秒數取自 runner
結果，不以主機牆鐘推算。測試全程 `FILICON_CODEX_LIVE_TEST=0`，未啟用
外部 live 測試，也未執行套件輸出的 launch smoke。

| 建置 | executable slices | bundle regular files | warning lines | 結果 |
| --- | --- | --- | --- | --- |
| 原生 Debug，arm64 | 4 | 126 | 1 | build／verify／source hashes 通過 |
| 原生 Release，arm64＋x86_64 | 8 | 126 | 13 | build／verify／source hashes 通過 |
| 全新獨立 Release package，arm64 | 4 | 124 | 6 | build／verify／source hashes 通過 |

各 bundle 四個 executable 的 ad-hoc 簽章、deep／strict 驗證均通過；兩份
Release 的所有 slices 亦核對 hardened runtime。所有 slices 的 minOS
metadata 為 14.0，不等於已在 macOS 14 實機執行。警告行數包含重複診斷，
內容為 AppIntents metadata extraction、既有 optional String 到 Any 與
Keychain deprecated API，相關來源未改，不宣稱零警告。

三份 bundle × 七語系共 21 組，每組解碼後的 1822 keys／values 完全對應
來源、零缺漏。獨立套件為
`.build/validation/QuotaLiveReaderReleasePackageV1/Filicon.app`，未 launch 或發版。

證據固定於 `.build/validation/quota-live-reader-*`。八份 manifest 共
**4260 筆 SHA-256 entries** 核對通過，包含 766 份來源、17 files 的 red／
initial green／fixture 修正／targeted 歷程、694 張 related PNG、2361 張
完整測試 PNG、三份 bundle 的 126／126／124 regular files，以及 46 files
的主證據 inventory。主 inventory 包含測試／建置／語系工具與結果，固定
清單不使用跨批 glob、不自我雜湊。文件不在來源清單內；產品自 initial
green 起保持一致，最後 targeted／focused／related／full 產品與測試來源
完全相同，提交前後另核對同一組證據與 Git HEAD。

## 邊界

只使用隔離 roots／fixtures。未 launch、重啟或終止使用者 App／Xcode，未改
真實聊天、帳號、檔案保護或外送資料。真人 UI／VoiceOver、macOS 14 實機、
外部帳號／公證等仍待；48 項維持 42 歷史 complete、五 partial、一不適用，
整體仍為 partial。
