# 附件 CAS 副本重用與獨占安裝（2026-10-24）

接續 `0ffb223`，重現 data／file ingest 只確認既有目的地是 regular
file，未驗證長度及完整 SHA-256，會接受損壞快取；data 安裝競爭的
catch 也只看目的地存在，可能把無效副本視為成功。File 在另一個
publisher 先安裝有效副本時，則可能直接回覆 FileManager 衝突錯誤。

## 重現與變更

只增加 beforeCASInstallation 觀測點及測試，在確認目的地不存在後、
真正安裝前加入勝出副本。正式 red 兩 methods／54 cases 回報
**28 issues**（0.156 秒、terminal exit 1），包含損壞副本被接受、
有效競爭副本未被重用及權限錯誤未保留；prepared 原有檢查作控制。

只改 AttachmentStore，三種入口共用固定 shard descriptor 的 regular
file／長度／SHA-256 驗證。Shard 以 openat／O_NOFOLLOW 開啟，
不再透過可能為 symlink 的 shard 路徑重用或安裝 CAS。

目的地不存在時，以 linkat 獨占安裝；EEXIST 必須在同一 shard
descriptor 上完整驗證勝出者，其他系統錯誤直接回傳。有效副本的
inode／mode／大小保留，錯誤副本拒絕而不覆寫，Directory／FIFO／
symlink 不被當作可重用 bytes；fsync shard 與 root 後才返回。

File／data 的自身暫存清理也改為 root descriptor 相對 unlinkat，
保持前批共享 root 鎖直到自身暫存清理完成。Data 的 atomic／
completeFileProtectionUnlessOpen 保留；未改大小、MIME 或 quota
政策，未加入吞掉錯誤的重試。

## 54 個控制情境

| 控制 | Cases | 核對 |
| --- | ---: | --- |
| 三入口 × 九種既有目的地 | 27 | 有效副本、同長度損壞、截短、leaf／shard symlink、dangling link、目錄、FIFO、EACCES |
| 三入口 × 九種安裝前勝出狀態 | 27 | 無競爭、有效副本、同長度損壞、截短、leaf／dangling symlink、目錄、FIFO、EACCES |

使用跨 256 KiB 邊界的 bytes，核對成功時 exact read、勝出副本的
inode／mode／大小不變、失敗時錯誤副本仍保留、無 ingest 暫存殘留，
CAS 外 witness 的 bytes 與目錄清單不變。所有操作都在暫存 sandbox。
原正式 red 測試完全不改，兩 methods／54 cases 全過（0.163 秒），
零 issues；產品及測試自 initial green 凍結。

## 正式回歸及原生產物

FiliconTests **1168 Swift Testing methods／122 suites，加 16 XCTest**
全過（66.295 秒），terminal exit 0、零 issues，一個外部 live 方法
未啟用。原相關 App **83 methods／七 suites** 全過（44.159 秒），
84 PNG／hashes。追加 foreground channel publication **六 methods／
一 suite** 全過（23.898 秒），56 PNG；兩組相關 App 合計 **89
methods／八 suites、140 PNG**，其餘 App suites 未重跑。
Core／App 的 766 份來源與 initial green 相同。

前批暫存存續、清理、缺檔退休及 root 協調控制均通過。七個既有雙
Swift 程序情境啟動 14 個 worker，12 個正常回報、兩個預期終止，
保存 125 個本批 artifacts；正常回報均為 consoleLocked=false，
核對共用 CAS／SQLite、owner、token、內容與容量。

Debug／雙架構 Release build／正式 verify 與獨立 ad-hoc Release
package 均通過，terminal exit 0。Deep strict 簽章、entitlements、
資源、架構及七語各 1822 keys／values 的 21 組 decoded maps 全過。
三份 build logs 的 warning lines 分別為 8／14／6。

| 新建 bundle | 架構／切片 | Hardened runtime 切片 | Regular files |
| --- | --- | ---: | ---: |
| Xcode Debug | arm64／4 | 0 | 126 |
| Xcode Release | arm64＋x86_64／8 | 8 | 126 |
| 獨立 Release package | arm64／4 | 4 | 124 |

實測為 macOS 26.7／Xcode 27.0／Swift 6.4，三份產物均為 version
0.1.0／build 1、minos metadata 14.0；不代表已於 macOS 14 執行。
沒有啟動真實 Filicon App 或執行封裝腳本列印的 launch smoke 指令。

## 固定證據清單

證據使用 `.build/validation/attachment-cas-installation-` 前綴。
九份固定 manifests 共 **1477 筆 SHA-256 entries** 核對，含 766
份來源、七份 red／來源快照、125 個本批程序 artifacts、140 PNG、
376 個 bundle 檔案及 63 個主清單項目。只取明確指定的本批檔案及
程序目錄，不跨批次 glob，也不以 manifest 自身建立循環雜湊。

驗證器確認 red 的產品差異只有安裝觀測點與 callback，red 到 initial
green 只改 Store，原 54 cases 完全相同；Core、兩組 App 與三份
建置使用相同的 766 份來源，提交前與提交後再次核對 manifests。
兩組 App 的測試方法互不重複，沒有把歷史全套 App 結果混入本批。

## 邊界

本批處理同一 CAS root 內的目的地安裝、有效副本重用與結構拒絕，
沿用共享 root 協調。原始路徑替換、不同 authority、不遵守協調的
外部寫入、完整 transition generation、跨主機及雙 GUI App 仍有
邊界；拒絕損壞副本不代表自動修復既有損壞內容。

沒有操作真實帳號或附件，沒有啟動真實 Filicon App。更早一次 data
stage 的 corrupt 原因仍未確認；真人 UI／VoiceOver、macOS 14 實機、
外部帳號與公證仍待。48 項維持 42 歷史 complete、五 partial、一
不適用，整體仍為 partial。
