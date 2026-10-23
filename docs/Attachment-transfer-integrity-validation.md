# 附件搬移與副本完整性驗收（2026-10-23）

接續 `79e2a58`。Quarantine／restore 原本只確認目的地是 regular file，
便刪除來源。當目的地已損壞、來源仍正確時，重播會刪掉唯一可讀的副本，
並繼續將隔離或還原狀態標為完成。路徑式 FileManager 搬移也可能跟隨
root／shard 的 symlink。

## 搬移規則

兩個入口改用相同 descriptor 搬移流程。Root、quarantine 目錄與 prefix
以 O_DIRECTORY／O_NOFOLLOW／O_CLOEXEC 固定，mkdirat 只在需要目的地時
建立目錄。Leaf 以 O_NOFOLLOW／O_NONBLOCK 開啟並確認 regular file。

目的地存在時，先串流驗證其 SHA-256；符合 ID 才能 unlinkat 移除來源
副本。目的地損壞即以 corrupt 失敗，來源與目的地皆保留。若目的地有效、
來源是損壞的 regular file，則保留有效目的地並移除壞副本；來源本身為
不安全檔案類型時拒絕操作。

目的地不存在時，先驗證來源，再用 renameatx_np／RENAME_EXCL 搬移，
避免覆寫新出現的目的地。EEXIST／ENOENT 的競爭結果須重驗有效目的地，
才能丟棄仍存在的來源。已搬移的正確目的地可重播；兩邊都缺檔回報 missing。
Rename 保留原 inode 的檔案保護屬性。

內容檢查共用既有 admission validator：metadata 入口仍核對精確長度與
regular／video 容量限制；只有 ID 的搬移入口則從 fstat 取得長度，最大
200 MiB，每塊最多 256 KiB，最後核對累計長度與完整 SHA-256。

## 重現與控制

正式 red 未改產品碼。三 methods／46 cases 產生 **77 issues**（0.153
秒），terminal exit 1，包含有效來源遭刪除、CAS 外測試目標被變動、
錯誤被接受及 SQL 恢復意圖遺失。只修改 AttachmentStore 後，原測試
未改即全過（0.168 秒），terminal exit 0、零 issues；產品與測試自
initial green 起皆凍結。

24 個搬移 cases 交叉 quarantine／restore 與有效重複副本、錯誤目的地、
截短目的地、跨 256 KiB 後的尾端損壞、損壞來源、單獨損壞來源、正常
搬移、已搬移、缺檔、空檔、多區塊及超大來源。拒絕時保留原副本；成功
時確認來源消失、目的地 bytes 正確，再重播並以新 Store 還原、精確讀取。
超大來源使用 200 MiB 加一的 sparse file，以 fstat 長度拒絕，測試不將
該檔讀入記憶體。

20 個安全 cases 覆蓋來源／目的地 leaf、shard symlink，root／quarantine
symlink，以及兩邊的 FIFO／目錄。失敗前後核對 inode／type／size，
CAS 目錄外的四個測試檔內容與目錄清單也保持原值。所有目標均在 sandbox。

兩個 Lifecycle cases 分別重現 abort 的 quarantinePending，以及有 owner
的舊 quarantined index 等待 restore。失敗後重開 SQLite，確認 state、
quarantineAt、reference 數與 token 狀態；重播仍拒絕壞目的地並保留
有效來源。測試在 sandbox 移除壞目的地後，正常重播可完成隔離或還原，
最後以 owner 讀到精確內容，index 回到 active。

## 回歸

FiliconTests 全模組 **1144 Swift Testing methods／122 suites，加 16
XCTest** 全過（49.847 秒），terminal exit 0、零 issues，一個外部 live
方法未啟用。相關 App **83 methods／七 suites** 全過（42.290 秒），
保存 84 PNG／hashes。兩次回歸與 initial green 的 766 份來源完全相同。
其他 App suites 未重跑，歷史全套結果不列為本批驗收。

## 建置與證據

macOS 26.7／Xcode 27.0／Swift 6.4 上，以同一凍結來源及獨立 DerivedData
完成 Debug／雙架構 Release build、正式 verify 與全新獨立 ad-hoc Release
package。三份均為 version 0.1.0／build 1，四個執行檔簽章、App／XPC
entitlements、KaTeX／Mermaid 資源及 deep strict 驗證通過。

| 建置 | 架構／切片 | Hardened runtime 切片 | Bundle regular files |
| --- | --- | --- | --- |
| Xcode Debug | arm64／4 | 0 | 126 |
| Xcode Release | arm64＋x86_64／8 | 8 | 126 |
| 獨立 Release package | arm64／4 | 4 | 124 |

全部切片的 minos metadata 為 14.0，macOS 14 實機仍待驗證。三份 bundle
各七語、每語 1822 keys／values，21 組 decoded maps 符合來源。Debug／
Release／package 各有 8／14／6 個 warning lines（含 compiler 重複 echo），
來自既有 Optional-to-Any coercion、Keychain deprecated API 與 AppIntents
metadata extraction，沒有 build error。

證據使用 `.build/validation/attachment-transfer-integrity-` 前綴，App
render 為 `AttachmentTransferIntegrityappV1`。七份固定 manifests 共
**1278 筆 SHA-256 entries** 核對，涵蓋 766 份來源、兩份原 red 測試
snapshot、red／initial green／Core／App 日誌與結束碼、84 PNG 及三份
bundle。來源差異證明 red 產品與 `79e2a58` 相同，原 46 cases 從 red
到最後回歸皆未修改，initial green 與 final 的 766 份來源完全相同。
清單採明確檔案集合，不以跨批次 glob 或 manifest 自身建立循環雜湊。

## 邊界

這是單次同步搬移的內容與路徑驗證；原始檔案仍可在驗證完成後被其他
未協調的檔案操作修改。同一 Store actor 會序列化呼叫，跨 Store／獨立
process 同時相反方向搬移仍待協調與實測，未宣稱檔案與 SQLite 具有
共同原子交易或 rollback。競爭 rename 的處理不等於完整多實例協調。

損壞目的地會留下可診斷錯誤與原資料，本批的修復重播在測試 sandbox
完成，尚未增加使用者修復 UI。完整 transition generation、低層無
validator 呼叫及不同 index authority 仍有邊界。內容檢查增加串流 I/O，
本批未做吞吐量基準測試。

真人 UI／VoiceOver、macOS 14 實機、外部帳號與公證仍待；48 項維持
42 歷史 complete、五 partial、一不適用，整體仍為 partial。
