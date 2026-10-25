# 附件暫存建立與寫入固定根目錄（2026-10-25）

接續 `c6f206c`，安裝端已使用 descriptor，但 file／data 的暫存建立
與寫入仍重開 root pathname。根目錄移走或被換成 symlink 時，正常
ingest 會失敗；指向外部目錄時還會在外部建立及留下 ingest 暫存檔。

## 重現與修正

先只增加 beforeTemporaryCreation 觀測點與測試，保留產品原行為。
正式 red 兩 methods／14 cases 回報 **六 issues**（0.063 秒、
terminal exit 1）：data／file 在建立前移走 root 會失敗，換成外部
symlink 時另確認外部多了暫存檔。Prepared 與寫完才換 root 的
controls 通過；兩個原 Foundation 檔案保護 controls 也通過。

初版測試用了 Swift Testing 不支援的三軸 arguments，只有編譯錯誤，
尚未執行。原件保存，改成 entry × 四種 transition 的兩軸矩陣後才
執行正式 red；產品觀測點與行為沒有因這個測試工具修正而改變。

只改 AttachmentStore，三種入口共用 openat(O_CREAT|O_EXCL|
O_NOFOLLOW|O_CLOEXEC, 0600) 暫存建立器，再以同一 descriptor 的
FileHandle 寫入及 synchronize。建立、寫入、linkat 安裝、unlinkat
清理皆使用原固定 root，不再透過 root pathname 重開暫存輸出。
共享 root 鎖及上批的獨占 CAS 安裝／勝出者驗證保留。

Data 新暫存檔在寫入第一個 byte 前用 F_SETPROTECTIONCLASS 設為
Class B，設定失敗就關閉並清除空暫存檔，直接回報原系統錯誤。
本機獨立探針測得原 Foundation [.atomic,
.completeFileProtectionUnlessOpen] 寫入的 F_GETPROTECTIONCLASS=2，
descriptor 寫入的 setter 回 0、讀回同為 2；正式測試以 Foundation
原選項作對照，沒有用未保護檔案取代。Apple 將 Class B 對應為
[NSFileProtectionCompleteUnlessOpen](https://support.apple.com/en-ca/guide/security/secb010e978a/web)。
本機 SDK 的 openat_dprotected_np 無可直接使用的 Swift variadic
介面，因此採用公開的 openat＋fcntl；API 編譯探針及類別對照原件保留。

Atomic 發布仍由已完成、同步的暫存檔經 linkat 獨占安裝到 CAS，
不再依賴私有暫存 pathname 的 Foundation atomic 替換。File／data
新暫存的 POSIX 權限為 0600，prepared 沿用原私有權限；既有快取
重用與大小／MIME／quota 政策保持原行為。

## 14 個情境

| 控制 | Cases | 核對 |
| --- | ---: | --- |
| 三入口 × 建立前／安裝前 × root 移走／換 symlink | 12 | 在固定的原目錄完成，CAS 外目錄只保留 witness；source／witness bytes 不變，原目錄無 ingest 殘留，修復 root 後可讀取及重試 |
| 新 data 的空檔／跨 256 KiB bytes 與 Foundation 對照 | 2 | 輸出 protection class 相同、exact read 正確、無暫存殘留 |

## 正式回歸及原生產物

原正式 red 測試完全不改，兩 methods／14 cases 全過（0.064 秒），
零 issues；產品及測試自 initial green 凍結。

FiliconTests **1170 Swift Testing methods／122 suites，加 16 XCTest**
全過（56.907 秒），terminal exit 0、零 issues，一個外部 live 方法
未啟用。原相關 App **83 methods／七 suites** 全過（43.881 秒），
84 PNG／hashes。追加 foreground channel publication **六 methods／
一 suite** 全過（24.493 秒），56 PNG；兩組相關 App 合計 **89
methods／八 suites、140 PNG**，其餘 App suites 未重跑。Core／兩組
App 的 766 份來源與 initial green 相同。

前批的暫存存續、清理、獨占安裝、勝出者驗證與缺檔退休控制均通過。
七個既有雙 Swift 程序情境啟動 14 個 worker，12 個正常回報、兩個
預期終止，保存 125 個本批 artifacts；正常回報均為 consoleLocked=
false，核對共用 CAS／SQLite、owner、token、內容及容量。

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

證據使用 `.build/validation/attachment-descriptor-write-` 前綴。
九份固定 manifests 共 **1486 筆 SHA-256 entries** 核對，含 766
份來源、16 份 red／編譯診斷／API 與保護探針原件、125 個本批程序
artifacts、140 PNG、376 個 bundle 檔案及 63 個主清單項目。只取
明確指定的本批檔案與程序目錄，不跨批次 glob，也不以 manifest
自身建立循環雜湊。

驗證器確認正式 red 的產品變更只有暫存建立觀測點與 callback，
red 到 initial green 只改 Store，原 14 cases 完全相同；Core、兩組
App 及三份建置使用相同 766 份來源，提交前與提交後再次核對所有
manifests。兩組 App 方法互不重複，沒有混入歷史全套 App 結果。

## 邊界

Root pathname 被協定外操作重新命名後，ingest 以已固定的原目錄
完成；這不會自動修復新的 root pathname。正式測試先恢復路徑，再
核對正常讀取。未宣稱來源 fileURL 的所有替換、不同 authority、
不支援 Data Protection 的檔案系統、完整 transition generation、
跨主機或雙 GUI App 都已驗證。

所有重現只使用暫存 sandbox，沒有更改真實帳號或附件，沒有啟動
真實 App 或鎖定桌面。更早一次 data stage 的 corrupt 原因仍未確認；
真人 UI／VoiceOver、macOS 14 實機、外部帳號與公證仍待。48 項維持
42 歷史 complete、五 partial、一不適用，整體仍為 partial。
