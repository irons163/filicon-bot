# 附件維護還原的可達性驗收（2026-10-23）

接續 `69dd126`。一般取消清理已會在 restore 後重驗 reference／upload，
但 reconcile 與 collectGarbage 的還原入口仍無條件 markActive。若最後
reference 在檔案還原的 await 期間被移除，舊維護工作會覆蓋較新的清理
結果，留下 active index／quarantined bytes，使後續 grace 回收跳過該 blob。

## 修正與原生重現

兩個維護還原入口現在都呼叫既有 markActiveIfReachable，以 SQL 原子重驗
目前 reference／upload。已不可達則交給既有 finishQuarantine 完成清理，
不以舊盤點快照覆蓋新的 owner 狀態。JSON／SQLite schema、檔案保護、quota
與 grace period 協定均未改，也沒有新增外送或發版行為。

Reconcile 原先沒有 restore 後 fault seam。正式 red 只先插入既有
afterRestoreFileMove callback，尚未改原 markActive 判斷。四 cases 是
reconcile／collectGarbage × 保留／移除最後 reference，真實 CAS 與 SQLite
reference 由控制 fixture 建立。刻意把仍有 reference 的檔案／index 放在
舊 quarantine 狀態以觸發原生 recovery，之後由另一個正常 lifecycle
removeReference 入口完成移除，不是直接模擬最終狀態。

原 red 一 method／四 cases 共八 issues（0.068 秒），terminal exit 1。
只有移除 reference 的兩 cases 失敗：index 被舊維護改回 active，檔案仍在
quarantine，grace 後回收沒有刪除該 blob。保留 reference 的兩 controls
通過；766 份來源核對，產品只差上述 fault callback。

原測試不改的 initial green 全過（0.065 秒），terminal exit 0、零 issues。
Red／green 來源只差 AttachmentLifecycle.swift 的兩個 SQL guard，產品
自此保持一致。

## 新 owner 與退休控制

擴充成兩 methods／八 cases：兩種 maintenance entry 各涵蓋保留 reference、
移除最後 reference、新 staged upload 接手，以及 index row 已退休。
完整檢查 reference count、確切 upload token、index state、兩個檔案
namespace、grace 回收與原始 bytes；新 upload 最後正常 commit 仍可讀取。
Index 已退休時不恢復舊 row，後續由 reconciliation 接管 unindexed bytes，
經原 grace period 才真正刪除。

Targeted v1 有四個 fixture issues（0.145 秒），全在 replacement upload
cases：同內容 stage 合法地重新建立 active copy，同時保留原 quarantine
copy，正式 commit 的 restore 才清掉隔離副本。原 fixture 過早要求沒有
quarantine copy。保留該輪 log／exit／來源，只調整這個暫態期待值，並新增
commit 後隔離副本必須消失的嚴格斷言；token、state 與 bytes 檢查未移除，
等待期限與產品程式未改。

最後 targeted 兩 methods／一 suite、八 cases 全過（0.154 秒），terminal
exit 0、零 issues。766 份來源核對。

## 回歸

最後 focused 兩 runners／113 methods／九 suites，terminal exit 0、零 issues。
底層 30 methods／兩 suites（0.409 秒）、App 83 methods／七 suites
（50.365 秒），包含完整 attachment lifecycle／quota、writer、初始輸入、
原生卡片、composer、刪除／root reload 與啟動恢復。

最初 related 在 turn 中斷後沒有存留的測試程序或 terminal exit，日誌尚未
完成，當時沒有 recorded issue。原始 bytes、766 份來源與 84 PNG／hashes
均保留，不推定結束碼或計為完整通過。以相同來源與獨立 render output
續跑 related，原 focused 不重跑。

最後 related 四 runners／437 methods／36 suites，terminal exit 0、零 issues。
底層 56 methods／六 suites（1.055 秒）、App 370 methods／28 suites
（444.152 秒），保存 694 PNG／hashes；涵蓋完整附件 lifecycle、quota、
人工回合、背景發布、routine／workflow 與歷史導覽。最後 targeted／focused／
related 與未完成 related v1 的 766 份來源完全相同。

首次 full 在 turn 結束後沒有存留的測試程序或 terminal exit，只有 1726
個已完成 methods，當時未記錄 issue。原始截斷日誌、766 份來源與 830 PNG／
hashes 均保留，不推定結束碼或計為完整通過；以相同來源與獨立 render
output 完整重跑。

最後 full v2 的 17 個 Swift Testing runners 與 17 個 XCTest runners 全部
完成：**2458 Swift Testing methods／272 suites，另 135 XCTest**，terminal
exit 0、零 issues。底層 1119 methods／122 suites（49.581 秒）、App 993
methods／109 suites（911.196 秒），新八 cases 在完整環境亦全過。兩個外部
live methods 未啟用，保存 2361 PNG／hashes。最後 targeted、focused、related、
full 與兩輪未完成紀錄的 766 份來源完全相同。

## 原生建置與證據

在 macOS 26.7／Xcode 27.0／Swift 6.4 環境，使用同一份凍結來源，依序
重新執行原生 Debug、雙架構 Release 與全新獨立 ad-hoc Release package。
三份均 build／正式 verify 成功，version 0.1.0、build 1，四個執行檔的
簽章、App／XPC entitlements、KaTeX／Mermaid 資源與 deep strict 驗證均通過。

| 建置 | 架構／切片 | Hardened runtime 切片 | Bundle regular files |
| --- | --- | --- | --- |
| Xcode Debug | arm64／4 | 0 | 126 |
| Xcode Release | arm64＋x86_64／8 | 8 | 126 |
| 獨立 Release package | arm64／4 | 4 | 124 |

所有切片的 minos metadata 均為 14.0，不代表已在 macOS 14 執行。三份
bundle 各七語、每語 1822 keys／values，21 組 decoded maps 完全對應來源。
Debug／Release／package 分別有 2／14／6 個 warning lines（含 compiler
重複 echo），來自既有 Optional-to-Any coercion、Keychain deprecated API
與 AppIntents metadata extraction；沒有 build error。

證據位於 `.build/validation/attachment-maintenance-` 前綴，正式完整 render
位於 `AttachmentMaintenanceFullV2`，兩次中斷的輸出各自保留。十份固定
manifests 共 **5185 筆 SHA-256 entries** 核對，包含 766 份來源、各輪
日誌／結束碼／解析器／歷程、694／2361 張正式回歸 PNG、84／830 張未完成
回歸 PNG，以及三份 bundle。未完成輪次沒有捏造 exit；來源差異圖另確認
red 的產品差異僅為既有 callback、原 red 測試不改即轉 green、initial green 後產品
未再修改。證據清單不以跨批次 glob 或 manifest 自身建立循環雜湊。

## 邊界

本批只處理維護入口的 restore 後發布 active；unindexed adoption、一般
quarantine、GC 真正刪檔等其他競態未宣稱統一。檔案移動與 SQL 仍不是共同
交易，跨 lifecycle／repository／process 的所有操作也未改成單一交易。
其他歷史 UI／Mermaid 未就緒問題未在本批宣稱定位。

只使用隔離 roots 與既有故障注入，沒有 launch／重啟／終止使用者 App 或
Xcode、改真實帳號／聊天、push 或發版。真人 UI／VoiceOver、macOS 14 實機、
外部帳號／公證仍待；48 項維持 42 歷史 complete、五 partial、一不適用，
整體仍為 partial。
