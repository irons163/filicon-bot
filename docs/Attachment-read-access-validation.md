# 附件讀取、存在檢查與無法存取的庫存（2026-10-24）

接續 `a5a121b`，重現直接讀取／存在檢查把權限拒絕當成缺檔，及
reconcile 在 CAS 父目錄不可存取時將庫存誤認為空、退休仍有檔案的
quarantine index。原產品的直接讀取也會接受 root／shard symlink。

## 重現與產品變更

只先改三份測試檔，在原產品碼執行五 methods／49 cases，回報
28 issues（0.101 秒、terminal exit 1）。其中 reconcile 正常返回，
但重開 SQLite 後原 quarantine state、deadline 與容量均已遺失；
測試原始 bytes 仍在。另捕捉到缺檔誤報、channel shard 缺失被當成
corrupt，以及直接讀取接受不安全名稱與 root／shard symlink。

只改 AttachmentStore：inventory 與存在檢查使用 lstat，只將 ENOENT
視為不存在，其他錯誤保留系統 code。Inventory 在無法存取時直接
失敗，不再讓 reconcile 以空庫存刪除 index；真正的缺檔清理保留。

直接讀取與 channel 讀取共用固定 root／shard／leaf descriptor 的
讀取器，拒絕 symlink、非 regular file、不安全 metadata、長度與
完整 SHA-256 不符。兩者各自保留原容量限制，channel 上限仍為
25 MiB；一般讀取依附件類型使用原限制。Open／fstat 的系統錯誤
保留 POSIX code，FileHandle 讀取失敗直接傳遞原錯誤。

原正式 red 測試完全不改，在修正後五 methods／49 cases 全過
（0.095 秒、零 issues）。產品及測試自 initial green 凍結；沒有
修改檔案保護、SQLite／root 協調或加入吞掉失敗的重試。

## 49 個情境

| 檢查 | Cases | 核對 |
| --- | ---: | --- |
| 兩個讀取入口 × parent／root／shard／blob 權限拒絕 | 8 | EACCES；恢復權限後讀取 exact bytes，庫存相同 |
| 兩個讀取入口 × 真正缺失的 root／shard／blob | 6 | 明確 missing，與存取錯誤區分 |
| Active／quarantine 存在檢查 × 四個權限位置 | 8 | 目錄不可穿越時回 EACCES；leaf 只有讀取權限被移除時，stat 仍可正確確認存在；恢復後內容與庫存不變 |
| 原 channel 路徑／metadata 拒絕測試擴充為兩入口 | 26 | 非法 ID／名稱、容量、長度、digest、root／shard／leaf symlink、FIFO、目錄與缺檔 |
| 無法存取的 CAS 父目錄與 reconcile | 1 | 不退休現存 quarantine index；重開 SQLite 後 state、deadline、容量保留，恢復後可 reconcile、新增 owner 及精確讀取 |

本批新增四 methods／23 cases，並將既有 13 cases 擴充為 26；focused
執行共五 methods／三 suites／49 cases，不將 parameterized cases
重複加進方法總數。

## 正式回歸及原生產物

FiliconTests **1159 Swift Testing methods／122 suites，加 16 XCTest**
全過（53.987 秒），terminal exit 0、零 issues，一個外部 live 方法
未啟用。原相關 App **83 methods／七 suites** 全過（44.652 秒），
84 PNG。追加頻道發布、原生檢視器及明確缺檔整合情境 **40 methods／
三 suites** 全過（26.669 秒），71 PNG。兩組相關 App 合計 **123
methods／10 suites、155 PNG**；其餘 App suites 未重跑。

既有空檔、256 KiB 邊界、25 MiB 以上影片的讀取、commit／stage／
reference 內容驗證與跨 Store 搬移全部通過。七個雙 Swift 程序情境
啟動 14 個 worker，12 個正常回報、兩個預期終止，確認共用 CAS／
SQLite、owner、token、內容及最終容量，保存 125 個本批 artifacts。

Debug／雙架構 Release build／正式 verify、獨立 ad-hoc Release
package 均通過，terminal exit 0；deep strict 簽章、entitlements、
資源及架構核對成功。七語各 1822 keys／values、21 組 decoded maps
與來源完全相同。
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

證據使用 `.build/validation/attachment-read-access-` 前綴。九份固定
manifests 共 **1493 筆 SHA-256 entries** 核對，含 766 份來源、九份
原始 red 與來源快照、125 個本批程序 artifacts、155 PNG、376 個
bundle 檔案及 62 個主清單項目。清單只取明確指定的本批檔案與程序
目錄，不跨批次 glob，也不以 manifest 自身建立循環雜湊。

驗證器確認 red 與最終三份測試檔完全相同，red 到 initial green
只變更 Store；Core、兩組 App 與原生建置均使用相同的 766 份來源。
提交前及提交後再次核對 manifests，保留原始失敗證據與本批完整
回歸結果，未將歷史全套 App 結果混入本批驗收。

## 邊界

權限拒絕使用暫存目錄與真實 chmod／系統呼叫，不改真實帳號資料，
也不鎖定桌面。這不代表已重現 macOS 檔案保護、裝置 I/O 故障或所有
檔案系統錯誤。非協定的路徑替換、其他 ingest API 的錯誤分類仍有
邊界；先前首次 data stage 失敗原因仍未確認。

真人 UI／VoiceOver、macOS 14 實機、外部帳號與公證仍待；48 項分類
維持 42 歷史 complete、五 partial、一不適用，整體仍為 partial。
