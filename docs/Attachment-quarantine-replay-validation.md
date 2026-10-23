# 附件隔離重播與回收期限驗收（2026-10-23）

接續 `f0ee609`。重複移除已不存在的引用，原本仍把已隔離的 row 改回
quarantine_pending 並寫入新的時間。另一條路徑是舊 abort／remove 的檔案
移動已完成，但 callback 較晚才發布 SQL，覆蓋另一個正常 recovery 已完成
的隔離時間。兩者都可能延後原 grace 回收。

## 修正與原生重現

RemoveReference 在同一 SQL transaction 中記錄是否真的刪除引用；若沒有
刪除、沒有其他持有者，且 row 已是 quarantined，直接保留完成狀態。
Pending 檔案工作仍能重試。MarkQuarantinedIfUnreachable 在原子 UPDATE
中保留目前 quarantined row 的既有非 NULL 時間；其餘情況才寫入
本次完成時間。既有 reference／upload 的可達性 guard 保持適用。

沒有改 schema、檔案保護、預設 grace 或 staged lifetime，也沒有把所有
隔離時間固定成第一次移除的時間。新持有者離開時的 pending transition
仍會建立新的回收期限。

正式 red 產品來源完全等於 parent，兩 methods／五 cases 共 12 issues
（0.062 秒），terminal exit 1。單一引用的重複移除，以及較晚完成的 abort／
remove 各失敗四個斷言：隔離時間被延後、第 61 秒未回收、row 與 bytes
仍存在。訊息／聊天的批次重複移除兩個 controls 通過。

Late callback fixture 使用既有 afterQuarantineFileMove barrier，由另一個
正常 lifecycle.finishPendingRemovals 完成 SQL，再把可控時鐘往前移 30 秒
並釋放舊 callback。使用隔離 CAS 與真實 SQLite；不直接寫入最後狀態，
沒有真的等待 30 秒，也沒有增加同步等待期限。

原測試不改的 initial green 全過（0.069 秒），terminal exit 0、零 issues。
766 份來源差異只有 AttachmentReferenceRepository.swift，產品自此凍結。

## 新持有者與 pending 控制

最後四 methods／八 cases 全過（0.163 秒），terminal exit 0、零 issues。
額外驗證新 reference／upload 在第 30 秒結束後，第 61 秒不能提前刪除，
第 91 秒才回收；原始 bytes、確切 upload token、reference count 與兩個
檔案 namespace 均有檢查。

另一個控制先注入 afterRemoveReferenceDatabase 失敗，確認沒有引用但 bytes
仍 active／row 為 pending；正常重試仍真正完成檔案移動，取得第 30 秒的
新期限，再依完整 grace 回收。擴充期間沒有修改產品或原 red 測試。

## 回歸與建置

Focused 兩 runners／123 methods／九 suites 全過，terminal exit 0、零 issues。
底層 40 methods／兩 suites（0.766 秒）、App 83 methods／七 suites
（66.552 秒），涵蓋完整 lifecycle／quota、writer、composer、初始輸入、
原生卡片、刪除／root reload 與啟動恢復，保存 84 PNG／hashes。
Targeted 與 focused 的 766 份來源完全相同。

本批依影響範圍跑完整 attachment lifecycle／quota 與相關 App 回歸，沒有
重跑跨功能全套測試，不將歷史完整測試結果計為本批通過。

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

證據位於 `.build/validation/attachment-quarantine-replay-` 前綴，render
使用 `AttachmentQuarantineReplayFocusedV1`。七份固定 manifests 共
**1275 筆 SHA-256 entries** 核對，包含 766 份來源、red／initial green／
targeted／focused 日誌與結束碼、84 PNG、三份 bundle 與執行解析器。
來源差異另證明 red 產品等於 parent、原 red 測試不改即轉 green、initial
green 後產品未再修改；清單不以跨批次 glob 或 manifest 自身建立循環雜湊。

## 邊界

本批處理目前已記錄為 quarantined 的期限重播。GC 判定到刪檔、stage
寫檔到 token 登錄、舊 snapshot 與新的 pending transition 交錯，以及
跨 process 的檔案／SQL 共同交易仍有邊界，未宣稱所有回收競態已解決。

未 launch／重啟使用者 App 或 Xcode、改真實帳號／聊天、push 或發版。
真人 UI／VoiceOver、macOS 14 實機、外部帳號／公證仍待；48 項維持 42
歷史 complete、五 partial、一不適用，整體仍為 partial。
