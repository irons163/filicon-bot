# 附件新 pending 期限與舊盤點驗收（2026-10-23）

接續 `a44f58c`。Reconcile 的隔離分支會傳入盤點時讀到的 quarantineAt；
若檔案移動後，另一個正常生命週期新增引用、再移除最後引用，建立較新的
pending 標記，舊回呼仍可能把 SQL 時間改回較早的盤點值，提前回收。

## 修正與原生重現

MarkQuarantinedIfUnreachable 保留已完成隔離的非 NULL 時間；其餘狀態
以目前資料列的時間標記與呼叫端提供時間的較大值發布。單一原子 SQL UPDATE
同時維持 reference／upload 不可達條件，舊 snapshot 不能把較新的 pending
標記往前移。NULL 時仍可使用呼叫端時間，新的完成回呼也能採用較晚時間。
未改 schema、檔案保護、預設 grace 或 staged lifetime。

正式 red 產品完全等於 parent，兩 methods／五 cases 共五 issues
（0.095 秒），terminal exit 1。只有新的移除尚在 pending 的 case 失敗：
舊 SQL 寫回原時間、第 61 秒提前刪除、第 91 秒已無資料可回收。未改變
transition、較新的隔離已完成，以及首個 abort／remove 完成回呼的四個
controls 均通過。

Fixture 使用真實 CAS 與 SQLite，以受控 interrupted-restore 狀態觸發
reconcile；兩個既有 afterQuarantineFileMove barriers 安排舊盤點與新移除
交錯。新的正常 addReference 先驗證原 bytes，再由正常 removeReference
留下第 30 秒的 pending 標記與已移動檔案，最後才釋放舊盤點。舊流程時鐘
已前進到第 40 秒，仍會因舊 snapshot 而寫回原時間；不是靠慢時鐘製造。
同步等待仍是原 10 秒，grace 以可控時鐘推進，沒有實際等待 30 秒。

原測試不改的 targeted green 五 cases 全過（0.091 秒），terminal exit 0、
零 issues。766 份來源差異只有 AttachmentReferenceRepository.swift，所有
控制與等待期限均未修改；產品與測試自此保持凍結。

另兩個 controls 在 SQL 尚未完成時推進時鐘，確認首個 abort／remove
完成回呼仍可使用第 30 秒，而非永久保留最初 pending 時間。最後第 61 秒
保留、第 91 秒回收；舊而未改變的隔離則仍依原期限在第 61 秒回收。

## 回歸與建置

Focused 兩 runners／125 methods／九 suites 全過，terminal exit 0、零 issues。
底層 42 methods／兩 suites（0.841 秒）、App 83 methods／七 suites
（46.684 秒），涵蓋完整 lifecycle／quota、writer、composer、初始輸入、
原生卡片、刪除／root reload 與啟動恢復，保存 84 PNG／hashes。
Targeted 與 focused 的 766 份來源完全相同。

本批按影響範圍執行完整 attachment lifecycle／quota 與相關 App 回歸，
未重跑跨功能全套測試，不以歷史完整回歸替代本批結果。

在 macOS 26.7／Xcode 27.0／Swift 6.4 環境，以相同凍結來源與獨立
DerivedData 重新建置原生 Debug／雙架構 Release，並建立全新獨立 ad-hoc
Release package。三份均 build／正式 verify 成功，version 0.1.0、build 1；
四個執行檔簽章、App／XPC entitlements、KaTeX／Mermaid 資源與 deep strict
驗證均通過。

| 建置 | 架構／切片 | Hardened runtime 切片 | Bundle regular files |
| --- | --- | --- | --- |
| Xcode Debug | arm64／4 | 0 | 126 |
| Xcode Release | arm64＋x86_64／8 | 8 | 126 |
| 獨立 Release package | arm64／4 | 4 | 124 |

所有切片的 minos metadata 均為 14.0，不代表已在 macOS 14 執行。三份
bundle 各七語、每語 1822 keys／values，21 組 decoded maps 完全對應來源。
Debug／Release／package 分別有 8／14／6 個 warning lines（含 compiler
重複 echo），來自既有 Optional-to-Any coercion、Keychain deprecated API
與 AppIntents metadata extraction；沒有 build error。

證據位於 `.build/validation/attachment-pending-deadline-` 前綴，render
使用 `AttachmentPendingDeadlineFocusedV1`。七份固定 manifests 共
**1271 筆 SHA-256 entries** 核對，包含 766 份來源、red／green／focused
日誌與結束碼、84 PNG、三份 bundle 與執行解析器。來源差異另證明 red
產品等於 parent、原 red 測試不改即轉 green；清單不以跨批次 glob 或
manifest 自身建立循環雜湊。

## 邊界

本批只處理 SQL 發布不得早於目前的 pending 標記。檔案與 SQL 仍為分開
操作，GC 判定到刪檔、stage 寫檔到 token 登錄、後續新 transition 與跨
process 的共同交易仍有邊界，未宣稱所有回收競態已解決。

未 launch／重啟使用者 App 或 Xcode、改真實帳號／聊天、push 或發版。
真人 UI／VoiceOver、macOS 14 實機、外部帳號／公證仍待；48 項維持 42
歷史 complete、五 partial、一不適用，整體仍為 partial。
