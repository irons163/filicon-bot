# 聊天刪除的持久意圖與重啟恢復（2026-10-15）

## 問題與修正

基線 `e22ee4d` 的 deletion intent／failure 只存在 AppModel。SQL、quota 或
附件清理失敗後重新建立模型，原 Retry 入口遺失；SQL 尚未刪除的聊天重新
顯示，SQL 已刪除則無法繼續附件／配額清理。

聊天 SQLite 升級至 schema 19，新增獨立 pending_conversation_deletions 表。
原 UUID／標題／完整 binding 在 projection／SQL 刪除前先入庫，同份 context
可重試，不同 context 拒絕；沒有 cascading foreign key。直到 quota removal、
附件清理與 pending file transitions 完成後才移除意圖；移除失敗仍保留 Retry。
意圖寫入失敗時，不開始 projection／聊天／quota／附件刪除。

bootstrap 與 root retry 先載入意圖並恢復 writer 的退休防護，再開啟 workspace。
待刪 UUID 持續排除於既有載入／搜尋入口，側欄恢復原標題與 Retry；沒有新增
自動重試。journal 無法驗證時，停止開啟 workspace，保留原資料。恢復時若
quota ledger 缺少紀錄，可從仍存在的 canonical row 重建 charge；storage deletion
成功後立即停用此 seed，即使 quota 之後回報錯誤，舊 scan 也不重建 target。

可恢復的資料庫損壞會保留有效 pending rows 及原 requested_at。schema 18
仍依已知 columns 處理；不因新增 table 而丟掉有效舊 history。意圖 payload／
schema 不可信則 fail closed。附件 replay 只完成已索引的 quarantine_pending，
不採納其他檔案；最後 DB 更新同時檢查 references／uploads，必要時恢復 bytes。

## 重現與測試

真正 AppModel red 一 method／六 cases：SQL／quota／附件錯誤 × bound／
unbound，產品來源相對基線不變，terminal exit 1、八 issues（0.322 秒）。
新模型讀同一 root 時沒有 failure row，SQL 前失敗還會重現原聊天。
只改七份產品來源的 initial green：同份原測試六 cases 全通過（0.451 秒），
沒有修改測試來源或比對。

新增合計 12 methods／57 cases：

- 原生重啟六 cases；意圖 INSERT／completion DELETE 故障四 cases；
  bound projection 失敗含保留 peer／最後聊天兩 cases；遺失 quota ledger 兩 cases。
- 附件 index 已移除／file move 後故障三 cases，含共享 blob。新模型 retry 後
  原 bytes 真正 quarantine 或保留 shared active；peer 完整 history、其共享 bytes
  與未索引 legacy attachment bytes 不變。
- writer seed／stale scan 兩 cases，含 remove 已落盤後回報錯誤；原 retired
  UUID 持續拒絕保存、peer charge 不變、零 reservations。
- SQLite 四 methods／七 cases：獨立 journal／冪等與 context conflict、schema
  18 migration、INSERT／completion 故障、有效損壞 salvage／無效意圖拒絕。
  另一個唯讀 sqlite3 程序亦讀到相同原意圖，沒有啟動實際 Filicon App。
- quarantine authority 一 method／三 cases，檢查有 reference／upload 時不改
  為 quarantined。冷啟動實際 FiliconSidebar 一 method／28 cases：七語 ×
  224／260 寬 × 明暗，OCR 均確認原 RESTART RETRY TARGET；保存 28 PNG。
  八張涵蓋七語代表已目視：錯誤正常換行、原標題兩行可見、Retry 正常顯示。

focused v1 的 SQLite 七 cases 出現八個 Date round-trip 精度 issues，另 16 個
App／writer cases 通過。只改 fixtures 為固定時間、完整比對不變，core v2
四 methods／七 cases 全通過（0.101 秒）。附件 v1 三 cases 通過（0.244 秒）；
focused v3 terminal exit 0：全部 12 methods／三 suites／57 cases 通過。

相關 v1／v2 各有同一個既有 quarantine generations issue，分別停在 schema
version／pending table 讀取。該 fixture 覆寫主檔為非 SQLite bytes，仍保留舊
WAL；前置 journal 讀取不能據此猜測意圖。現在先確認主檔 header，可信資料庫
才驗證並保存 journal，其他情況沿用原 quarantine 政策；原既有測試與比對不變。
兩份失敗日誌保留，定向 recovery 兩 methods／三 cases 通過（0.062 秒），
最後相關 v3 terminal exit 0：128 methods／19 suites 全通過。

## 完整驗收與證據

