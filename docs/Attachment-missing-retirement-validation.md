# 附件缺檔索引退休與復原競爭（2026-10-24）

接續 `5c83ed4`，重現 reconcile 以舊的空庫存刪除後來已恢復的附件
索引，以及刪除未發生時仍增加 removedMissingRecords。既有 SQL
已保護當前 reference／upload，本批沒有將其描述成 owner 被 cascade
刪除；問題在恢復後仍無 owner 的索引、容量與新的 quarantine 期限。

## 重現與修正

先僅增加 fault observation 與測試，在缺檔候選已選出、尚未退休時
暫停，交錯恢復 active／quarantine bytes、新 upload／reference、
新一輪 stage＋abort、權限拒絕、不安全路徑及已被退休的索引。
一個 method／22 cases 回報 56 issues（0.362 秒）。

再補三種 stage 入口在檔案重驗之後、新 SQL 退休之前的交錯情境，
正式 red 共兩 methods／25 cases，回報 **71 issues**（0.755 秒）。
產品只加入兩個觀測點，原始刪除行為不變；原件、來源及 hashes 保存。

Repository 新增缺檔退休交易，使用 BEGIN IMMEDIATE：核對完整觀測
索引值及當前 reference／upload，才同步呼叫 Store 的 absence 能力。
Store 固定 root／shard descriptors，在 root 的 LOCK_SH 下檢查 active
與 quarantine；只將真正不存在視為缺檔，存取及結構錯誤向上傳遞。
關閉 root descriptor 後才回到 SQL 退休，維持 SQLite → root 取鎖順序。

新索引、期限、owner 或 upload 已存在時保留該 row；檔案恢復時保留
索引與容量。檔案檢查及退休期間不允許另一 repository 提交新持有者，
但 ingest 可先準備 bytes。Lifecycle 只在 SQL 確實刪除一個 row 後增加
removedMissingRecords，略過與已退休 row 不再被誤計。

初版交易的兩個 throwing guard 條件漏寫 try，編譯失敗原件保存，
補齊後才進入正式 green 驗證；沒有更動原 red 測試。
正式 green 的兩 methods／25 cases 全過（0.848 秒），零 issues。

## 25 個控制情境

| 控制 | Cases | 核對 |
| --- | ---: | --- |
| 同一／不同 repository × 11 個狀態 | 22 | 真缺檔才回報退休一筆；已恢復 bytes、更新期限、upload、owner 或已退休 row 均不被舊 inventory 清除或誤計 |
| Data／file／prepared stage 的不同 repository 登錄 | 3 | maintenance 在最後檔案檢查後持有 SQL 寫入交易；peer 可完成 ingest，但 upload 登錄必須等待，WAL observer 仍看到原索引與零 token |

恢復 bytes、拒絕權限與 root／leaf symlink、目錄替換的情境，均在
重開 SQLite 後核對原 row、quarantineAt 與容量；修復暫存路徑後可
新增 owner 並讀回 exact bytes，CAS 外測試目標不變。

放行退休交易後，peer 正常 stage＋abort 成新的 quarantine，其較新
期限、容量與內容保留；再以 owner 新增引用並精確讀取。原真正缺檔
控制及前批的 GC 刪檔後恢復清理仍須正常退休索引。

## 正式回歸與原生產物

FiliconTests **1161 Swift Testing methods／122 suites，加 16 XCTest**
全過（55.545 秒），terminal exit 0、零 issues，一個外部 live 方法
未啟用。相關 App
**83 methods／七 suites** 全過（47.611 秒），84 PNG／hashes；其他
App suites 未重跑。Core／App 的 766 份來源與 initial green 相同。

前兩批的權限拒絕、真正缺檔、既有持有者與內容驗證、GC 刪檔後中斷
恢復均通過。七個雙 Swift 程序情境也再次通過，14 個 worker 中
12 個正常回報、兩個預期終止，保存 125 個本批 artifacts，核對
共用 CAS／SQLite、owner、token、內容與最終容量。

Debug／雙架構 Release build／正式 verify 與獨立 ad-hoc Release
package 全過，terminal exit 0。Deep strict 簽章、entitlements、
資源、架構及七語各 1822 keys／values 的 21 組 decoded maps 均
符合來源。三份 build logs 的 warning lines 分別為 8／14／6。

| 新建 bundle | 架構／切片 | Hardened runtime 切片 | Regular files |
| --- | --- | ---: | ---: |
| Xcode Debug | arm64／4 | 0 | 126 |
| Xcode Release | arm64＋x86_64／8 | 8 | 126 |
| 獨立 Release package | arm64／4 | 4 | 124 |

實測為 macOS 26.7／Xcode 27.0／Swift 6.4，三份產物均為 version
0.1.0／build 1、minos metadata 14.0；不代表已於 macOS 14 執行。
沒有啟動真實 Filicon App 或執行封裝腳本列印的 launch smoke 指令。

## 固定證據清單

證據使用 `.build/validation/attachment-missing-retirement-` 前綴。
八份固定 manifests 共 **1421 筆 SHA-256 entries** 核對，包含 766
份來源、17 份兩版 red／編譯失敗與來源快照、125 個本批程序 artifacts、
84 PNG、376 個 bundle 檔案及 53 個主清單項目。只取明確指定的本批
檔案與程序目錄，不跨批次 glob，也不以 manifest 自身建立循環雜湊。

驗證器以基底提交重建 red Lifecycle，確認產品只增加兩個觀測點；
正式 red 到 initial green 只變更三份產品檔，原測試完全相同。
Core、App 與原生建置使用相同的 766 份來源；提交前及提交後再次
核對所有 manifests。沒有將歷史全套 App 結果混入本批驗收。

## 邊界

本批控制在同一主機的 actor／不同 SQLite repository 連線間執行；
保留既有跨 Swift process 核心回歸，但未新增雙 GUI App 或跨主機
測試。不同 CAS／index authority、協定外檔案操作與完整 transition
generation 仍有邊界。沒有改檔案保護或執行真實 Filicon App。

先前首次 data stage 失敗原因仍未確認；真人 UI／VoiceOver、macOS 14
實機、外部帳號與公證仍待。48 項分類維持 42 歷史 complete、五
partial、一不適用，整體仍為 partial。
