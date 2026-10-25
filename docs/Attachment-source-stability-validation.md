# 附件來源複製期間變更驗收

接續 `ec6d60a`，file ingest 雖已固定父目錄與來源 descriptor，
仍可能在串流複製期間接受同 inode 的改寫、截短或增長。2026-10-25
的修正在安裝或重用 CAS 前核對已讀長度、來源大小與修改時間，
偵測到變動即回報可重試的 sourceChanged，不發布本次副本。

## 來源改寫重現

產品只加 afterSourceChunkCopy 觀測點，以及當時尚未使用的
sourceChanged error case／訊息；移除這些宣告與觀測點後，與
baseline 完全相同。正式 red 七 methods／102 cases 回報
**46 issues**（0.538 秒、terminal exit 1），均來自內容變更仍被
接受，或多留下本次 CAS 的 assertion。

第一個 chunk 複製後改寫來源，可能安裝由先前 bytes 與後續 bytes
組成的副本；截短或增長也會被當成本次正常內容。讀完後、安裝前
改寫的控制則仍回原副本成功，包含會重用既有有效 CAS 的情境。
這些副本可能符合自身 digest，但沒有拒絕讀取期間已可見的變更。

## 安裝前核對來源狀態

初始 fstat 仍取自實際開啟的來源。串流讀取、暫存同步及既有
beforeTemporaryInstall 觀測點之後，再對同一 descriptor fstat。
已讀長度須等於初始大小，最後大小與初始大小相同，mtime 的
秒與奈秒也須相同，才可進入 digest／既有 CAS 驗證與安裝。

偵測變更時回 `sourceChanged(filename:)`，訊息包含檔名並提示重新
附加。Defer 依既有身分規則清除自己的暫存；既有有效 CAS 保留。
Name、nlink、mode 與 ctime 不作內容變更依據，因此來源重新
命名、unlink、chmod 或建立 hardlink 後，仍可讀取原開啟內容。
串流容量上限仍在複製時檢查，超限沿用 tooLarge。

正式 red 的測試完全不改，七 methods／102 cases 全過（0.516 秒、
terminal exit 0、零 issues）；產品及測試自 initial green 凍結。

## 一百零二個情境

| 控制 | Cases | 核對 |
| --- | ---: | --- |
| 兩時點 × 九種變更 × 有／無既有副本 | 36 | 第一個 chunk 後／安裝前；正常、同長度改寫、截短、append、截短再恢復大小、rename、unlink、chmod、hardlink；偵測的內容變更拒絕，既有 CAS bytes 不變 |
| 三種大小 × 四種讀取前變更 | 12 | 0、13、262145 bytes；正常、改寫、截短、append；含空檔與跨 chunk 邊界，修改時間變動同樣拒絕 |
| 前批父目錄與 leaf 控制 | 54 | 父目錄／祖先替換、固定前錯誤、搜尋權限、symlink 路徑及已開啟來源讀取規則維持 |

大檔控制使用 786451 bytes。注入寫入後將 mtime 設為明確不同的
時間，避免依賴快速寫入時的檔案系統時間解析度；不將此測試描述
成能發現保留原大小與原 mtime 的任意改寫。空檔的改寫／截短
控制即使 bytes 不變，mtime 已變動仍會保守拒絕。

核對來源、外部 witness、既有副本與 active／temporary inventory。
只在 assertion 後修復測試 sandbox，再驗證正常重試、精確讀取與
暫存清空。七 methods 共 102 cases，沒有將參數 cases 計為 methods。

## 正式回歸

FiliconTests **1182 Swift Testing methods／122 suites，加 16 XCTest**
全過（58.845 秒、terminal exit 0、零 issues），一個外部 live 方法
未啟用。七個既有雙 Swift 程序情境／14 個 worker 再次通過，12
個正常回報均 consoleLocked=false，兩個 holder 預期終止。本批
125 個程序 artifacts 核對共用 CAS／SQLite、owner、token 與容量。

原相關 App **83 methods／七 suites** 全過（43.779 秒），84 PNG。
追加 foreground channel publication **六 methods／一 suite** 全過
（23.151 秒），56 PNG；兩組相關 App 合計 **89 methods／八 suites、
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

證據使用 `.build/validation/attachment-source-stability-` 前綴。九份
固定 manifests 共 **1477 筆 SHA-256 entries** 核對，含 766 份
來源、七份 red／來源快照、125 個本批程序 artifacts、140 PNG、
376 個 bundle 檔案及 63 個主清單項目。只取明確指定的本批檔案
與程序目錄，不跨批次 glob，也不以 manifest 自身建立循環雜湊。

驗證器重建 baseline，確認 red 只有 chunk 觀測點與尚未使用的
錯誤宣告／訊息；red 到 initial green 只改 Store，正式 102 cases
的測試完全相同。另核對 red log 中的混合內容 digest，前 262144
bytes 來自原內容，其餘來自改寫後內容。Core、兩組 App 與三份
建置使用相同的 766 份來源，提交前與提交後再次核對所有 manifests。
沒有混入歷史全套 App 結果。

## 驗收邊界

這是對長度與 mtime 的前後檢查，沒有提供不可變或全域原子快照。
保留或恢復相同大小與 mtime 的改寫，以及最後檢查之後的寫入仍有
邊界。mtime 改變而內容未變也會被保守拒絕。既有父目錄解析與
leaf 開啟時點的身分政策不變，沒有新增來源檔案鎖或自動重試。

所有重現只在暫存 sandbox，沒有改真實帳號／附件或啟動真實 App。
更早一次 data stage corrupt 原因仍未確認；真人 UI／VoiceOver、
macOS 14 實機、外部帳號與公證仍待。整體 partial 與 48 項分類不變。
