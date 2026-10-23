# 附件 GC 刪檔前重驗驗收（2026-10-23）

接續 `88f0067`。GC 先讀取隔離盤點與 reference count，再跨 actor 刪檔。
若新持有者或新隔離已在刪檔前完成，原本仍依舊盤點刪除 quarantine bytes。
SQL 退休即使拒絕刪除較新的 row，也無法還原已刪掉的 bytes；已提交但尚未
完成 restore 的新引用會因 missing 而失敗，新隔離也可能在 grace 前消失。

## 修正與原生重現

GC 在進入檔案 store 前新增最後一次 SQL 重驗，確認 row 仍為原隔離狀態、
時間相同，且當下沒有 reference／upload；已改變或已退休就跳過這輪刪檔。
SQL 退休仍沿用前批的 conditional DELETE 與真正退休計數。未改 schema、
檔案保護、quota、預設 grace 或 staged lifetime。

為穩定觀測原刪檔入口，正式 red 只增加 beforeGarbageCollectionFileDelete
enum case 與 callback，尚未加 SQL 重驗；其餘產品來源完全等於 parent。
一 method／六 cases 共 13 issues（0.140 秒），terminal exit 1。五種新工作
情境的隔離副本均被舊 GC 刪除，新 reference 的 restore 捕捉到 missing，
原 bytes 無法讀取；新隔離在 grace 前已無 bytes，退休 row 的孤兒檔也無法
再採納。未出現新工作的正常回收控制通過。

Fixture 使用隔離 CAS 與真實 SQLite，先在新觀測點暫停 GC，再透過正常
stage／abort／addReference 建立新工作。Reference case 另用既有
afterCommitDatabase barrier，確保 SQL 引用已提交但檔案尚待 restore，
而且這時 active bytes 不存在。GC 決定後才釋放新引用完成還原，驗證原
bytes。Pending 透過既有 afterAbortDatabase 失敗建立可重播的檔案工作；
沒有直接寫入期望的最後狀態，同步等待仍為原 10 秒。

六 cases 是正常回收、新 upload、新 reference、新 pending、新完成隔離
與 index 已退休。檢查精確 token、row state／時間、兩個檔案 namespace、
正常 commit／restore 與後續 grace。新工作在第 62 秒到達，第 121 秒仍
保留、第 123 秒才回收；退休 row 的 bytes 由正常 reconcile 重新採納。

原測試不改的 targeted green 六 cases 全過（0.099 秒），terminal exit 0、
零 issues。766 份來源差異只有 AttachmentLifecycle.swift 與
AttachmentReferenceRepository.swift，測試與等待期限均未修改；產品與測試
自此保持凍結。

## 回歸與建置

Focused 兩 runners／127 methods／九 suites 全過，terminal exit 0、零 issues。
底層 44 methods／兩 suites（1.008 秒）、App 83 methods／七 suites
（44.569 秒），涵蓋完整 lifecycle／quota、writer、composer、初始輸入、
原生卡片、刪除／root reload 與啟動恢復，保存 84 PNG／hashes。
Targeted 與 focused 的 766 份來源完全相同。

本批按影響範圍跑完整 attachment lifecycle／quota 與相關 App 回歸，未
重跑跨功能全套測試，不以歷史完整回歸算成本批結果。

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

證據位於 `.build/validation/attachment-gc-predelete-` 前綴，render 使用
`AttachmentGCPredeleteFocusedV1`。七份固定 manifests 共 **1271 筆 SHA-256
entries** 核對，包含 766 份來源、red／green／focused 日誌與結束碼、84
PNG、三份 bundle 與執行解析器。來源差異另證明 red 產品只增加刪檔前的
觀測 callback，原 red 測試不改即轉 green；清單不以跨批次 glob 或
manifest 自身建立循環雜湊。

## 邊界

這是刪檔前的最後快照重驗。SQL SELECT 與 AttachmentStore.deleteQuarantined
之間仍有 await；檢查後才出現的新持有者、相同時間值的不同 transition、
stage 寫檔到 token 登錄與跨 process 的共同交易仍有邊界。未建立檔案／
SQL 共同鎖或完整 generation，未宣稱所有 GC 競態已解決。

未 launch／重啟使用者 App 或 Xcode、改真實帳號／聊天、push 或發版。
真人 UI／VoiceOver、macOS 14 實機、外部帳號／公證仍待；48 項維持 42
歷史 complete、五 partial、一不適用，整體仍為 partial。
