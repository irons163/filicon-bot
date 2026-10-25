# 附件來源父目錄固定驗收

接續 `df29d5d`，file ingest 的最後一層來源名稱已使用 O_NOFOLLOW，
但在來源 descriptor 開啟前重新解析整條路徑，父目錄或祖先目錄
換名仍可能改讀另一個同名檔案。2026-10-25 的修正先固定解析到的
父目錄，再以 openat 開啟檔名；固定後的目錄換名不再改變讀取位置。

## 目錄替換重現

產品只加 beforeSourceParentOpen／afterSourceParentOpen 兩個觀測點；
移除觀測點後與 baseline 完全相同。正式 red 五 methods／54
cases 回報 **28 issues**（0.220 秒、terminal exit 1），均來自
兩個 leaf 開啟前控制點的名稱替換：另一個目錄或 symlink 讓
metadata／bytes 改變，缺失則讓原本可讀的來源開啟失敗。

已開啟 leaf 後的目錄換名、父目錄固定前的正常解析與錯誤、搜尋
權限及既有 symlink 路徑在原程式即通過，作為相容性控制。

## 固定父目錄後相對開啟

URL preflight 通過後、建立 CAS root／暫存檔之前，以
`O_SEARCH | O_CLOEXEC` 開啟來源的父目錄，並保留 descriptor。
Leaf 改由 openat(parent, filename, ...) 開啟，沿用 O_NOFOLLOW、
O_NONBLOCK、O_CLOEXEC、實際 regular file／大小及串流驗證。
父目錄開啟失敗保留 POSIX code；成功及任何後續錯誤都關閉 parent。

O_SEARCH 不新增列目錄讀取權限要求，既有父目錄 symlink 仍可
解析；Apple 的 [XNU fcntl 定義](https://github.com/apple-oss-distributions/xnu/blob/xnu-10002.1.13/bsd/sys/fcntl.h)
將其定義為搜尋目錄的開啟模式。本批正式測試含 chmod 0100 的
可搜尋、不可列舉目錄，確認可匯入其中的已知檔名。

父目錄固定前若路徑改指另一個可存取目錄，接受固定當下的目錄；
固定後目錄或祖先的名稱被換成目錄／symlink／缺失，仍讀原目錄。
這個 API 沒有新增逐層拒絕父目錄 symlink 或綁定 preflight inode
的規則，CAS 保護類別、root 鎖與自身清理規則不變。

正式 red 的測試完全不改，五 methods／54 cases 全過（0.215 秒、
terminal exit 0、零 issues）；產品及測試自 initial green 凍結。

## 五十四個情境

| 控制 | Cases | 核對 |
| --- | ---: | --- |
| 三個時點 × 父目錄／祖先 × 四種替換 | 24 | parent 固定後、leaf 開啟前、leaf 開啟後；正常、symlink、新目錄、缺失；讀取原 bytes／大小／digest，保留替換項目與外部 witness |
| parent 固定前六種狀態 | 6 | 正常、symlink、新目錄接受解析當下的 bytes；缺失、非目錄、權限拒絕保留 ENOENT／ENOTDIR／EACCES，無新 CAS |
| 三種路徑 × 三種目錄權限 | 9 | 直接路徑、父目錄 symlink、祖先 symlink；chmod 0100／0500／0700；含空白、井號、中文檔名，正常匯入與精確讀取 |
| 前批 leaf 開啟驗證 | 15 | 開啟前九種來源及開啟後六種替換；既有 leaf 型別、大小、錯誤及 descriptor 讀取規則維持 |

目錄替換控制的 bytes 跨 256 KiB 邊界，核對保留來源、外部目錄
內容與替換項目的 mode／inode／大小。測試只在 assertion 後修復
自己的 sandbox，再驗證重試與暫存清空。五 methods 共 54 cases，
沒有將參數 cases 計為 methods。

## 正式回歸

FiliconTests **1180 Swift Testing methods／122 suites，加 16 XCTest**
全過（58.361 秒、terminal exit 0、零 issues），一個外部 live 方法
未啟用。七個既有雙 Swift 程序情境／14 個 worker 再次通過，12
個正常回報均 consoleLocked=false，兩個 holder 預期終止。本批
125 個程序 artifacts 核對共用 CAS／SQLite、owner、token 與容量。

原相關 App **83 methods／七 suites** 全過（45.283 秒），84 PNG。
追加 foreground channel publication **六 methods／一 suite** 全過
（22.958 秒），56 PNG；兩組相關 App 合計 **89 methods／八 suites、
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

證據使用 `.build/validation/attachment-source-parent-` 前綴。九份固定
manifests 共 **1477 筆 SHA-256 entries** 核對，含 766 份來源、
七份 red／來源快照、125 個本批程序 artifacts、140 PNG、376 個
bundle 檔案及 63 個主清單項目。只取明確指定的本批檔案與程序
目錄，不跨批次 glob，也不以 manifest 自身建立循環雜湊。

驗證器重建 baseline，確認 red 只加兩個觀測點；red 到 initial
green 只改 Store，正式 54 cases 的測試完全相同。Core、兩組
App 與三份建置使用相同的 766 份來源，提交前與提交後再次核對
所有 manifests。沒有混入歷史全套 App 結果。

## 驗收邊界

父目錄第一次解析與開啟仍使用 pathname，接受該時點可解析的目錄，
不提供對整條路徑歷史身分的證明。固定目錄內的 leaf 仍可在開啟前
換成另一個合規 regular file；同 inode 並行改寫不具不可變快照
保證。早期 URL preflight 的 Foundation 錯誤保留。

所有重現只在暫存 sandbox，沒有改真實帳號／附件或啟動真實 App。
更早一次 data stage corrupt 原因仍未確認；真人 UI／VoiceOver、
macOS 14 實機、外部帳號與公證仍待。整體 partial 與 48 項分類不變。
