# 附件引用提交後還原驗收（2026-10-23）

接續 `246f56c`。Commit 與 addReference 先寫 SQL 引用，再還原 bytes；
若最後引用在 SQL 已完成、檔案尚未還原時被正常移除，舊還原仍會把已隔離
的 bytes 移回 active。Index 保持 quarantined，grace 後 GC 刪除 index，
卻留下 active 孤兒檔案。若同內容的新 upload 接手，bytes 雖仍存在，舊
index 也沒有回到 active，GC 還可能錯報已刪除。

## 修正與原生重現

兩個入口在 restore 與既有 afterRestoreFileMove callback 後，改用既有
markActiveIfReachable 原子 SQL guard 重驗 reference／upload；無 owner 則
交由既有 finishQuarantine 完成隔離。未重建較新的 owner 或已退休的 row，
沒有改 schema、檔案保護、quota 或 grace policy。

正式 red 產品來源與 parent 完全相同，使用既有 afterCommitDatabase
barrier。正常 stage／commit 或 addReference 的 SQL 完成後，由另一個
正常 lifecycle 移除引用，再放行舊還原。兩 methods／八 cases 共 18 issues
（0.169 秒），terminal exit 1；保留引用的兩個 controls 通過。

兩入口各檢查保留引用、移除最後引用、同內容新 upload 接手與 index 已
退休。驗證確切 token、reference count、index state、active／quarantine
namespace、grace 回收與原 bytes。新 upload 最後正常 commit 仍可讀；已
退休 index 的 bytes 留在 quarantine，後續 reconcile 採納並經原 grace
才真正刪除。Fixture 使用隔離 CAS 與真實 SQLite，不直接模擬最後狀態。

原測試不改的 green 八 cases 全過（0.129 秒），terminal exit 0、零 issues。
766 份來源差異只有 AttachmentLifecycle.swift 的兩個 guard，測試與等待
期限未修改，產品自此保持凍結。

## 回歸與建置

Focused 兩 runners／119 methods／九 suites 全過，terminal exit 0、零 issues。
底層 36 methods／兩 suites（0.850 秒）、App 83 methods／七 suites
（55.126 秒），涵蓋完整 lifecycle／quota、writer、composer、初始輸入、
原生卡片、刪除／root reload 與啟動恢復，保存 84 PNG／hashes。
Targeted 與 focused 的 766 份來源完全相同。

本批依影響範圍執行完整 attachment lifecycle／quota 與相關 App 回歸；
沒有重新執行跨功能全套測試，也不將 parent 的 2462 methods／135 XCTest
結果算成本批完整回歸。

在 macOS 26.7／Xcode 27.0／Swift 6.4 環境，以同一份凍結來源，使用
獨立 DerivedData 重新建置原生 Debug／雙架構 Release，並建立全新獨立
ad-hoc Release package。三份均 build／正式 verify 成功，version 0.1.0、
build 1；四個執行檔簽章、App／XPC entitlements、KaTeX／Mermaid 資源與
deep strict 驗證均通過。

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

證據位於 `.build/validation/attachment-reference-restore-` 前綴，render
使用 `AttachmentReferenceRestoreFocusedV1`。七份固定 manifests 共
**1270 筆 SHA-256 entries** 核對，包含 766 份來源、red／green／focused
日誌與結束碼、84 PNG、三份 bundle 與執行解析器。來源差異另證明 red
產品等於 parent、原 red 測試不改即轉 green；清單不以跨批次 glob 或
manifest 自身建立循環雜湊。

## 邊界

只處理 commit／addReference 的晚到還原。Stage 寫檔到 token 登錄之間、
GC 判定到真正刪檔之間，以及跨 process 操作仍未成為共同交易。檔案與
SQLite 繼續依可重播狀態分開操作，未宣稱所有回收競態已解決。

未 launch／重啟使用者 App 或 Xcode、改真實帳號／聊天、push 或發版。
真人 UI／VoiceOver、macOS 14 實機、外部帳號／公證仍待；48 項維持 42
歷史 complete、五 partial、一不適用，整體仍為 partial。
