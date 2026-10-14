# 配額盤點與原生保存／刪除交錯（2026-10-14）

## 問題與修正

基線 `8551f27` 的 AppQuotaWriter.reconcile 直接以先前掃描的 records 取代
ledger，會重新計入已成功刪除的聊天，也會移除第一份 native save 的有效
reservation，讓真正 SQLite 已保存後的 quota commit 回報 missingReservation。
ledger.reconcile 在 atomic rename 前失敗時，記憶體亦提前採用新 records／
reservations／generation，與磁碟不同。

writer 現在於開始掃描前取得 revision，保留掃描開始／結束時仍 active、期間
已完成操作及 retired identities。ledger 在同一 actor transaction 內讀取受保護
identity 的實際 record 或 absence，保留失敗刪除的 charge，不重建成功刪除的
charge。其他 records 仍採用 authoritative inventory，沒有全域阻擋其他保存。
保存在取得原 per-record permit 後讀取 ledger 的 actual generation，移除舊 cache。

AppModel 的完整 inventory 掃描位於 writer 的 closure 內；canonical SQLite
讀取／編碼失敗會中止並顯示錯誤，不把缺漏當作 authoritative 空清單。ledger
reconcile 在 rename 前失敗回復完整原 State；rename 成功後回報錯誤則保留
已落盤結果，後續盤點可正常重試。沒有改 quota schema、file protection 或
原 retired UUID 的晚到保存拒絕。

## 重現與測試

產品來源不變的 writer red v2：兩 methods／四 cases 共八 issues（0.095 秒）。
包含原刪除直接成功／失敗後 retry 的兩 cases，以及真正 SQL save 完成後、
quota commit 前的 owned reservation，另有不含 active row 的正常對照。
storage red v1：一 method／兩 cases 共六 issues（0.009 秒），含真正 quota
JSON rename 前與 reconcile 已落盤後的故障；後者是原本即可通過的對照。
只改 StartupCoordinator／StorageQuota 的 initial green terminal exit 0：原三
methods／六 cases 全通過，兩份原 test source 未改。

補充測試涵蓋掃描中已完成保存／刪除／SQL 前後刪除錯誤、掃描開始時已有
active save 的成功／失敗，以及真正 AppModel canonical inventory 的讀取錯誤／
超額 row。比對 peer 完整原 history／replica、target charge／generation、再次
保存與新 inventory，以及 ledger memory／disk、原 bytes 與零 reservations。
focused v2 terminal exit 0：新增六 methods／14 cases、三 suites 全通過。
包含 writer 四 methods／10 cases、ledger 一 method／兩 cases，以及 AppModel
一 method／兩 cases。未改原六 cases 的比對；scan gates 真正等待 store 讀取
完成，期間的保存／刪除亦真正完成後才放行舊 inventory。

相關回歸 terminal exit 0：75 methods／11 suites，包含 core quota 14 methods、
App 59 methods／九 suites（20.012 秒）與實體 avatar inventory 兩 methods。
涵蓋全部 writer、刪除 retry、canonical identity、startup recovery、bound
conversation 建立、workspace navigation、avatar quota、global search 與 paging。
保存既有刪除 recovery UI 的 56 份 PNG 與 hashes，本批沒有 UI layout／catalog
變更，也沒有把 render 當作完整人工互動驗收。

初版 red v1 的 async CustomDump autoclosure 編譯失敗與 focused v1 的兩個
throwing short-circuit #expect 巨集編譯失敗均留證；各未執行 tests，不當作產品 red。
修正測試讀值方式，沒有放寬比對。

## 完整驗收與證據

無 filter、明確 --no-parallel 的完整回歸 terminal exit 0：
2383 Swift Testing methods／271 suites，另 135 XCTest 通過；各 17 runners。
兩個 FILICON_CODEX_LIVE_TEST opt-in methods 未啟用；App target 為
932 methods／108 suites、663.738 秒。保存 2333 份 render PNG 與 hashes，
不代表逐張人工 UI 驗收；765 份固定來源在測試後逐份相符。

native Debug build 與正式 --xcode-debug verifier 均 terminal exit 0。
四個 arm64 executables 的 minos 14.0、ad-hoc 簽章、126 份 regular bundle files
與 765 份來源 hashes 均核對。Debug 依既有設定有零 hardened-runtime slices；
Release 另用正常嚴格 verifier 並檢查 runtime 旗標。

native Release build 與正常嚴格 verifier 均 terminal exit 0，未用 --xcode-debug。
四個 executables 各有 arm64／x86_64，八 slices 的 minos 14.0、ad-hoc 與
hardened-runtime 數值旗標均核對；保存 126 份 regular bundle files 的 hashes，
765 份來源逐份相符。兩種 native builds 使用隔離 SidebarReviewNativeV1
DerivedData。Release 簽章 Runtime Version 27.0.0 是 metadata，不代表已在
macOS 14 實機執行。

環境為 macOS 26.7／Xcode 27.0／Apple Swift 6.4。native Release 的 13 行警告
含重複診斷：Keychain deprecated API、AutomationIngressNormalizer 的
String?→Any 與 AppIntents metadata 略過，沒有宣稱零警告。

standalone Release package 與內建正常嚴格 verifier 均 terminal exit 0，未用
--xcode-debug。使用事前不存在、非 symlink 的
QuotaReconcileReleasePackageV1/Filicon.app，CONFIGURATION=release／
SIGN_IDENTITY=-／VERSION=0.1.0／BUILD_NUMBER=1，update feed／key 留空。
四個 arm64 executables 的 minos 14.0、ad-hoc 與 runtime 旗標均核對，保存
124 份 regular bundle files 的 hashes；765 份來源逐份相符。簽章 Runtime Version
14.0.0 亦僅為 metadata。七語各 1822 keys、零 missing；app／XPC entitlements、
deep strict codesign、KaTeX 0.16.45／20 fonts／MIT、Mermaid 11.16.0／72 notices／
MIT 均通過，沒有執行 script 印出的 smoke launch。

忽略的 .build/validation/quota-reconcile-* 保存正式 writer／storage red、
initial green／focused／related／full、765 份來源、三份 build／verify 與
render／bundle hashes。兩份測試編譯失敗亦保留，未當作產品 red。
固定 focused 32 份證據為 quota-reconcile-focused-evidence.sha256，完整回歸
固定六份為 quota-reconcile-full-evidence.sha256，本批固定 32 份總清單為
quota-reconcile-evidence.sha256。提交前逐份核對目前來源、2333 張 full PNG、
56 張 related PNG、三份 bundle、固定證據及 staged diff check。

## 邊界

防護限同一 AppQuotaWriter 管理的保存與刪除，以及 AppModel 內取得 revision
後的完整掃描。沒有跨程序／repository ownership、nested operations 或其他
未經 writer 的直接寫入交易保證；原 retire／failure state 亦不跨 AppModel 重啟。
其他 ledger operations 的寫檔故障、跨 store 原子性、最低 macOS 14 runtime、
外部帳號、Developer ID／公證與完整真人 UI／VoiceOver 仍待，整體 partial／48
分類不變。未 push／launch／重啟使用者 App／Xcode 或修改真實資料。
