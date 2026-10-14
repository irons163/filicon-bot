# 聊天刪除回收配額與拒絕晚到保存（2026-10-14）

## 問題與修正

基線 `ba9f21e` 的原生刪除會移除 SQLite 聊天，但沒有移除 conversation 配額。
刪除也未加入同筆 AppQuotaWriter 保存佇列；已捕捉快照、正在等待的重新命名
可在刪除後重新 upsert，讓已刪除聊天及其配額復活。

AppQuotaWriter 現在提供 retire：先將 scope／key 標為 retired，再等待同筆
permit。尚未進入 operation 的保存，包括已排隊與 reserve 暫停中的保存，
會被拒絕；已進入 operation 的保存先完成原保存／配額收尾，之後才執行刪除。
刪除成功後移除 ledger record 與 generation cache，更新 AppModel 顯示的 usage。
原生刪除保留 bound projection retirement 與附件參考清理。
已刪除聊天的舊 persist 錯誤不覆寫目前 UI，刪除本身的錯誤仍回報。

Retired UUID 在此 writer 存活期間持續拒絕保存，包括呼叫前已取消的 cleanup。
新聊天使用新 UUID，可正常保存；沒有新增 ledger schema 或取消 file protection。
刪除 operation 若失敗，原 charge 保留，後續 retire 可重試。

## 實際 AppModel 重現與回歸

兩 methods／六 cases 使用真正 AppModel、落盤 quota JSON、ConversationStore／SQLite。
root 位於隔離的 .build fixtures，沒有 launch App 或讀寫真實聊天／帳號。
刪除最後聊天的 fixture 僅註冊本機 FakeProvider，不啟動外部模型服務。

- 四 cases：bound／unbound × 保留 peer／刪除最後聊天。
  只回收目標紀錄，peer 的完整輸入／完成回覆與 quota record 不變，reservations 歸零。
  usage 顯示與重開 ledger 相符。最後聊天刪除後的空白 UI 使用新 UUID；
  一次真正 rename 才保存其新歷史，generation 1，不繼承被刪除紀錄。
  重開 SQLite 後目標不存在，也無法重新訂閱其 transcript；bound projection 已 retired。
- 兩 cases：第一個 rename 在 afterReservationPersist／afterCommitPersist 暫停，
  第二個 rename 已等待，再呼叫真正 deleteConversation。
  SQL 刪除等待 active write 收尾；解除 barrier 後，舊保存不能重建聊天或配額。
  peer／其 charge 不變，零 reservations、無 UI error、沒有 barrier timeout。

修正前 red v4：建置 8.04 秒，terminal exit 1；六 cases 共 14 issues，
四個配額 cases 為 10.436 秒，兩個晚到保存 cases 為 6.467 秒。
修正後 green v1：terminal exit 0，六 cases（0.706 秒）全數通過。
Red v4 與 green v1 的測試來源完全相同，只改 AppModel／StartupCoordinator。

## 排隊、失敗與重試

另新增 writer 三 methods／六 cases，使用真正 ledger／SQLite 與保存 gate：

- active 保存成功／SQL 後 operation 失敗：刪除等待它完成，已捕捉等待者及
  之後送入的舊保存均拒絕；delete operation 執行一次。peer charge／歷史不變，
  新 UUID 的真正保存仍成功。
- 刪除 operation 在 SQL 前／SQL 後失敗：呼叫端收到原錯誤，charge 保留，
  沒有 reservation；retired UUID 的保存不會重建資料。成功 retry 後才回收 charge。
- 重複 retire／取消第二個等待者：第一份保持 permit，不提早回收，第二份依序
  執行或取消。另一聊天可在第一份暫停時保存，完成後其 generation／bytes 正確，
  messages／replica 保留；已取消 cleanup 也不能恢復舊 charge。

相關串行回歸 terminal exit 0：43 methods／七 suites。
完整 writer 12 methods／49 cases（8.880 秒）通過，含原 43 cases；
AppModel 刪除、UUID identity、bound conversation 建立、startup recovery、
workspace navigation 與 core storage quota 均通過。

## 完整驗收與證據

無 filter、明確 --no-parallel 的完整回歸 terminal exit 0：
2363 Swift Testing methods／271 suites，另 135 XCTest 通過。
兩個 FILICON_CODEX_LIVE_TEST opt-in methods 未啟用；App target
916 methods／108 suites 為 889.417 秒。
保存 2277 份 render PNG 及 hashes，不代表逐張人工 UI 驗收。
765 份來源在測試完成後逐份相符。

native Debug／Release build 與 verify 均 terminal exit 0，
重用隔離 SidebarReviewNativeV1 DerivedData。Debug verifier 使用 --xcode-debug，
Release 使用正常嚴格驗證；四個 executables、entitlements、deep strict codesign
與隨附 KaTeX／Mermaid 均通過，來源 hashes 相符。
native Release 四個 executables 各為 arm64／x86_64，八 slices 的 minos 14.0、
ad-hoc 與 hardened-runtime 數值旗標均核對。
Debug／Release 各保存 126 份 regular bundle files 的 hashes。
獨立 standalone Release package 與內建 verify 為 terminal exit 0。
使用事前不存在、非 symlink 的 QuotaDeletionReleasePackageV1/Filicon.app，
CONFIGURATION=release／SIGN_IDENTITY=-／VERSION=0.1.0／BUILD_NUMBER=1，
update feed／key 留空。四個 arm64 executables 的 minos 14.0、ad-hoc／runtime
旗標均核對，保存 124 份 regular bundle files 的 hashes。
七種語言各 1821 keys、零 missing；app／XPC entitlements、deep strict codesign、
KaTeX 0.16.45／20 fonts／MIT、Mermaid 11.16.0／72 component notices／MIT 均通過。
native 簽章 Runtime Version 27.0.0，standalone 14.0.0，皆為產物 metadata，
沒有在 macOS 14 實機執行或 launch 產物。

環境為 macOS 26.7／Xcode 27.0／Apple Swift 6.4。完整 Release 日誌保留既有
Keychain deprecated API、AutomationIngressNormalizer 的 String?→Any 及
AppIntents metadata 略過警告；沒有宣稱零警告。

忽略的 .build/validation/quota-deletion-* 保存 red／green／related 日誌與固定
765 份 sources（包含 Support／workspace）。初稿 v1 的 import／async autoclosure
編譯錯誤、v2 fixture 尚未註冊 provider／誤以為空白 replacement 立即保存的結果、
v3 錯誤 module 名稱皆保留；只有修正 fixture 後的 v4 作為產品 red 證據。
固定 focused 證據為 quota-deletion-focused-evidence.sha256，
本批完整證據為 quota-deletion-evidence.sha256。來源、render／bundle hashes、
固定證據與 staged diff check 在提交前逐一核對。

## 邊界

本批覆蓋有 AppQuotaWriter 的原生刪除與其佇列；quota writer 不可用的 fallback、
ledger.remove 落盤故障、retire 與 reconcile 重疊、同筆巢狀 operations、跨程序／
repository ownership 仍待。相同 UUID 的原生重新建立不在本批支持範圍，使用新 UUID。
未 push／launch／重啟使用者 App／Xcode 或改真實資料。最低 macOS 14 runtime、
外部帳號、Developer ID／公證及人工 UI／VoiceOver 仍待，整體 partial／48 分類不變。
