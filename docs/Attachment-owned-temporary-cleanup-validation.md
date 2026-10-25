# 附件 ingest 自身暫存清理（2026-10-25）

接續 `6062d34`，安裝器已拒絕被替換的暫存來源，但三個 ingest
入口的 defer 仍先關閉 writer，再直接 unlinkat 暫存名稱。失敗或
成功回傳前，名稱若已指向其他 inode，自己的清理會刪除外部項目。
這批處理 ingest 的自身清理，不改 maintenance 清理過期暫存的規則。

## 重現與修正

產品只加 beforeTemporaryCleanup 觀測點及展開兩個原有 defer，
移除觀測點與還原格式後，與 baseline 完全相同。正式 red 三
methods／126 cases 回報 **57 issues**（1.072 秒、terminal exit 1），
全為替換項目消失的 assertion；目錄保留作既有控制。

三個入口共用 removeOwnCASTemporary，先在 writer descriptor
仍開啟時 fstat，再以固定 root 的 fstatat(AT_SYMLINK_NOFOLLOW)
檢查目前名稱。兩者都須為 regular file，device／inode 相同才
unlinkat，之後才關閉 writer。新的 regular file、symlink、FIFO
及目錄保留，名稱已消失則略過。原 inode 即使經重新 hardlink
回同一名稱，仍屬本次 ingest，可正常清理。

Data Protection 設定失敗的分支也共用此清理，且保留先前捕捉的
系統錯誤；本批沒有強制製造 fcntl 保護設定失敗。Defer 清理仍
採原本 best effort，不覆蓋 ingest 的主要錯誤。Class B、root
共享鎖、CAS 安裝驗證與 SQL 所有權政策不變。

正式 red 的測試完全不改，三 methods／126 cases 全過（0.506 秒、
terminal exit 0、零 issues）；產品及測試自 initial green 凍結。

## 情境

| 控制 | Cases | 核對 |
| --- | ---: | --- |
| 三入口 × 成功／寫入前失敗／安裝前失敗 × 九種名稱狀態 | 81 | 原檔、原 inode hardlink、同內容新 inode、壞內容新 inode、正常／懸空 symlink、缺失、目錄、FIFO；外部替換保留 mode／inode／大小與 bytes／link target，自己的暫存移除 |
| 三入口 × 九種安裝前來源狀態 | 27 | 沿用既有安裝驗證，改以保留外部暫存為預期；替換來源拒絕，正常來源可安裝，外部 inode 不變 |
| 三入口 × 六種新 link 後目的地狀態 | 18 | 沿用發布後驗證；不因自身清理變更而刪除未證明的 CAS |

新清理測試成功時 exact read 正確；兩種早期失敗仍回原注入錯誤，
沒有新 CAS。外部 witness、來源檔與保留的原 writer bytes 不變；
替換項目只由測試在 assertion 後移除，再驗證重新 ingest、exact
read 及暫存清空。三 methods 共 126 cases，沒有將參數 cases 計為 methods。

## 正式回歸

FiliconTests **1175 Swift Testing methods／122 suites，加 16 XCTest**
全過（58.351 秒、terminal exit 0、零 issues），一個外部 live 方法
未啟用。七個既有雙 Swift 程序情境／14 個 worker 再次通過，12
個正常回報均 consoleLocked=false，兩個 holder 預期終止；本批
125 個程序 artifacts 核對共用 CAS／SQLite、owner、token 與容量。

原相關 App **83 methods／七 suites** 全過（46.611 秒），84 PNG。
追加 foreground channel publication **六 methods／一 suite** 全過
（24.069 秒），56 PNG；兩組相關 App 合計 **89 methods／八 suites、
140 PNG**，方法互不重複，其餘 App suites 未重跑。Core 與兩組
App 的 766 份來源均與 initial green 相同。

Debug／雙架構 Release build／正式 verify，以及獨立 ad-hoc Release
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

證據使用 `.build/validation/attachment-owned-temporary-` 前綴。九份
固定 manifests 共 **1477 筆 SHA-256 entries** 核對，含 766 份
來源、七份 red／來源快照、125 個本批程序 artifacts、140 PNG、
376 個 bundle 檔案及 63 個主清單項目。只取明確指定的本批檔案
與程序目錄，不跨批次 glob，也不以 manifest 自身建立循環雜湊。

驗證器重建 baseline 以確認 red 只有觀測點與格式變更，核對 red
到 initial green 只改 Store、正式 126 cases 的測試完全相同；
Core、兩組 App 及三份建置使用相同的 766 份來源，提交前與提交後
再次核對所有 manifests。沒有混入歷史全套 App 結果。

## 邊界

此檢查保護本批觀測點可見的名稱替換。Fstatat 與 unlinkat 之間
仍有 syscall 邊界，root 鎖只協調遵守協定的 Store；不宣稱任意
外部 writer 的名稱替換完全原子。保留項目可能由後續 maintenance
依既有暫存政策處理，不代表永久保留或自動復原 bytes。

所有重現只在暫存 sandbox，沒有改真實帳號／附件或啟動真實 App。
更早一次 data stage corrupt 原因仍未確認；真人 UI／VoiceOver、
macOS 14 實機、外部帳號與公證仍待。48 項分類與整體 partial 不變。
