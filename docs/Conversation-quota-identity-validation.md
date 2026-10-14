# 聊天盤點與保存使用同一配額鍵值（2026-10-14）

## 問題與修正

基線 `0714325` 的 AppModel.reconcileQuota 將聊天 UUID 轉為小寫，
原生保存入口則使用 Foundation 的 UUID.uuidString。
StorageQuotaRecord 的 scope／key 區分大小寫；UUID 含 A–F 時，
啟動盤點與後續保存會各占一筆配額，保存 generation 也從另一筆紀錄開始。

盤點現在直接使用 UUID.uuidString，與既有保存入口一致。
既有小寫紀錄由下一次 authoritative inventory 取代；沒有新增 ledger schema
或對其他 scope／檔案路徑套用大小寫轉換。

## 真正 AppModel 回歸

新增 ConversationQuotaIdentityAppTests 一 method／四 cases：
含字母／純數字 UUID × 沒有舊紀錄／預先保存小寫 generation 5 紀錄。
使用隔離的 applicationSupportRoot、真正 AppModel、ConversationStore／SQLite
與落盤 quota JSON；未 launch App 或存取真實使用者資料。

- 呼叫真正 reconcileQuota 後，每個聊天恰有一筆 canonical 配額，generation 1，
  不保留小寫 alias，reservations 為零。
- 連續兩次 renameConversation 的真正保存依序為 generation 2／3，
  byteCount 與完整保存 payload 相符；另一聊天及其配額紀錄完全不變。
- 再盤點後使用 inventory 的 generation 1，下一次保存為 2。
  這是既有盤點重建語義，沒有宣稱 generation 跨盤點永遠單調遞增。
- 重開 SQLite／transcript replica 後，原人類輸入、完整完成回覆及 approved review
  均完整保留；另一聊天不變，沒有 AppModel error。

修正前 red：terminal exit 1，含字母的兩 cases 共記錄 36 issues，
純數字兩 cases 沒有 issue。盤點後可觀察到錯誤的小寫鍵值，
首次保存後兩個聊天共有三筆配額。

修正後相關回歸：terminal exit 0，20 methods／三 suites 全數通過。
新四 cases 為 0.252 秒，完整 AppQuotaWriter 九 methods／43 cases 為 7.860 秒，
另包含 core storage quota 十 methods。

## 完整回歸與產物

修正前 `0714325` 的無 filter、明確 --no-parallel 回歸為 terminal exit 1：
2357 Swift Testing methods／269 suites，另 135 XCTest 全數通過；
唯一 issue 為 LocalGalleryFormatsAppTests 的 en／620／avif 像素比較。
該套件在完全相同來源下單獨重跑，四 methods／70 cases（1.197 秒）terminal exit 0。
完整失敗沒有被重跑結果覆寫或標成通過，原因仍未確定。

修正後無 filter、明確 --no-parallel 完整回歸為 terminal exit 0：
2358 Swift Testing methods／270 suites，另 135 XCTest 通過。
兩個 FILICON_CODEX_LIVE_TEST opt-in methods 未啟用；App target 的
911 methods／107 suites 為 645.733 秒，包含未修改的完整 AVIF 比較。
保存 2277 份 render PNG 及 hashes；這個數量不代表逐張人工 UI 驗收。

native Debug／Release build 及各自 verify 均 terminal exit 0。
Debug verifier 使用既有 --xcode-debug 例外；Release 使用正常嚴格檢查。
兩者重用隔離的 SidebarReviewNativeV1 DerivedData，沒有開啟使用者 App／Xcode。

standalone Release package 使用事前不存在、非 symlink 的
ConversationQuotaIdentityReleasePackageV1/Filicon.app，SIGN_IDENTITY=-，
VERSION=0.1.0／BUILD_NUMBER=1，update feed／key 留空。
package script 及內建 verify 為 terminal exit 0；四個 executables、app／XPC
entitlements、deep strict codesign、KaTeX 0.16.45／20 fonts／MIT、
Mermaid 11.16.0／72 component notices／MIT 均通過。
七種語言各 1821 keys、零 missing。

native Release 四個 executables 各含 arm64／x86_64，standalone 各為 arm64；
全部 12 slices 的 Mach-O minos 為 14.0，ad-hoc signature 與 hardened-runtime
數值旗標皆核對。原生簽章 Runtime Version 為 27.0.0，standalone 為 14.0.0；
這些是產物 metadata，沒有實際在 macOS 14 執行。
native Debug／Release 各 126 份 regular bundle files，standalone 124 份，
均保存逐檔 hashes。

完整 native Release 日誌保留既有 Keychain deprecated API、
AutomationIngressNormalizer 的 String?→Any，以及未依賴 AppIntents 的 metadata
略過警告；本批沒有宣稱零警告。

## 證據與邊界

忽略的 `.build/validation/` 保留固定來源、日誌與證據 hashes：
`current-full-0714325-*`、`conversation-quota-identity-red-*`、
`conversation-quota-identity-related-*`、`conversation-quota-identity-full-*`、
`conversation-quota-identity-native-*`、`conversation-quota-identity-package-*`。
Red 及修正後來源各固定 753 份檔案，相關／完整測試完成後逐份相符；
red 與 green 唯一來源差異為 AppModel.swift，測試沒有修改。
native／package 另固定含 Support／workspace 的 764 份來源，
環境為 macOS 26.7／Xcode 27.0／Apple Swift 6.4，arm64。

暫存的 slice metadata 檢查首次以字串 `(runtime)` 比對，無法匹配實際
`(adhoc,runtime)` 而回報 AssertionError；原失敗及改用數值旗標的 v2 結果均保留。
v2 對 12 slices 通過，沒有改產品／測試或重建產物。
固定證據清單為 conversation-quota-identity-evidence.sha256，
來源／產物／證據與 staged diff check 在提交前逐一核對。

本批只修正聊天鍵值一致性；同筆巢狀 writes、保存與 reconcile 重疊、
跨程序 ownership 等原有未覆蓋邊界不變。未 push、launch、重啟使用者 App／Xcode
或改真實資料，保留 file protection。Developer ID／公證、外部帳號、
最低 macOS 14 runtime 與完整人工 UI／VoiceOver 仍待，整體 partial／48 分類不變。