完整 v1 的 core runner 已跑完 1110 methods／122 suites，兩個既有遷移測試
各有一個 schema 比對 issue：actual 19、舊 expected 18。未讀狀態及完整
歷史比對通過；確認後停止本輪，terminal exit 143，沒有宣稱完整 run 通過。
保留原日誌與停止前逐份核對的 765 份來源。只更新兩處 schema 預期為目前
supported version，產品來源與歷史／未讀比對不變；新增 migration case 仍明確
要求 schema 19。external／journal migration 八 methods／一 suite（0.188 秒）及
unread 28 methods／一 suite（0.501 秒）通過。初版 filter 未選中 unread suite，
因此另用正確 ConversationUnreadTests filter 完整驗證，沒有把八 methods 當作
已涵蓋未讀檢查。完整 v1 的 808 份 partial PNG 亦保存。

無 filter、明確 --no-parallel 的完整 v2 terminal exit 0：2395 Swift Testing
methods／271 suites，另 135 XCTest 通過；各 17 runners。兩個外部 live
methods 未啟用；App target 為 939 methods／108 suites、663.687 秒。
保存 2361 份 full render PNG 與 hashes，不代表逐張人工 UI 驗收；765 份
固定來源在測試後逐份相符。

native Debug build 與正式 --xcode-debug verifier 均 terminal exit 0。四個
arm64 executables 的 minos 14.0、ad-hoc flags、126 份 regular bundle files
及 765 份來源 hashes 均核對；依既有 Debug 設定有零 hardened-runtime slices。

native Release build 與正常嚴格 verifier 均 terminal exit 0，未用
--xcode-debug。四個 executables 各有 arm64／x86_64，八 slices 的 minos
14.0、ad-hoc 與 hardened-runtime flags 均核對，保存 126 份 regular bundle
files hashes；765 份來源逐份相符。兩種 native builds 使用隔離的
SidebarReviewNativeV1 DerivedData。簽章 Runtime Version 27.0.0 是 metadata，
不代表已在 macOS 14 實機執行。

環境為 macOS 26.7／Xcode 27.0／Apple Swift 6.4。native Debug 四行、native
Release 14 行 warnings 含重複診斷：Keychain deprecated API、
AutomationIngressNormalizer 的 String?→Any 與 AppIntents metadata 略過。
standalone 六行 warnings 亦保留，沒有宣稱零警告。

standalone Release package 與內建正常嚴格 verifier 均 terminal exit 0，未用
--xcode-debug。使用事前不存在、非 symlink 的
DeletionRestartReleasePackageV1/Filicon.app，CONFIGURATION=release／
SIGN_IDENTITY=-／VERSION=0.1.0／BUILD_NUMBER=1，update feed／key 留空。
四個 arm64 executables 的 minos 14.0、ad-hoc 與 hardened-runtime flags 均核對，
保存 124 份 regular bundle files hashes；765 份來源逐份相符。Runtime Version
14.0.0 亦僅為 metadata。app／XPC entitlements、deep strict codesign、KaTeX
0.16.45／20 fonts／MIT、Mermaid 11.16.0／72 notices／MIT 均通過，沒有執行
script 印出的 smoke launch。

三份 bundle 七語各 1822 keys、零缺漏，每個解析後的鍵與值均等於原來源。
額外 catalog 檢查的兩個初版 assertion 失敗留證：原 `"" = ""` 是正常項目，
native Xcode 輸出是 UTF-16、來源／standalone 是 UTF-8。只允許既有空鍵空值，
其他鍵不得空值；改核對完整 decoded catalogs，未改產品、翻譯或 bundle。

忽略的 .build/validation/deletion-restart-* 保存原 red／initial green、全部
focused／related／recovery／migration／full、765 份來源、三份 build／verify
及 render／bundle hashes，所有失敗與完整 v1 的中止紀錄保留。
固定 focused／failure 63 份清單為 deletion-restart-focused-evidence.sha256，
完整回歸固定六份為 deletion-restart-full-evidence.sha256，本批固定 33 份總清單
為 deletion-restart-evidence.sha256。提交前逐份核對目前來源、2361 張 full PNG、
28 張 focused PNG、三輪相關各 91 張 PNG、808 張中止 run 的 partial PNG、
三份 bundle、固定證據及 staged diff check；提交後再次核對。

## 邊界

恢復驗證使用新 AppModel、獨立 repository／唯讀程序與隔離 fixtures，未 launch
或強制終止實際 App，也不當作斷電 durability、任意跨程序寫入或跨 store 原子
交易保證。首次意圖未成功入庫便停止刪除，不保證該未入庫請求在重啟後存在。
不可恢復的資料庫損壞仍依 quarantine／人工恢復政策，不猜測刪除 authority。
未保存的最後聊天替代草稿跨重啟、其餘 metadata／message cache、nested
operations、跨 repository ownership、quota fallback、其他 ledger operations、
最低 macOS 14 runtime、外部帳號、Developer ID／公證與完整真人 UI／VoiceOver
仍待。quota schema／file protection 未改；整體 partial／48 分類不變。
未 push／launch／重啟使用者 App／Xcode 或修改真實資料。
