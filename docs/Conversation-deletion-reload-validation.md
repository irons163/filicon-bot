# 刪除中的聊天與重新載入、分頁及搜尋（2026-10-14）

## 問題與修正

基線 `917188f` 已保留刪除失敗的 Retry 入口，但 SQLite delete 失敗時，原 row
仍存在。root reload／後續分頁會再次把它放回 AppModel；已捕捉的 route／搜尋
結果也能重新開啟它。最後聊天刪除後建立的替代聊天尚未保存，root reload 則
會丟掉替代 metadata，留下沒有 selectedConversation 的 selection 與草稿。

AppModel 的首批載入、root retry、分頁、navigation restoration 與搜尋入口現在
排除目前已退休的 UUID。刪除同時移除三種已顯示的搜尋結果並排程新查詢；
新查詢完成後再依目前退休集合過濾。訊息／附件搜尋的 async destination 在
資料讀取前後檢查退休狀態，取消舊入口，不發布跳轉或預覽。

最後聊天的替代 UUID 另保留到真正 native persistence 成功；metadata refresh
保留它與原草稿，保存後解除保留，後續可接收 canonical metadata 更新。
SQLite／quota inventory 仍包含尚未成功刪除的 row／charge，沒有把 UI 隱藏
當作釋放空間，也沒有改動既有 writer retirement／晚到保存拒絕。

## 重現與測試

新增四 methods／16 cases，使用隔離 .build fixtures、真正 AppModel、SQLite
DELETE triggers、quota JSON、共享 CAS PNG 及本機 FakeProvider。

- root reload 四 cases：visible／hidden × 保留 peer／最後聊天。dismiss 錯誤後
  真正 reload，退休聊天不回來，原 failure、選取 UUID 與草稿保留；retry 成功
  後再 reload。替代聊天可保存，保存後亦可接受更新的 canonical title。
- 捕捉入口四 cases：route／conversation search × bound／unbound。舊入口不
  改 route、selection 或 navigation history，也不重新插入已退休 metadata。
- 分頁兩 cases：bound／unbound，實際 54 筆 canonical rows，先載入 50 筆，
  再載剩餘分頁。cursor 正常前進，留下 53 筆非目標且無重複；52 份 filler
  與 peer 的完整原 history 不變，只有成功 retry 後才移除 target charge。
- 搜尋六 cases：conversations／messages／files × bound／unbound。刪除前
  查詢確實找到 target 與 peer；目前結果及新查詢均只留下 peer。捕捉的舊
  message／media hits 不開啟聊天、跳轉或預覽；正常 peer message hit 仍可
  開啟並載入完整 messages。兩份真實 PNG 共用 blob，target retry 後仍有一份
  active peer reference，peer bytes 與完整 history 不變。

基線產品來源不變的 red v1 terminal exit 1：root／入口兩 methods／八 cases
共 28 issues（6.067 秒）。只改 AppModel 的 initial green terminal exit 0：同一
測試來源八 cases 通過（0.384 秒），source diff 僅 AppModel.swift。

另在 root 修正已套用、搜尋結果過濾未改時取得 search red：一 method／六
cases 共 12 issues（0.286 秒）。加入搜尋修正後，原 search test source 不變的
四 methods／16 cases 全通過（1.299 秒），source diff 同樣僅 AppModel.swift。
其後增加保存後更新 metadata 與正常 peer 開啟的對照，case 數不變。

最後相關回歸 terminal exit 0：69 methods／11 suites；完整 deletion suite 為
12 methods／63 cases。涵蓋 writer／quota、UUID identity、startup recovery、
bound conversation 建立、workspace navigation、avatar quota／inventory、
global search 與 conversation paging。保存既有 UI test 的 56 份 PNG 與 hashes，
本批沒有新增 UI layout 或 catalog key，亦沒有把 render 當成人工互動驗收。

## 完整驗收與證據

無 filter、明確 --no-parallel 的完整回歸 terminal exit 0：
2377 Swift Testing methods／271 suites，另 135 XCTest 通過；各 17 runners。
兩個 FILICON_CODEX_LIVE_TEST opt-in methods 未啟用；App target 為
927 methods／108 suites、672.643 秒。保存 2333 份 render PNG 與 hashes，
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
DeletionReloadReleasePackageV1/Filicon.app，CONFIGURATION=release／
SIGN_IDENTITY=-／VERSION=0.1.0／BUILD_NUMBER=1，update feed／key 留空。
四個 arm64 executables 的 minos 14.0、ad-hoc 與 runtime 旗標均核對，保存
124 份 regular bundle files 的 hashes；765 份來源逐份相符。簽章 Runtime Version
14.0.0 亦僅為 metadata。七語各 1822 keys、零 missing；app／XPC entitlements、
deep strict codesign、KaTeX 0.16.45／20 fonts／MIT、Mermaid 11.16.0／72 notices／
MIT 均通過，沒有執行 script 印出的 smoke launch。

忽略的 .build/validation/deletion-reload-* 保存兩組 red／green、related／full、
765 份來源、三份 build／verify 與 render／bundle hashes。固定 focused 23 份
證據為 deletion-reload-focused-evidence.sha256，完整回歸固定六份為
deletion-reload-full-evidence.sha256，本批固定 32 份總清單為
deletion-reload-evidence.sha256。提交前逐份核對目前來源、2333 張 full PNG、
56 張 related PNG、三份 bundle、固定證據及 staged diff check。

## 邊界

退休 UUID／替代 UUID／deletion intent 限目前 AppModel，沒有跨重啟 durable
deletion queue。這批涵蓋上述載入與入口；其他 metadata／message cache
生命週期、quota writer fallback、retire／reconcile 重疊、附件 index 已刪後的
檔案移動故障／重啟 replay、同筆巢狀 operations、跨程序 ownership 與相同
UUID 重新建立仍待。file protection、quota schema 與既有 writer fencing 保留。
最低 macOS 14 runtime、外部帳號、Developer ID／公證與完整真人 UI／VoiceOver
仍待，整體 partial／48 分類不變。未 push／launch／重啟使用者 App／Xcode
或修改真實資料。
