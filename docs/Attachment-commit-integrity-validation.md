# 附件提交內容完整性與 token 保留驗收（2026-10-23）

接續 `150bbbe`。Stage／addReference 已驗證 CAS 內容，但 commitUpload
原本直接把 staged token 轉成訊息引用，再由 Lifecycle 還原檔案。若
stage 之後內容遺失、損壞或路徑被替換，commit 可能接納錯誤內容，或在
還原時才失敗；兩者都已消耗 token，並留下無法讀取的訊息引用。

## 交易內驗證

Repository 在既有 BEGIN IMMEDIATE 交易讀出 token 的 metadata，檢查
既有 index 長度衝突後，將該份 persisted snapshot 傳給同步 validator。
Lifecycle 使用既有 AttachmentStore descriptor 能力驗證 regular file、
長度、容量與完整 SHA-256。驗證、建立引用與消耗 token 之間沒有 actor
suspension，沿用同一 SQLite authority 的 GC 協調。

檔案 missing／corrupt 時，在建立引用與刪除 token 之前失敗；交易回復後
原 metadata、stagedAt 與 staged 容量仍保留。修復 bytes 後可用原 token
提交，不必建立另一個 upload。既有 stagedAt 與過期政策照原設定。

驗證依據是交易內查到的 metadata。呼叫端 StagedAttachment 的 metadata
不參與驗證；即使呼叫端提供另一份有效 blob 或非法 ID，也不能改變
token 所指的附件。底層 repository 保留預設空 validator，供原 SQL
呼叫者相容；正式 Lifecycle commit 一律傳入內容驗證。

## 重現與控制

正式 red 未改產品碼。兩 methods／24 cases 產生 **110 issues**（0.201
秒），terminal exit 1。Active／quarantine 各測九種替換：相同內容、
同長度錯誤內容、截短、缺檔、leaf／shard／root symlink、FIFO、目錄。
除了驗證錯誤，也檢查 SQL owner、token、blob row、容量及 CAS 目錄外
測試目標，因而捕捉到「回傳錯誤，但 SQL 已提交」的情形。

只改 Lifecycle 與 repository 後，原 24 cases 未改即全過（0.161 秒），
terminal exit 0、零 issues。Red／green 的 766 份來源只有上述兩個產品
檔有差異；測試與產品自 initial green 起皆凍結。

18 個替換 cases 在 commit 前同步更換測試 CAS；有效替換正常提交，
其餘均拒絕。每次拒絕後以新 repository 連線重開同一 SQLite，確認原
metadata／stagedAt／容量、零引用與無新 blob row，再重建正確 bytes，
透過新 Lifecycle 使用原 token 成功提交及精確讀取。所有替換都位於
sandbox；CAS 目錄外的測試目標內容及目錄清單須保持原值。

另外六 cases 交叉有效／損壞／缺少的 persisted bytes，以及呼叫端的
另一有效 blob／非法 ID。有效 token 正常回傳原 metadata；損壞或缺檔
依原 blob ID 拒絕並保留 token，呼叫端提示的 blob 不獲得引用。

## 回歸

FiliconTests 全模組 **1141 Swift Testing methods／122 suites，加 16
XCTest** 全過（50.222 秒），terminal exit 0、零 issues，一個外部 live
方法未啟用。相關 App **83 methods／七 suites** 全過（43.783 秒），
保存 84 PNG／hashes。Core／App 的 766 份來源與 initial green 完全相同，
原測試沒有改斷言或時序。其他 App suites 未重跑，歷史全套結果不列為
本批驗收。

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

證據使用 `.build/validation/attachment-commit-integrity-` 前綴，App
render 為 `AttachmentCommitIntegrityappV1`。七份固定 manifests 共
**1277 筆 SHA-256 entries** 核對，涵蓋 766 份來源、原 red 測試 snapshot、
red／initial green／Core／App 日誌與結束碼、84 PNG 及三份 bundle。
來源差異證明 red 產品與 `150bbbe` 相同，原 24 cases 從 red 到最後回歸
皆未修改；initial green 與 final 的 766 份來源完全相同。清單採明確
檔案集合，不以跨批次 glob 或 manifest 自身建立循環雜湊。

## 邊界

這是提交時的內容驗證；原始檔案仍可能在驗證完成後被其他檔案操作
修改。低層無 validator 呼叫、不同 index authority 與完整 transition
generation 仍有邊界。SQL 提交後的故障繼續採 DB-first 與 reconcile
重播；檔案與 SQLite 不具有共同 rollback。

Commit 增加一次受既有容量限制的串流讀取，單塊最多 256 KiB，沿用
regular 25 MiB／video 200 MiB 上限；本批未做吞吐量基準測試。
真人 UI／VoiceOver、macOS 14 實機、獨立 process、外部帳號與公證仍待。
48 項維持 42 歷史 complete、五 partial、一不適用，整體仍為 partial。
