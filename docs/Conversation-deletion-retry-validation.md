# 原生聊天刪除的故障重試（2026-10-14）

## 問題與修正

基線 `2559a12` 已修正 ledger.remove 的寫檔失敗，但原生 deleteConversation
仍先移除 UI，再嘗試退休 bound projection／刪除 SQLite／回收 quota／清理附件。
失敗後只顯示一般錯誤，沒有可持續操作的重試入口；再次以相同 ID 呼叫刪除，
也因原聊天已不在 conversations 而遺失 binding。若 quota 已落盤刪除後才回報
錯誤，quotaUsage 留在舊值；重試成功後原錯誤仍未清除。

AppModel 現在保存每份 deletion intent 的原 ID、標題與 binding。失敗後發布
可重試狀態；retry 使用原 intent，在原 writer permit 下依序完成 projection retirement、
SQLite delete 與 quota removal，之後清理附件參考，不重新執行畫面移除、
最後聊天替代建立或草稿載入。每個 ID 同時最多一個 attempt，重複點擊忽略。
成功／失敗都讀取 ledger 的實際 usage；完成後移除自己的 intent／failure。

一般錯誤 alert 保留。dismiss 後，側欄 Direct Chats 下仍保留失敗聊天的標題與
Retry 按鈕；retry 中顯示本地化 Retrying，按鈕停用並帶原標題的 accessibility
label／ID。刪除失敗說明新增七語 catalog key；側欄呈現一般失敗文字，
error alert 與 help 保留原診斷訊息。
errorMessage 的每次其他 assignment 都撤銷 deletion error ownership；retry 只
清除自己的錯誤，不會因相同文字而清除另一份錯誤。

## 正式重現與原測試不變的 green

新增真正 AppModel 的兩 methods／六 cases，使用隔離 .build fixtures、實際
SQLite／quota JSON 與本機 FakeProvider；未 launch App 或使用真實帳號／聊天。

- 四 cases：rename 前／remove 已落盤後的 quota 錯誤 × bound／unbound。
  比較畫面 usage 與重開 ledger，重試後目標與 charge 消失，peer 的完整原輸入、
  完成回覆及 charge 不變，無 reservations，成功只清除自己的錯誤。
- 兩 cases：以同名 directory 阻止真正 agent-conversations.json atomic write，
  含保留 peer／最後聊天。首輪不刪 SQL；修復隔離 fixture 後重試仍退休原 bound
  projection，再刪 SQL。最後聊天的空白替代 UUID 不因 retry 而再次更換。

產品來源未改的 red v1 terminal exit 1：六 cases 共 10 issues（17.036 秒）。
只改 AppModel 的 initial green terminal exit 0：同一份測試來源六 cases 通過
（0.225 秒）；source diff 核對僅 AppModel.swift。

## 其他故障、重複操作與實際側欄

另新增三 methods／七 cases，使用真實 SQLite triggers、CAS bytes 與 barrier：

- conversation DELETE／attachment reference DELETE 故障 × bound／unbound。
  保留可重試 row；SQL 前錯誤不刪原 history 或回收 charge，附件索引錯誤則
  保留 reference。dismiss alert 後仍可 retry；移除隔離 trigger 後完成刪除、
  原 peer／transcript replica 不變，附件 reference 歸零且檔案真正移到 quarantine。
  quarantine bytes 保留合法配額，沒有當作已釋放的實體空間。
- retry 暫停在真正 quota rename 前：重複 retry／delete／未知 ID 不多開 attempt，
  row 維持 retrying。兩 cases 確認自己的 error 清除、同文 unrelated error 保留。
- 兩個 SQL 刪除失敗各有自己的 recovery row；逐一 retry 只刪自己的 target，
  另一份 history 保留直到其 retry，唯一空白替代 UUID 不變。

focused v1 terminal exit 0：七 methods／19 cases（1.109 秒），含原六 cases。
實際 FiliconSidebar 再新增一 method／28 cases：七語 × 224／260 寬 × 明暗，
每 case 真正形成失敗、dismiss alert，再以 quota barrier 形成 retrying。
UI v2 terminal exit 0（5.969 秒）；56 份 PNG 的 OCR 均確認原 target title 可見，
retry 後 recovery 消失且無 barrier timeout。八份七語代表畫面已目視：錯誤文字
正常換行、長標題兩行截斷、Retry／停用的 Retrying 可見。這不是完整人工互動／
VoiceOver 驗收。UI v1 把 await 放進同步 render helper 的編譯失敗另留證，無 tests。

