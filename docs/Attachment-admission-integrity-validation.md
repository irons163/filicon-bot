# 附件登錄內容完整性驗收（2026-10-23）

接續 `aba4eda`。登錄交易內的同步 validator 原本只檢查 regular file
是否存在。同長度錯誤內容或截短的 regular file 若在 ingest／reference
preflight 後取代 CAS 檔案，仍可登錄 upload token 或 reference；之後讀取
才發現 corrupt，留下已被接納卻無法讀取的附件。

## 修正與重現

三種 stage 與 addReference 沿用既有 BEGIN IMMEDIATE 交易能力。Validator
先檢查 metadata byteCount 非負且符合附件種類容量限制，再以已固定的
root／shard descriptors，透過 openat 開啟 leaf。O_NOFOLLOW、O_NONBLOCK、
O_CLOEXEC 與 fstat 拒絕 symlink、FIFO、目錄及長度不符的檔案。

驗證從同一已開啟 inode 串流讀取完整內容，每塊最多 256 KiB；累計長度
與 SHA-256 必須都符合 metadata。讀取失敗或內容不符會讓登錄交易失敗，
不留下新引用、blob index 或 token。Active 找不到時才查 quarantine，
有效內容仍能正常登錄、還原、commit 與精確讀取。

正式 red 沒有修改產品碼，僅以既有 afterBlobWriteBeforeUploadIndex／
afterReferenceFileCheck 觀測點同步替換測試 CAS：data／file／prepared 三種
stage 各八 cases，active／quarantine 引用各八 cases，共兩 methods／
40 cases。其中十個錯誤 regular file 情境產生 24 issues（0.243 秒），
terminal exit 1；五種不安全路徑替換及內容正確的替換控制已能通過。

只修改 AttachmentStore 的 validator 後，原 red 測試未改的 40 cases
全過（0.251 秒），terminal exit 0、零 issues。766 份來源只有一個產品檔
改變，產品自此凍結。

## 完整性與拒絕控制

每條登錄路徑均測試 atomic replacement 的相同內容、同長度錯誤內容、
截短檔案，以及 leaf／shard／root symlink、FIFO、目錄。替換發生在
ingest 或 reference preflight 之後、SQL 登錄之前。每個 case 都確認
替換確實執行，拒絕時沒有新 owner／token／blob row；sandbox 內、CAS
目錄外的測試目標內容保持原值，正確內容的替換正常讀取。

Initial green 後只擴充測試：空檔、剛好 256 KiB、256 KiB 加一的完整
內容與尾端損壞共六 cases，確認串流涵蓋最後一塊；負數 byteCount 與
超過 regular limit 的 metadata 再兩 cases。後者先以允許較大容量的
video 類型存入相同 bytes，再以 regular metadata 登錄，必須拒絕；原
合法 metadata 的內容仍可精確讀取。新增合計四 methods／48 cases。

## 回歸

FiliconTests 全模組 **1139 Swift Testing methods／122 suites，加 16
XCTest** 全過（50.438 秒），terminal exit 0、零 issues，一個外部 live
方法未啟用。相關 App **83 methods／七 suites** 全過（43.972 秒），
保存 84 PNG／hashes。Core／App 的 766 份來源相同；其他 App suites
未重跑，未將歷史全套結果列為本批驗收。

## 建置與證據

macOS 26.7／Xcode 27.0／Swift 6.4 上，以同一凍結來源、獨立 DerivedData
完成 Debug／雙架構 Release build 與正式 verify，並建立全新獨立 ad-hoc
Release package。三份 version 0.1.0／build 1、四個執行檔簽章、App／
XPC entitlements、KaTeX／Mermaid 資源及 deep strict 驗證均通過。

| 建置 | 架構／切片 | Hardened runtime 切片 | Bundle regular files |
| --- | --- | --- | --- |
| Xcode Debug | arm64／4 | 0 | 126 |
| Xcode Release | arm64＋x86_64／8 | 8 | 126 |
| 獨立 Release package | arm64／4 | 4 | 124 |

全部切片的 minos metadata 為 14.0，macOS 14 實機仍待驗證。三份 bundle
各七語、每語 1822 keys／values，21 組 decoded maps 均符合來源。Debug／
Release／package 各有 8／14／6 個 warning lines（含 compiler 重複 echo），
屬既有 Optional-to-Any coercion、Keychain deprecated API 與 AppIntents
metadata extraction，沒有 build error。

證據使用 `.build/validation/attachment-admission-integrity-` 前綴，App
render 為 `AttachmentAdmissionIntegrityappV1`。七份固定 manifests 共
**1277 筆 SHA-256 entries** 核對，涵蓋 766 份來源、原 red 測試 snapshot、
red／initial green／Core／App 日誌與結束碼、84 PNG 及三份 bundle。
來源差異證明 red 產品與 `aba4eda` 相同，原 40 cases 未改即轉 green，
其後僅補上述測試控制，產品未再變更。清單採明確檔案集合，不以跨批次
glob 或 manifest 自身建立循環雜湊。

## 邊界

內容 hash 在 SQLite 寫入交易內多做一次磁碟讀取，單塊記憶體受限，總量
受既有 regular 25 MiB／video 200 MiB 限制；本批未做吞吐量基準測試。
這是登錄時的內容驗證，不能阻止交易後未經 Lifecycle 的原始檔案改動。
低層 repository 的無 validator 呼叫、不同 index authority、完整
transition generation 仍有邊界。既有 GC／SQL 協調與檔案保護保持原狀。

真人 UI／VoiceOver、macOS 14 實機、獨立 process、外部帳號與公證仍待。
48 項維持 42 歷史 complete、五 partial、一不適用，整體仍為 partial。
