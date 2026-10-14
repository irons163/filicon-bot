# 配額刪除落盤失敗與重試（2026-10-14）

## 問題與修正

基線 `fc4fa95` 的 StorageQuotaLedger.remove 在寫檔前移除記憶體 record。
暫存檔寫入後、atomic rename 前若回報錯誤，磁碟仍保留原 record，記憶體卻已
釋放其 charge 並前進 ledger generation。相同 actor 的重試因 record 不存在而
直接返回；其他 reservation 也可能使用並未成功回收的容量。

remove 現在先保存原 State；persist 的 rename 前錯誤會恢復原 record、charge、
ledger generation 與其餘 state，再回報原錯誤。成功 rename 後保留已落盤的新
狀態；新增 afterRemovePersist 故障注入點，核對成功落盤但呼叫端收到錯誤時的
重試。已刪除 record 的再次 remove 不寫檔或前進 generation。
CAS 共享內容仍由其他 references 持續計費，reservation／completed receipts
保留；沒有改 quota schema、預設上限、file protection 或原生退休 UUID 的防護。

## 重現與聚焦驗證

新增 core 三 methods／十 cases、writer 一 method／兩 cases。
Core 使用真正 quota JSON、固定時鐘、獨立 temporary roots；writer 使用真正
AppQuotaWriter、ConversationStore／SQLite 與重開 ledger，沒有 launch App 或
讀寫使用者資料／帳號。

- rename 前失敗六 cases：unique／shared content × 無 generation guard／matching／
  stale guard。四個實際落盤錯誤保留完整 usage、target／peer、pending token 與
  原 JSON bytes；重試更新真正磁碟，ledger generation 只前進一次。
  stale guard 兩個對照在落盤前拒絕，不觸發 fault，也不改任何 usage／bytes。
  移除最後 shared reference 後才回收其 charge；未完成 reservation 仍保留。
- 容量兩 cases：有／無既有 pending reservation。移除失敗後，不得利用目標
  的 charge 接受超額 reservation；預期 projected 21／limit 20 仍拒絕。
- 成功落盤後回報錯誤兩 cases：unique／shared content。記憶體與重開 JSON
  都已刪除 target；peer、pending token 與 completed receipt replay 保留。
  再次帶 expected generation 重試不寫檔、不再觸發 post-persist fault 或重建 target。
- writer 兩 cases：SQLite delete 已成功，quota 在 rename 前／成功落盤後回報
  錯誤。呼叫端保留原錯誤，memory／disk charge 與 generation 一致；peer
  完整 conversation／transcript replica 不變。舊 UUID 的新保存持續拒絕，
  retry 完成刪除後只回收一次；fresh UUID 真正保存為 generation 1。

正式 red v2：產品來源仍為 `fc4fa95`，terminal exit 1，兩 methods／八 cases
共 36 issues；六個實際 fault cases 失敗，兩個 stale 對照沒有 issue（0.028 秒）。
只改 StorageQuota.swift 的 initial green terminal exit 0，相同測試來源的八 cases
全數通過（0.029 秒）；red／green source diff 核對僅此一份產品檔案。
red v1 的 async expression 編譯錯誤另留證，沒有當作產品重現。

補齊 post-persist 與 writer 後，focused v1 terminal exit 0：core 13 methods／
一 suite，App 16 methods／三 suites，共 29／四。該命令的三個舊 filter 名稱未
匹配其他 suites，並未宣稱其通過；另以正確名稱執行 related v1，25 methods／
五 suites 全數通過。合計 54 methods／九 suites，涵蓋完整 writer 13 methods／
51 cases、AppModel 刪除／quota UUID、startup recovery、bound conversation
建立、workspace navigation、agent avatar quota 與實體 avatar inventory。

## 完整驗收與證據

無 filter、明確 --no-parallel 的完整回歸 terminal exit 0：
2367 Swift Testing methods／271 suites，另 135 XCTest 通過。
兩個 FILICON_CODEX_LIVE_TEST opt-in methods 未啟用；App target
917 methods／108 suites 為 735.985 秒。保留 2277 份 render PNG 與 hashes，
不代表逐張人工 UI 驗收；765 份 source files 在完整測試後逐份相符。

native Debug build 與正式 --xcode-debug verifier 均 terminal exit 0，
四個 arm64 executables 的 minos 14.0／ad-hoc 簽章與 126 份 regular bundle files
已核對。補充 artifact script v1 誤套 Release 的 hardened-runtime 規則，讀到
Debug flags 0x2 後 exit 1；依正式 Debug 政策分開核對後 v2 exit 0，產品未修改。
Debug 的 hardened-runtime slices 為 0；Release 仍要求全部 slices 有 runtime
旗標，不以此 Debug 結果證明 Release。

native Release build 與正常嚴格 verifier 均 terminal exit 0，未用 --xcode-debug。
四個 executables 各含 arm64／x86_64，八 slices 的 minos 14.0、ad-hoc 與
hardened-runtime 數值旗標均核對；保存 126 份 regular bundle files 的 hashes。
兩種 native builds 重用隔離 SidebarReviewNativeV1 DerivedData，來源逐份相符。

standalone Release package 與內建正常嚴格 verifier 均 terminal exit 0。
使用事前不存在、非 symlink 的 QuotaRemovalReleasePackageV1/Filicon.app，
CONFIGURATION=release／SIGN_IDENTITY=-／VERSION=0.1.0／BUILD_NUMBER=1，
update feed／key 留空。四個 arm64 executables 的 minos 14.0、ad-hoc 與
hardened-runtime 旗標均核對，保存 124 份 regular bundle files 的 hashes。
七種語言各 1821 keys、零 missing；app／XPC entitlements、deep strict codesign、
KaTeX 0.16.45／20 fonts／MIT、Mermaid 11.16.0／72 component notices／MIT 均通過。
native Release 的簽章 Runtime Version 27.0.0、standalone 14.0.0 都是 metadata，
沒有在 macOS 14 實機執行或 launch 產物。

環境為 macOS 26.7／Xcode 27.0／Apple Swift 6.4。Release 日誌保留既有
Keychain deprecated API、AutomationIngressNormalizer 的 String?→Any 與
AppIntents metadata 略過警告，沒有宣稱零警告。

忽略的 .build/validation/quota-remove-failure-* 保存正式 red／initial green／
focused／related／full 與三份 build／verify 日誌、765 份 sources、render／bundle
hashes。red v1 編譯失敗及 Debug 補充腳本初版錯誤均另留證；沒有混作產品成功。
focused 固定 20 份證據保存在 quota-remove-failure-focused-evidence.sha256；
補入從原日誌核對的 writer 13／51 計數後，只有 focused result 摘要變更並重算
相同 20 份清單，理由與原 manifest hash 留在 focused-evidence-refresh.log。
完整回歸固定六份證據為 quota-remove-failure-full-evidence.sha256，
本批總清單為 quota-remove-failure-evidence.sha256。提交前逐份核對來源、
render／三份 bundle、固定證據與 staged diff check。

## 邊界

本批處理 remove 的 rename 前失敗與已落盤後回報錯誤；沒有改 reserve／commit／
release／reconcile 各自的其他落盤錯誤語意。AppModel 使用者介面的刪除錯誤與
retry UX、quota writer 不可用的 fallback、retire 與 reconcile 重疊、同筆巢狀
operations、跨程序／repository ownership、相同 UUID 重新建立仍保留。
最低 macOS 14 runtime、外部帳號、Developer ID／公證及人工 UI／VoiceOver
仍待，整體 partial／48 分類不變。未 push／launch／重啟使用者 App／Xcode 或改真實資料。
