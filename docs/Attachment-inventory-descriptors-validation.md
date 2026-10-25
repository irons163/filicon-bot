# 附件 inventory 固定目錄與當前 leaf 狀態（2026-10-25）

接續 `1241dfa`，inventory 先檢查 URL metadata、再以 pathname 列目錄，
目錄中途重新命名或替換時可能掃描錯誤或偏離原目錄；預取的 leaf
metadata 也可能過時，已消失或變成 link／其他類型的檔案仍被列入。
Inventory 原先沒有參與共同 root 鎖，會與另一 Store 的搬移交錯。

## 重現與修正

先只加四個 Store inventory 觀測點與測試，原掃描行為不變。正式 red
三 methods／25 cases 回報 **26 issues**（0.599 秒、terminal exit 1），
涵蓋 root／quarantine／shard 替換、leaf 變動與未等待 root 協調。

只改 AttachmentStore：root／quarantine／shard 都以 O_DIRECTORY／
O_NOFOLLOW／O_CLOEXEC descriptor 固定，inventory 全程持 root
LOCK_SH，合作的搬移、刪除與暫存清理須等掃描完成。目錄列舉以
openat(fd, ".") 開獨立 description，再交 fdopendir／readdir，不
重開 pathname，也不與原 descriptor 共用目錄 stream offset。

每個合法 digest leaf 改用 fstatat(AT_SYMLINK_NOFOLLOW) 讀取當前
mode／size，拒絕 symlink；ENOENT 略過，其他系統錯誤保留 code，
非 regular file 沿用略過規則。真正不存在的 root 仍為空庫存；
錯誤不會被當成空庫存回傳。掃描不讀取或雜湊附件內容。

原正式 red 測試完全不改，三 methods／25 cases 全過（0.722 秒），
零 issues；產品及測試自 initial green 凍結。

## 25 個情境

| 控制 | Cases | 核對 |
| --- | ---: | --- |
| Active／quarantine 的 root、quarantine 目錄、兩種 shard × 移走／symlink | 10 | 已固定目錄的 digest、byteCount 與暫存名稱不變，外部 witness 目錄清單與 bytes 不變；修復 pathname 後正常盤點、還原及讀取 |
| Active／quarantine leaf × 消失、link、目錄、FIFO、EACCES | 10 | 查當前 inode 類型；真正缺失與非 regular file 略過，link／權限錯誤拒絕，修復後盤點大小正確 |
| 既有跨 Store root 鎖等待擴充 inventory | 5 | 四個既有刪檔 controls 加 inventory；掃描須等另一 Store 的搬移完成 |

新增兩 methods／20 cases，既有協調 method 從四擴充為五；focused
共三 methods／25 cases。修復與清理只使用本批暫存 sandbox。

## 正式回歸及原生產物

FiliconTests **1172 Swift Testing methods／122 suites，加 16 XCTest**
全過（57.718 秒），terminal exit 0、零 issues，一個外部 live 方法
未啟用。原相關 App **83 methods／七 suites** 全過（44.071 秒），
84 PNG／hashes。追加 foreground channel publication **六 methods／
一 suite** 全過（24.864 秒），56 PNG；兩組相關 App 合計 **89
methods／八 suites、140 PNG**，其餘 App suites 未重跑。Core／兩組
App 的 766 份來源與 initial green 相同。

前批的 descriptor 寫入、保護類別對照、暫存存續／清理、勝出者驗證
與缺檔退休均通過。七個既有雙 Swift 程序情境啟動 14 個 worker，
12 個正常回報、兩個預期終止，共 125 個本批 artifacts；正常回報
均為 consoleLocked=false，核對共用 CAS／SQLite、owner、token 與容量。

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

證據使用 `.build/validation/attachment-inventory-descriptors-` 前綴。
九份固定 manifests 共 **1477 筆 SHA-256 entries** 核對，含 766
份來源、七份 red／來源快照、125 個本批程序 artifacts、140 PNG、
376 個 bundle 檔案及 63 個主清單項目。只取明確指定的本批檔案及
程序目錄，不跨批次 glob，也不以 manifest 自身建立循環雜湊。

驗證器確認正式 red 的產品變更只有 inventory 觀測點與 callback，
red 到 initial green 只改 Store，原 25 cases 完全相同；Core、兩組
App 及三份建置使用相同的 766 份來源，提交前與提交後再次核對
manifests。兩組 App 方法互不重複，沒有混入歷史全套 App 結果。

## 邊界

Root 重新命名後，掃描描述的是已固定的原目錄，temporary URL 仍以
設定的 root pathname 表示；後續清理會重新驗證該 root，這不會自動
修復 pathname。共享鎖仍允許 ingest 的合作共享 writer 並行，因此
不宣稱 inventory 是檔案與 SQLite 的全域原子快照。不同 authority、
協定外寫入、完整 transition generation、跨主機及雙 GUI App 仍有邊界。

沒有改檔案保護、真實帳號或附件，也未啟動真實 App。更早一次 data
stage 的 corrupt 原因仍未確認；真人 UI／VoiceOver、macOS 14 實機、
外部帳號與公證仍待。48 項維持 42 歷史 complete、五 partial、一
不適用，整體仍為 partial。
