# 附件安裝的暫存 inode 與發布後驗證（2026-10-25）

接續 `d347d09`，重現暫存檔已同步後、linkat 安裝前，名稱被換成
其他檔案或同 inode 內容被改寫，Store 仍回傳原 digest 的 metadata。
成功 link 後也沒有重驗新目的地，替換或改寫可被誤報為成功；
Lifecycle 後續 validator 雖會拒絕壞 bytes，直接 Store API 已留下
無效 CAS。這批處理安裝回報與來源身分，不將其描述成既有 owner 遺失。

## 重現與修正

只加 afterCASInstallation 觀測點與測試，使用既有 beforeCASInstallation
重現暫存替換。初版 red 兩 methods／45 cases 回報 72 issues
（0.200 秒），其中 15 個額外錯誤來自驗證後未清除壞 CAS 就直接
重試的測試修復步驟。保留原件，在所有狀態 assertion 後才修復
sandbox，再正式 red：**57 issues**（0.204 秒、terminal exit 1）。
產品行為沒有因測試修復變更，正式 red 測試在產品修正後完全不改。

只改 AttachmentStore，三入口把仍開啟的寫入 descriptor 傳給安裝器。
安裝前 fstat 取 writer 的 device／inode／大小，暫存名稱以 O_NOFOLLOW
開啟、確認同一 inode，再完整驗證長度與 SHA-256，才允許新 link。
成功建立新 CAS link 後，再以預期 writer inode 與完整內容驗證目的地。

遇到 EEXIST 的另一個 publisher 勝出者仍只依原完整內容驗證重用，
不要求其與本 writer 的 inode 相同。新安裝的身分或內容無法證明時
回報錯誤，保留目的地，避免在清理錯誤時刪除後來出現的有效副本。
本批不自動修復或刪除已被外部改動的 CAS，原 ingest 暫存仍依原規則
清理，外部置入的暫存目錄不做遞迴刪除。

原正式 red 測試完全不改，兩 methods／45 cases 全過（0.198 秒），
零 issues；產品及測試自 initial green 凍結。沒有修改 Data Protection、
共享 root 鎖、SQL 所有權政策或加入吞掉錯誤的重試。

## 45 個情境

| 控制 | Cases | 核對 |
| --- | ---: | --- |
| 三入口 × 九種安裝前暫存狀態 | 27 | 正常、同內容新 inode、壞內容新 inode、同 inode 改寫、截短、symlink、缺失、目錄、FIFO；只正常來源可安裝，失敗不留下新 CAS |
| 三入口 × 六種新 link 後目的地狀態 | 18 | 正常、同 inode 壞內容、有效／損壞的新 inode、symlink、目錄；無法證明的新安裝拒絕，保留外部副本的 inode／mode／大小及目錄 witness |

Source file 與外部 witness bytes 不變；壞 CAS／暫存目錄在 assertion
後才由測試修復，重新 ingest 與 exact read 成功、無暫存殘留。資料
跨 256 KiB 邊界。兩方法共 45 cases，沒有把 cases 當成 methods 計數。

## 正式回歸及原生產物

FiliconTests **1174 Swift Testing methods／122 suites，加 16 XCTest**
全過（57.123 秒），terminal exit 0、零 issues，一個外部 live 方法
未啟用。原相關 App **83 methods／七 suites** 全過（43.849 秒），
84 PNG／hashes。追加 foreground channel publication **六 methods／
一 suite** 全過（23.308 秒），56 PNG；兩組相關 App 合計 **89
methods／八 suites、140 PNG**，其餘 App suites 未重跑。Core／兩組
App 的 766 份來源與 initial green 相同。

前批 inventory、descriptor 寫入、保護類別對照、暫存存續與缺檔退休
控制均通過。七個既有雙 Swift 程序情境啟動 14 個 worker，12 個
正常回報、兩個預期終止，保存 125 個本批 artifacts；正常回報均
為 consoleLocked=false，核對共用 CAS／SQLite、owner、token 與容量。

Debug／雙架構 Release build／正式 verify 及獨立 ad-hoc Release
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

證據使用 `.build/validation/attachment-temporary-identity-` 前綴。
九份固定 manifests 共 **1483 筆 SHA-256 entries** 核對，含 766
份來源、13 份兩版 red／來源快照、125 個本批程序 artifacts、140
PNG、376 個 bundle 檔案及 63 個主清單項目。只取明確指定的本批
檔案與程序目錄，不跨批次 glob，也不以 manifest 自身建立循環雜湊。

驗證器確認正式 red 的產品變更只有發布後觀測點與 callback，red
到 initial green 只改 Store，原 45 cases 完全相同；Core、兩組 App
及三份建置使用相同的 766 份來源，提交前與提交後再次核對所有
manifests。兩組 App 方法互不重複，沒有混入歷史全套 App 結果。

## 邊界

原有 root 鎖可協調合作的 Store，前後驗證會拒絕本批控制點可見的
替換／改寫；不宣稱未遵守協調的任意外部 writer 在所有 syscall
邊界都無法再修改內容。目的地保留以供修復，沒有自動復原被改寫的
bytes。不同 authority、完整 transition generation、跨主機／雙 GUI
App、公平性及吞吐量仍有邊界。

所有重現只在暫存 sandbox，沒有改真實帳號／附件或啟動真實 App。
更早一次 data stage corrupt 原因仍未確認；真人 UI／VoiceOver、
macOS 14 實機、外部帳號與公證仍待。48 項維持 42 歷史 complete、
五 partial、一不適用，整體仍為 partial。
