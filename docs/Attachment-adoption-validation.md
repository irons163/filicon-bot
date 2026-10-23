# 附件 orphan 盤點與有效上傳驗收（2026-10-23）

接續 `8d196ff`。Reconcile 以 blob index 判定 unindexed，沒有排除仍有效
的 staged upload；一般隔離分支也只看訊息 reference。正常 stage 的 bytes
因此可能被盤點搬到 quarantine，原 upload token 留存，AttachmentStore.data 卻已無法讀取。
在公開設定允許 staged lifetime 長於 quarantine grace 時，後續 GC 還會
刪除仍由 upload 持有的隔離 bytes，commit 的 SQL 已完成卻無檔案可還原。

## 修正與重現

Orphan 登錄現在是單一 SQL conditional INSERT：確認當下沒有 reference／
upload，只建立不存在的 blob row；既有 index、大小與時間不再被舊盤點
覆寫。回傳是否真正採納 orphan，未採納就跳過該次舊盤點的隔離。

Unindexed 與一般隔離分支都改用既有 finishQuarantine，檔案移動後以 SQL
guard 重驗可達性，新 reference／upload 到達時還原 bytes。一般分支明確
沿用原 quarantineAt，避免重播把既有 grace deadline 延後。未改 schema、
檔案保護或預設 policy；檔案與 SQLite 仍是可重播的分開操作。

正式 red 產品來源與 parent 完全一致，使用既有 afterUnindexedBlobRecord
barrier，兩 methods／五 cases 共 26 issues（0.077 秒）、terminal exit 1。
三個 upload cases 失敗：尚未有 index 的正常 stage、已有舊隔離 index 的
同內容重 stage，以及 orphan 登錄後才到達的新 upload。原 bytes 變成
不可讀；保留訊息 reference 與真正 orphan 的兩個 controls 通過。

測試使用真實 CAS、SQLite、stage／abort／commit 與隔離 roots。回收控制
明確設定 staged lifetime 600 秒、grace 60 秒，在第 61 秒 token 仍有效；
不將這個設定下的資料刪除推論成預設 24 小時／七天的同一時序。

原測試不改的 initial green 全過（0.087 秒）、terminal exit 0、零 issues。
766 份來源差異只在兩個產品檔；產品從此保持凍結。

## 控制案例

擴充為四 methods／十一 cases：另涵蓋 orphan、upload、reference、pending、
quarantined 的 SQL 登錄與重播，確認較新的 row、byteCount、時間、確切 token
與 reference 均保留；真正新 orphan 仍能被登錄。額外檢查在第 30 秒重播
隔離後，第 61 秒仍依原 deadline 回收。

首次擴充 targeted v1 編譯失敗，因測試直接呼叫 AttachmentIndexBlob 的
internal memberwise initializer，尚未進入測試。原來源／log／exit 均保留；
只改成逐欄位比較全部公開值，產品與等待期限未改。

最後 targeted 四 methods／一 suite、十一 cases 全過（0.148 秒），terminal
exit 0、零 issues。原始 bytes、確切 upload token、canonical reference、
storage usage 與正常 commit 後的讀取均有檢查，766 份來源核對。

## 回歸與建置

Focused 兩 runners／117 methods／九 suites 全過，terminal exit 0、零 issues；
底層 34 methods／兩 suites（0.575 秒）、App 83 methods／七 suites
（48.708 秒），涵蓋完整 lifecycle／quota、writer、composer、初始輸入、
原生卡片、刪除／root reload 與啟動恢復。

Related 四 runners／441 methods／36 suites 全過，terminal exit 0、零 issues；
底層 60 methods／六 suites（1.239 秒）、App 370 methods／28 suites
（468.856 秒），另兩 runners 各九／兩 methods，保存 694 PNG／hashes。
涵蓋人工回合、背景發布、routine／workflow、歷史導覽與完整附件流程。

首次 full 留下 2364 個完成 methods、零 issues 的觀察紀錄，但 turn
結束後沒有存留程序或 terminal exit，沒有跑完全部 runners。原始截斷
日誌、766 份來源與 2333 PNG／hashes 均保留，不捏造結束碼或計為通過。
以相同來源在獨立 FullV2 render output 完整重跑，focused／related 不重跑。

最後 full v2 的 17 個 Swift Testing runners 與 17 個 XCTest runners 全部
完成：**2462 Swift Testing methods／272 suites，另 135 XCTest**，terminal
exit 0、零 issues。底層 1123 methods／122 suites（54.548 秒）、App 993
methods／109 suites（966.124 秒），新十一 cases 在完整環境亦全過。兩個
外部 live methods 未啟用，保存 2361 PNG／hashes。最後 targeted、focused、
related、full 與未完成 full v1 的 766 份來源完全相同。

在 macOS 26.7／Xcode 27.0／Swift 6.4 環境，使用同一份凍結來源，依序
重新建置原生 Debug、雙架構 Release 與獨立 ad-hoc Release package。三份
均 build／正式 verify 成功，version 0.1.0、build 1；四個執行檔簽章、
App／XPC entitlements、KaTeX／Mermaid 資源與 deep strict 驗證均通過。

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

證據位於 `.build/validation/attachment-adoption-` 前綴；正式完整 render
使用 `AttachmentAdoptionFullV2`，中斷輪次的 2333 PNG 獨立保留。九份固定
manifests 共 **6598 筆 SHA-256 entries** 核對，包含 766 份來源、各輪
日誌／結束碼／解析器／歷程、694／2361 張正式回歸 PNG、2333 張未完成
回歸 PNG，以及三份 bundle。未完成輪次沒有 exit；來源差異圖另確認
red 產品完全等於 parent、原 red 測試不改即轉 green、initial green 後
產品未再修改。清單不以跨批次 glob 或 manifest 自身建立循環雜湊。

## 邊界

本批處理 orphan 採納與 reconcile 隔離後已登錄 owner 的重驗。Stage 寫檔
到登錄 token 之間、GC 真正刪檔與跨 process 操作仍未改成共同交易，未
宣稱所有回收競態已解決。
使用獨立 DerivedData／package／render 路徑保存本批產物，未 launch 或
重啟使用者 App／Xcode、改真實帳號／聊天、push 或發版。

真人 UI／VoiceOver、macOS 14 實機、外部帳號／公證仍待；48 項維持 42
歷史 complete、五 partial、一不適用，整體仍為 partial。
