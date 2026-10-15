# 現有視窗的配額恢復驗收（2026-10-15）

接續 `b590648`。上一批在 quota authority 初始化失敗時停止原生寫入並保存
刪除意圖，但 writer 固定於初始化；修復原檔後，同一模型仍無法恢復，必須
重新建立模型。本批讓明確的配額盤點與既有「重新載入工作區」恢復現有模型。
這是隔離 fixtures 的修復流程，沒有重啟／終止實際 App、改真實資料或 push。

## 行為與保護

- writer 缺失時，共用一個 recovery task。從既有檔案重新開啟 ledger，不重設
  壞 JSON、目錄或外部 symlink；保留原 fault injector，失敗可以再次明確重試。
- candidate writer 尚未對外提供；先讀持久刪除意圖、恢復退休防護，再透過
  writer 完整盤點 canonical history、state files 與 indexed blobs。掃描期間
  新增的刪除 UUID 在發布前補入防護；ledger／writer／usage 一次發布。
- 開啟、讀 journal、盤點或落盤失敗，維持 writer 缺失，原生寫入仍被拒絕。
  單一呼叫者取消不取消共享恢復。原本正常的 writer 不替換，保留其 active
  writes、排隊 permits、revisions 與退休 identities。
- root retry 會嘗試恢復缺失的 writer；失敗仍回報既有 workspace／quota
  提示。成功只清掉此呼叫開始時持有、且期間未被替換的 quota 提示；同文字
  的其他 error assignment、後來的刪除錯誤、搜尋重建 banner 與 dismiss 皆保留。
- 寫入本身不隱式恢復。原刪除仍由使用者 Retry 完成，完成前保留持久入口，
  不自動刪除 canonical／projection／附件。

## 重現與定向驗證

產品未改的 red v1：兩 methods／八 cases／34 issues（0.515 秒）。root action
會排程非同步 retry，fixture 補上等待 root phase 後，產品仍未改的 red v2
同樣兩 methods／八 cases／34 issues（0.443 秒）；765 份來源逐份核對。
修改產品後，同份 red v2 測試不變的 initial green：兩 methods／兩 suites／
八 cases 全通過（0.612 秒），765 份來源核對。

最後新增六 methods，合計 27 cases：

- 無效 JSON／ledger directory × quota／root action，在相同模型恢復真正
  agent create／rename；原 messages、peer 完整 history、generation 2 與零
  reservations 核對。
- bound／unbound × quota／root × shared／unique blob，在相同模型恢復原
  刪除入口；peer history／charge／實體 bytes 保留，unique bytes 真正移入
  quarantine，原 projection 退休與 journal completion 核對。
- bound／unbound 的同步恢復、取消其中一個呼叫者、root retry 與 late deletion
  交錯；盤點落盤後暫停，確認 writer 未發布、真正 agent create 仍拒絕，之後
  只有一次恢復盤點。late retirement 在後續 SQL row 已刪但意圖仍 pending 時
  保留原 charge，原 Retry 才移除 charge／意圖，peer 完整內容不變。
- reconcile rename 前／落盤後失敗 × quota／root action：不發布 writer、
  真正寫入仍拒絕，再次明確重試成功；rename 前原 ledger bytes 不變。
- 相同文字 error、不同 error、搜尋重建 banner、dismiss × 恢復前／恢復中，
  核對提示 ownership，避免清掉其他操作的新狀態。
- authoritative canonical 含超過 8 MiB record 時不發布 writer，也不修改
  ledger；修復 history 後同模型恢復，真正 oversized agent 仍在 operation
  前拒絕，agents／ledger bytes 與 peer 完整 history 不變、零 reservations。

focused v1 因測試把 await 放入 CustomDump autoclosure 而編譯失敗；獨立保存
日誌與 765 份來源，沒有當作產品 red。改為先 await 取得 actual value 後再比較。
focused v2：六 methods／兩 suites／27 cases 全通過（2.140 秒），765 份來源
逐份相符。

## 相關與完整驗收

