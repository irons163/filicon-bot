# 附件來源檔案開啟驗收

接續 `7c4b2ca`，file ingest 的 URL metadata 檢查通過後，來源
仍可能在 FileHandle 開啟前被換成 symlink 或 FIFO，使另一個檔案
或特殊檔案的內容進入 CAS。2026-10-25 的修正以實際開啟的
descriptor 檢查 regular file 與大小，保留開啟後的檔案讀取語意。

## 來源替換重現

產品只加 beforeSourceFileOpen／afterSourceFileOpen 兩個觀測點；
移除觀測點後與 baseline 完全相同。正式 red 三 methods／96
cases 回報 **11 issues**（1.143 秒、terminal exit 1）。其中兩個
新 methods／15 cases 檢查來源，既有清理 method／81 cases 作控制。

一般 FileHandle 開啟會跟隨檢查後置入的 symlink；有 peer 的 FIFO
也會被讀取並安裝。換成過大 regular file 後，舊流程會先複製到
上限再拒絕。懸空 symlink、目錄、缺失與拒絕讀取檔案則未回傳
這些測試預期的型別或 POSIX code。開啟後替換名稱的六個控制情境
在原程式即通過。

## Descriptor 檢查

URL metadata 保留作 preflight；實際來源改用
`O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC` 開啟。
Leaf symlink 的 ELOOP 映射為 notRegularFile，其他 open／fstat
系統錯誤保留 POSIX code。以 fstat 確認已開啟 inode 為 regular
file，大小未超過該 MIME／filename 上限，才進入原本的串流複製。
串流中的上限與完整 hash 驗證保留。

來源在開啟前換成另一個合規 regular file，接受開啟當下的 bytes；
開啟後名稱被移走、改成 symlink 或目錄，仍從原 descriptor 讀取。
這個 API 沒有加入「必須是 preflight 時同一 inode」的要求。
CAS 保護類別、root 共享鎖、安裝與自身清理規則不變。

正式 red 的測試完全不改，三 methods／96 cases 全過（0.396 秒、
terminal exit 0、零 issues）；產品及測試自 initial green 凍結。

## 十五個來源情境

| 控制 | Cases | 核對 |
| --- | ---: | --- |
| 開啟前九種來源狀態 | 9 | 原檔、另一 regular file、symlink、懸空 symlink、目錄、有 peer 的 FIFO、缺失、過大檔、chmod 拒絕讀取；無效來源在複製前拒絕且無新 CAS，缺失／拒絕保留 ENOENT／EACCES |
| 開啟後六種來源狀態 | 6 | 原檔、另一 regular file、symlink、懸空 symlink、目錄、缺失；仍匯入原開啟檔案的 bytes、大小與 digest |

資料跨 256 KiB 邊界。核對來源替換項目的 mode／inode／大小與
外部 witness、保留的原檔 bytes；測試修復自己的 sandbox 後，
重新 ingest 與 exact read 成功，暫存清空。FIFO fixture 先持有
peer，待 reader 開啟後關閉以提供 EOF，讓舊程式重現不會掛住；
本批沒有以無 peer 的 FIFO 執行舊程式。

## 正式回歸

FiliconTests **1177 Swift Testing methods／122 suites，加 16 XCTest**
全過（57.542 秒、terminal exit 0、零 issues），一個外部 live 方法
未啟用。七個既有雙 Swift 程序情境／14 個 worker 再次通過，12
個正常回報均 consoleLocked=false，兩個 holder 預期終止。本批
125 個程序 artifacts 核對共用 CAS／SQLite、owner、token 與容量。

原相關 App **83 methods／七 suites** 全過（42.339 秒），84 PNG。
追加 foreground channel publication **六 methods／一 suite** 全過
（23.296 秒），56 PNG；兩組相關 App 合計 **89 methods／八 suites、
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

證據使用 `.build/validation/attachment-source-open-` 前綴。九份固定
manifests 共 **1477 筆 SHA-256 entries** 核對，含 766 份來源、
七份 red／來源快照、125 個本批程序 artifacts、140 PNG、376 個
bundle 檔案及 63 個主清單項目。只取明確指定的本批檔案與程序
目錄，不跨批次 glob，也不以 manifest 自身建立循環雜湊。

驗證器重建 baseline，確認 red 只加兩個觀測點；red 到 initial
green 只改 Store，正式 96 cases 的測試完全相同。Core、兩組
App 與三份建置使用相同的 766 份來源，提交前與提交後再次核對
所有 manifests。沒有混入歷史全套 App 結果。

## 驗收邊界

O_NOFOLLOW 保護來源最後一層名稱，父目錄解析未新增逐層固定。
Descriptor 固定讀取對象，但不提供對協定外 writer 的不可變內容
快照；同 inode 並行改寫仍有邊界。保留原本的 URL preflight，
早期拒絕仍可能由其 Foundation 錯誤回報。

所有重現只在暫存 sandbox，沒有改真實帳號／附件或啟動真實 App。
更早一次 data stage corrupt 原因仍未確認；真人 UI／VoiceOver、
macOS 14 實機、外部帳號與公證仍待。整體 partial 與 48 項分類不變。
