# 附件暫存檔清理與根目錄替換（2026-10-24）

接續 `4bc3795`，重現 reconcile 沿用 inventory 的暫存 URL，根目錄
稍後被替換為 symlink 時，FileManager.removeItem 會刪到 CAS 外的
同名檔案。既有字串前綴檢查也允許巢狀暫存檔，並會遞迴刪除目錄；
已消失的暫存項目仍被計入 removedTemporaryFiles。

## 重現與修正

只增加兩個 Store 觀測點與測試，保留原 FileManager 刪除行為。
正式 red 四 methods／兩 suites／38 cases 回報 **36 issues**
（0.471 秒、terminal exit 1），包含外部測試檔被刪除、巢狀檔案與
目錄子項遺失、dangling symlink 留存、錯誤分類、未等待 root 協調
以及實際沒有刪檔卻增加計數。

初版 red 的 probe 只等待進入協調，原程式略過協調時會等待十秒，
回報 36 issues（10.518 秒）。保留原件，改為同時觀察已提前完成，
立即提出 attempted／finished assertion 後才執行正式 red；產品
沒有因這個測試工具修正而改變。正式 red 測試在修正產品後完全不改，
四 methods／38 cases 全過（0.573 秒、零 issues）。

Store 現在只接受 file URL、根目錄直接子項及保留的 .ingest- 名稱。
以 O_DIRECTORY／O_NOFOLLOW 固定 root descriptor，在共同 LOCK_EX
內用 fstatat(AT_SYMLINK_NOFOLLOW) 檢查 leaf，拒絕目錄，再用 unlinkat
做單層刪除；不再重開 inventory 的路徑或遞迴刪除。

Root 尚未開啟就被換成 symlink 時拒絕操作；開啟後才被重新命名或
替換時，只作用於已固定的原目錄。Leaf symlink 只移除連結本身，
外部 target 不變，dangling link 也能清理。ENOENT 回傳未刪除，其他
系統錯誤保留 code；Lifecycle 僅在實際 unlink 成功後增加清理計數。

## 38 個情境

| 控制 | Cases | 核對 |
| --- | ---: | --- |
| 固定 root 前／後 × 根目錄移走／改成 symlink | 4 | CAS 外同名檔案不變；開啟前拒絕或略過，開啟後只刪原目錄的 leaf；修復路徑後可重試 |
| 三種 ingest 暫存名稱 × 九種 leaf／路徑狀態 | 27 | 正常檔案、symlink、dangling link、目錄、巢狀路徑、相似前綴 sibling、缺檔、根目錄缺失及 EACCES；保護外部與目錄內容 |
| Reconcile 的現存／已消失／root-link 暫存項目 | 3 | 只計真正 unlink；重開 SQLite 後附件索引、期限與容量不變，修復後新增 owner 並精確讀取 |
| 既有刪檔等待同一 root 鎖擴充 temporary | 4 | Remove、quarantine delete、GC 與 temporary cleanup 均等待另一 Store 的檔案搬移完成 |

新增三 methods／34 cases，既有 root 協調 method 從三 cases 擴充
為四；本批 focused 共四 methods／38 cases。產品與測試自 initial
green 凍結。

## 正式回歸及原生產物

首次完整 FiliconTests 在 macOS 鎖定時執行，回報 1164 methods／122
suites、278 issues（53.672 秒、terminal exit 1），不計為驗收通過。
多個受保護設定檔回 Cocoa 257；跨程序 data worker 的 response 及失敗
探針記錄 consoleLocked=true、open errno=1，原檔仍有 56 bytes，
並保留 NSPOSIXErrorDomain Code=1。後續系統觀測也為 IOConsoleLocked=Yes。

保留本輪日誌、來源、worker artifacts 與 console 觀測，待使用者解鎖；
先完成不依賴受保護測試資料的原生建置。續接確認 IOConsoleLocked=No
與全部來源／bundle hashes 一致後，以相同來源完整重跑核心及 App。
產品及測試沒有更改保護選項或加入吞掉錯誤的重試。

正式解鎖回歸 **FiliconTests 1164 Swift Testing methods／122 suites，
加 16 XCTest** 全過（62.680 秒），terminal exit 0、零 issues，一個
外部 live 方法未啟用。相關 App **83 methods／七 suites** 全過
（43.781 秒），84 PNG／hashes；其餘 App suites 未重跑。

正式 Core 的七個跨程序情境啟動 14 個 worker，12 個正常回報、兩個
預期終止，核對共用 CAS／SQLite、owner、token、內容與容量。正常
結束的正式 worker 均記錄 consoleLocked=false。鎖定與解鎖輪次
合計保留 249 個 artifacts，兩輪目錄獨立，不覆寫失敗原件。

Debug／雙架構 Release build／正式 verify、獨立 ad-hoc Release
package 已完成，terminal exit 0；deep strict 簽章、entitlements、
架構及七語各 1822 keys／values 的 21 組 decoded maps 均通過。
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

本批使用 `.build/validation/attachment-temporary-cleanup-` 前綴。
八份固定 manifests 共 **1560 筆 SHA-256 entries** 核對，含 766
份來源、22 份 red／鎖定失敗原件、249 個程序 artifacts、84 PNG、
376 個 bundle 檔案與 63 個主清單項目。另保留待解鎖階段的六份
manifests／1322 entries 核對紀錄，供追溯當時已完成與尚待的工作。

驗證器確認正式 red 的產品變更只有兩個觀測點，原 38 cases 未改；
initial green、鎖定失敗、正式解鎖 Core／App 與三份建置均使用相同
766 份來源。提交前及提交後再次核對所有最終 manifests。清單只取
明確指定的本批檔案與程序目錄，不跨批次 glob，不以 manifest 自身
建立循環雜湊；鎖定失敗未計為成功，也未混入歷史全套 App 結果。

## 邊界

所有刪除重現都在本批暫存 sandbox，沒有操作真實使用者附件、帳號
或 App。這批處理清理的目錄邊界、root 協調與實際刪除計數；未建立
跨 Store ingest 暫存檔仍由寫入者持有的登記協定，也未宣稱原始檔案
替換、不同 authority、跨檔案系統與所有權政策已全部解決。

先前首次 data stage 失敗原因仍未確認；真人 UI／VoiceOver、macOS 14
實機、外部帳號與公證仍待。48 項分類維持 42 歷史 complete、五
partial、一不適用，整體仍為 partial。