本輪將 21 個相關 suites 的完整 methods 納入回歸，263 methods 全通過，
terminal exit 0；四 runners，App 212 methods／14 suites（166.974 秒）。涵蓋
writer sequencing、canonical identity／刪除、root recovery、原生管理、圖庫、
binding、paging／search、navigation、avatar 與 attachment lifecycle 等。保存
638 PNG 與 hashes，765 份來源逐份相符。這些既有 UI renders 不當作新增的
完整人工 UI 驗收。

最後來源的無 filter、明確 --no-parallel 完整回歸 terminal exit 0：2406 Swift
Testing methods／271 suites，另 135 XCTest 通過，各 17 runners。兩個外部
live methods 未啟用；App 950 methods／108 suites（704.317 秒）。新增六
methods／27 cases 亦在完整環境通過。765 份來源逐份相符，保存 2361 PNG
及 hashes，不代表逐張人工 UI 驗收。

native Debug build 與正式 --xcode-debug verifier 均 terminal exit 0。四個
arm64 executables 的 minos 14.0、ad-hoc flags、app／XPC entitlements、deep
strict codesign、126 份 regular bundle files 與 765 份來源 hashes 均核對。
依既有 Debug 設定，零 hardened-runtime slices。隔離的 DerivedData 為
SidebarReviewNativeV1；沒有 launch App。

native Release build 與正常嚴格 verifier 均 terminal exit 0，未用 --xcode-debug。
四個 executables 各含 arm64／x86_64，八 slices 的 minos 14.0、ad-hoc 與
hardened-runtime flags 均核對；app／XPC entitlements、deep strict codesign、
126 份 regular bundle files 與 765 份來源 hashes 相符。與 Debug 使用相同
隔離 DerivedData。Native Runtime Version 27.0.0 是 metadata，不代表已在
macOS 14 實機執行。

standalone Release package 與內建正常嚴格 verifier 均 terminal exit 0，未用
--xcode-debug。使用事前不存在、非 symlink 的 QuotaInplaceReleasePackageV1/
Filicon.app，CONFIGURATION=release／SIGN_IDENTITY=-／VERSION=0.1.0／
BUILD_NUMBER=1，update feed／key 留空。四個 arm64 executables 的 minos
14.0、ad-hoc 與 hardened-runtime flags、124 份 regular bundle files 及 765
份來源 hashes 均核對；app／XPC entitlements、deep strict codesign、KaTeX
0.16.45／20 fonts／MIT、Mermaid 11.16.0／72 notices／MIT 均通過。沒有執行
script 印出的 smoke launch。standalone Runtime Version 14.0.0 亦僅為 metadata。

三份 bundle 的七語各 1822 keys／零缺漏，decoded keys／values 逐份等於來源，
包含原有空鍵空值。環境為 macOS 26.7／Xcode 27.0／Apple Swift 6.4。
native Debug 一行、native Release 13 行、standalone 六行 warnings 含重複
診斷：AppIntents metadata 略過、AutomationIngressNormalizer 的 String?→Any
與 Keychain deprecated API。完整日誌保留，沒有宣稱零警告。輔助 gate shell
另保存 Bash nounset 空陣列的失敗與修正校準，未改產品。

忽略的 .build/validation/quota-inplace-* 保存 red／initial green／focused、
相關／完整回歸、765 份來源、render／bundle hashes、build／verify 與 catalog
核對。固定 focused 證據 16 份、完整回歸五份、本批總清單 33 份，分別為
quota-inplace-focused-evidence.sha256、quota-inplace-full-evidence.sha256、
quota-inplace-evidence.sha256。提交前核對九份直接 manifests、共 4194 個
SHA-256 entries，包含目前來源、638 份 related／2361 份 full PNG、三份
bundle 與固定證據；提交後再次核對。只做本機 commit，未 push。

## 驗收邊界

quota schema、SQLite schema 19、file protection 與七語 catalog 未改。沒有
宣稱任意外部改動後自動替換健康 writer，或所有 stores 都已統一 quota；跨
store／repository／程序原子性、nested operations、未保存替代草稿跨重啟、
其餘 metadata／message cache、最低 macOS 14 實機 runtime、外部帳號、公證
及完整真人 UI／VoiceOver 等仍待。同步／取消使用隔離測試與既有 fault seam，
不代表實際 App 強制終止或斷電。整體 partial／48 分類不變。
