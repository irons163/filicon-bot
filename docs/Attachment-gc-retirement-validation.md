# 附件 GC 刪檔後的 index 退休驗收（2026-10-23）

接續 `00d6ea8`。GC 刪除舊隔離檔案後，原本只以 id 與目前不可達條件刪除
SQL row。若同內容的新上傳已建立新的 pending／quarantined transition，
舊 GC 仍會刪掉新 row，使實體 bytes 留存但容量記錄消失；有新持有者或
另一個 collector 已退休 row 時，原本也無條件增加 deleted。

## 修正與原生重現

新增單一 SQL conditional DELETE，確認仍為 quarantined、隔離時間等於
原盤點，以及目前沒有 reference／upload。只有真正刪除該 row 才回傳
true；GC 也只在此時增加 deleted。Missing-file reconciliation 仍使用
原有不可達清理入口。未改 schema、檔案保護、quota 或 grace policy。

正式 red 產品完全等於 parent，一 method／六 cases 共 19 issues
（0.116 秒），terminal exit 1。新的 pending／quarantined row 被刪除，
50 bytes 與 uniqueBlobCount 的記帳歸零；upload／reference 與另一個
collector 的情境則錯報退休數。未出現新工作的正常隔離控制通過。

Fixture 使用既有 afterGarbageCollectionFileDelete barrier，先確認舊
active／quarantine bytes 均已不存在，才執行新的正常 stage／commit／
abort。Pending 控制在既有 afterAbortDatabase 注入失敗，再正常 replay
檔案工作；不直接寫入期望的最後狀態。使用隔離 CAS 與真實 SQLite，
同步等待仍為原 10 秒。

六 cases 是正常退休、新 upload、新 reference、新 pending、新完成隔離，
以及另一 collector 已退休。檢查原 bytes、精確 token、reference count、
state／時間、兩個 namespace、容量與 uniqueBlobCount。新 bytes 在第 62
秒建立，正常完成目前操作後，第 121 秒保留、第 123 秒才依完整 grace
回收。另一 collector 的退休數為一，舊 collector 應為零。

原測試不改的 targeted green 六 cases 全過（0.113 秒），terminal exit 0、
零 issues。766 份來源差異只有 AttachmentLifecycle.swift 與
AttachmentReferenceRepository.swift，測試與等待期限均未修改；產品與測試
自此保持凍結。

## 回歸與建置

Focused 兩 runners／126 methods／九 suites 全過，terminal exit 0、零 issues。
底層 43 methods／兩 suites（0.865 秒）、App 83 methods／七 suites
（46.978 秒），涵蓋完整 lifecycle／quota、writer、composer、初始輸入、
原生卡片、刪除／root reload 與啟動恢復，保存 84 PNG／hashes。
Targeted 與 focused 的 766 份來源完全相同。

本批依影響範圍跑完整 attachment lifecycle／quota 與相關 App 回歸，未
重跑跨功能全套測試，不以歷史完整測試結果替代本批驗證。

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

證據位於 `.build/validation/attachment-gc-retirement-` 前綴，render
使用 `AttachmentGCRetirementFocusedV1`。七份固定 manifests 共
**1271 筆 SHA-256 entries** 核對，包含 766 份來源、red／green／focused
日誌與結束碼、84 PNG、三份 bundle 與執行解析器。來源差異另證明 red
產品等於 parent、原 red 測試不改即轉 green；清單不以跨批次 glob 或
manifest 自身建立循環雜湊。

## 邊界

本批只處理舊檔已刪除後的 SQL 退休，以目前狀態、時間與可達性匹配，
未建立整個 blob 生命週期的共同 generation。刪檔前的新持有者交錯、stage
寫檔到 token 登錄、其他新 transition 與跨 process 的檔案／SQL 共同交易
仍有邊界，未宣稱所有 GC 競態已解決。Deleted 是本輪真正退休的隔離 row
數，不是底層 unlink 呼叫次數。

未 launch／重啟使用者 App 或 Xcode、改真實帳號／聊天、push 或發版。
真人 UI／VoiceOver、macOS 14 實機、外部帳號／公證仍待；48 項維持 42
歷史 complete、五 partial、一不適用，整體仍為 partial。