最後相關回歸 terminal exit 0：60 methods／九 suites，涵蓋完整 deletion 八
methods／47 cases、writer／quota、UUID identity、bound conversation 建立、
startup recovery、workspace navigation 及 avatar quota／實體 inventory。
新增合計六 methods／41 cases（13 個儲存／恢復情境、28 個 UI cases）。

## 完整驗收與證據

無 filter、明確 --no-parallel 的完整回歸 terminal exit 0：
2373 Swift Testing methods／271 suites，另 135 XCTest 通過。
兩個 FILICON_CODEX_LIVE_TEST opt-in methods 未啟用；App target
923 methods／108 suites 為 650.383 秒。保存 2333 份 render PNG 與 hashes，
不代表逐張人工 UI 驗收；765 份來源在測試後逐份相符。

native Debug build 與正式 --xcode-debug verifier 均 terminal exit 0，
四個 arm64 executables 的 minos 14.0／ad-hoc 簽章、126 份 regular bundle files
與 source hashes 均核對。Debug 的 hardened-runtime slices 為 0，依既有 Debug
設定驗證；Release 另用正常嚴格 verifier 並要求 runtime 旗標。

native Release build 與正常嚴格 verifier 均 terminal exit 0，未用 --xcode-debug。
四個 executables 各含 arm64／x86_64，八 slices 的 minos 14.0、ad-hoc 與
hardened-runtime 數值旗標均核對；126 份 regular bundle files 的 hashes 保存。
兩種 native builds 重用隔離 SidebarReviewNativeV1 DerivedData，來源逐份相符。

standalone Release package 與內建正常嚴格 verifier 均 terminal exit 0。
使用事前不存在、非 symlink 的 DeletionRetryReleasePackageV1/Filicon.app，
CONFIGURATION=release／SIGN_IDENTITY=-／VERSION=0.1.0／BUILD_NUMBER=1，
update feed／key 留空。四個 arm64 executables 的 minos 14.0、ad-hoc 與 runtime
旗標均核對，保存 124 份 regular bundle files 的 hashes。
七語各 1822 keys、零 missing；app／XPC entitlements、deep strict codesign、
KaTeX 0.16.45／20 fonts／MIT、Mermaid 11.16.0／72 notices／MIT 均通過。
native Release 的簽章 Runtime Version 27.0.0、standalone 14.0.0 皆為 metadata，
不代表已在 macOS 14 實機執行。

環境為 macOS 26.7／Xcode 27.0／Apple Swift 6.4。Release 日誌保留既有
Keychain deprecated API、AutomationIngressNormalizer 的 String?→Any 與
AppIntents metadata 略過警告，沒有宣稱零警告。

忽略的 .build/validation/deletion-retry-* 保存正式 red／initial green／focused／
UI／related／full、765 份 sources、三份 build／verify、render／bundle hashes。
固定 focused 27 份證據為 deletion-retry-focused-evidence.sha256，完整回歸固定
六份為 deletion-retry-full-evidence.sha256，本批總清單為 deletion-retry-evidence.sha256。
UI v1 編譯失敗留在清單，沒有作為產品 red；八張目視樣本另記於
ui-visual-review.log。提交前逐份核對來源、2333 張 full PNG、56 張 UI PNG、
三份 bundle 與固定證據及 staged diff check。

## 邊界

刪除 intent／failure row 存在於目前 AppModel，沒有新增跨重啟 durable deletion
queue。本批 attachment fault 是 reference DELETE 前；index 已刪後的檔案移動
故障／重啟 replay 沿用既有 lifecycle reconciliation，沒有新增該故障矩陣。
quota writer 不可用的 fallback、retire／reconcile 重疊、其他 reload routes 與
pending deletion 互動、同筆巢狀 operations、跨程序／repository ownership、
相同 UUID 重新建立仍保留。沒有改 quota schema、file protection 或原生 retired
UUID 拒絕晚到保存的防護。最低 macOS 14 runtime、外部帳號、Developer ID／公證
與完整真人 UI／VoiceOver 仍待，整體 partial／48 分類不變。未 push／launch／重啟使用者 App／Xcode 或改真實資料。
