# 附件雙 Swift 程序 Lifecycle 驗收（2026-10-24）

接續 `94bb7f6`，補上兩個獨立 Swift 程序共同執行完整 Lifecycle 的交錯
驗證。本批只變更測試與文件；472 份產品及建置輸入與 `94bb7f6` 相同，
沒有新增產品開關，也沒有修改檔案保護或原有 root／SQLite 協調。

## 程序與觀測方式

父端以 Swift Testing 協調兩個原生 xctest 程序，各自載入同一測試 bundle，
執行實際 AttachmentStore、AttachmentLifecycle、AttachmentReferenceRepository
API。JSON 請求指定同一 CAS／SQLite，worker 分別初始化自己的連線；兩邊
ready 後才開始操作，避免把初始化與操作交錯混在一起。

Worker 只接收環境變數白名單，輸出原生日誌、操作回報及階段 marker。
父端確認兩個 PID 互異、不同於父程序，檢查回報所用 database 路徑，並
以獨立 WAL 連線觀察尚未提交的狀態。沒有 worker 回報的零項測試執行
不算成功；持鎖者刻意被終止的兩個 cases 則另外驗證非零退出。

Worker XCTest suite 在一般父端回歸不註冊 case，因此原本的 16 XCTest
計數保持不變。子程序各自執行的一項 XCTest 不重複加進父端測試總數。
程序結束使用 terminationHandler 與有期限的非同步等待。

## 七個完整交錯情境

四個 cases 交叉 remove→add／add→remove，以及正常放行／終止持鎖者。
第一個 worker 在 SQL 已提交、root 鎖內目的地驗證完成而來源尚未移除
的位置暫停；另一 worker 確認進入檔案協調入口後，100 ms 觀察窗內仍
不得完成。WAL observer 此時看到零 owner 與 quarantinePending。

Remove→add 完成後，只有新 owner 的一份 active 內容，token 已消耗，
容量只計一次；add→remove 完成後為無 owner 的正確 quarantine，保留
較新的 pending 時間。父端以 59／61 秒邏輯時間驗證完整 grace，提早
GC 不刪，期限後才刪除 bytes 與 index。終止持鎖者會讓 OS 釋放 flock，
另一 worker 可正常完成相同結果，不要求被終止者產生結束回報。

另三個 cases 交叉 GC 與 data／file／prepared stage＋commit。GC worker
先持有 SQLite 寫入交易，再暫停於 eligibility 已重驗、尚未刪檔處；
另一 worker 完成 ingest 並發出 blob-written，登錄仍須等待。放行後
舊 GC 退休一筆舊 index，新 upload 以 surviving active bytes 登錄、
commit 成一個 owner；最後精確讀取原內容，無 staged token，容量為
一份 active blob。

## 選擇器修正與未確認的首次失敗

第一版原生 Class/method 選擇器在自訂 worker suite 中執行零項測試，
父端七 cases 逾時（105.195 秒、七 issues）。保留原日誌、請求、來源
snapshot 與診斷；改為選取只有一個測試方法的 worker 類別後，原生
診斷可實際執行一項 worker，並產生 GC 回報。

修正選擇器後，引用交錯四 cases 通過，但 GC 的 data 入口曾在登錄前
回報 corrupt，共五 issues（2.404 秒）；file／prepared 通過。該次未
捕捉 lock state 或 underlying errno，原因仍未確認，不將其直接歸因
於系統鎖定或產品競爭。

當前系統顯示未鎖定後，同一份原碼重跑三個 GC cases 全過（0.670 秒）。
再加入只在失敗時記錄 lstat、open errno、讀取長度及 digest 的探針，
並記錄 worker 起始 console lock state；沒有更改保護選項或加重試來
吞掉失敗。加入診斷的七 cases 全過（1.493 秒），後續完整回歸也通過；
所有正常結束的核心 worker 回報 consoleLocked=false。先前失敗原件
與當時來源仍保留，未宣稱其原因已定位。

## 負向控制

暫時只移除產品 flock 迴圈、保留其餘程式與觀測點，四個引用交錯 cases
回報 **18 issues**（1.107 秒；17 個 recorded-issue lines），terminal
exit 1，包含操作提前完成與內容全失。原產品碼立即以精確 bytes 還原，
counterfactual snapshot 與來源 hashes 保留，不納入產品提交。

另一個控制只讓 peer worker 使用不同 index，四 cases 回報 **32 issues**
（0.870 秒），terminal exit 1；測試可辨識分裂 authority，而非只確認
兩個程序都結束。移除控制後，正式回歸使用共同 index。負向控制之後
的最終產品碼與 `94bb7f6` 完全相同。

## 完整回歸與產品 bundle 重驗

FiliconTests **1150 Swift Testing methods／122 suites，加 16 XCTest**
全過（54.940 秒），terminal exit 0、零 issues，一個外部 live 方法
未啟用。相關 App **83 methods／七 suites** 全過（45.468 秒），保存
84 PNG／hashes；其他 App suites 未重跑。兩次回歸的 766 份來源與
診斷後的成功版本相同，僅一份測試檔不同於基底提交。

本批沒有重新建置原生產品，沿用 `94bb7f6` 的 Debug／雙架構 Release／
獨立 ad-hoc Release package。三份重新執行正式 verify、deep strict
簽章、entitlements、資源及架構檢查，bundle 檔案 hashes 與基底逐筆相同。

| 沿用 bundle | 架構／切片 | Hardened runtime 切片 | Regular files |
| --- | --- | --- | --- |
| Xcode Debug | arm64／4 | 0 | 126 |
| Xcode Release | arm64＋x86_64／8 | 8 | 126 |
| 獨立 Release package | arm64／4 | 4 | 124 |

均為 version 0.1.0／build 1、minos metadata 14.0；七語各 1822 keys／
values、21 組 decoded maps 與來源相同。這不代表已於 macOS 14 執行。

## 證據與邊界

證據使用 `.build/validation/attachment-process-lifecycle-` 前綴。八份
固定 manifests 共 **1914 筆 SHA-256 entries** 核對，含 766 份來源、
608 個程序 artifacts、歷史失敗及負向控制、84 PNG、重驗後的三份
bundle 與基底參考。程序 artifacts 僅取九個明確指定的本批目錄，核對
七個正式情境、14 次 Swift worker 執行、12 份正常回報與兩次預期終止；
清單不跨批次 glob，也不以 manifest 自身建立循環雜湊。

實測環境為 macOS 26.7／Xcode 27.0／Swift 6.4，同一主機的原生 XCTest
worker；沒有宣稱雙 GUI App、跨主機／不同檔案系統或 macOS 14 實機
已驗證。Advisory 協定外檔案操作、不同 authority 所有權政策、完整
transition generation 與公平性／吞吐量仍有邊界。首次 data 入口的
未確認失敗仍需後續診斷。

真人 UI／VoiceOver、實機／外部帳號與公證仍待；48 項維持 42 歷史
complete、五 partial、一不適用，整體仍為 partial。
