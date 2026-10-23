# 附件 GC 與持有者登錄交易驗收（2026-10-23）

接續 `6bb4d7e`。最後 SQL 重驗之後仍有 actor await，新的 reference 可先
提交、尚待 restore，再被舊 GC 刪掉唯一 bytes，留下缺檔引用；三種 stage
在 ingest 後、upload 登錄前失去 CAS bytes 時，原本仍能回傳有效 token。

## 協調方式與重現

GC 的重驗、同步 descriptor unlink 與 conditional index 退休現在放在
同一 BEGIN IMMEDIATE 寫入交易，中間沒有 actor suspension。Stage 的三個
入口與 addReference 也在 SQLite 寫入交易內，再以同步能力確認 active／
quarantine bytes 存在後才登錄。因此 GC 已取得寫入權時，新持有者登錄
會等待；若唯一 bytes 已被合法回收，請求以 missing 失敗，不留下引用
或 token。Ingest 留下有效 active 副本的 stage 仍可正常登錄與 commit。

同步能力只攜帶不可變 root URL，使用 O_NOFOLLOW／O_CLOEXEC、openat／
fstatat／unlinkat，固定目錄 descriptors 並拒絕非 regular 檔案；沒有把
FileManager 或 actor mutable state 標為不安全 Sendable。原 actor API 的
FileManager 仍留在 actor 內。Schema、檔案保護與預設 grace 未改。

正式 red 只加入 afterGarbageCollectionValidation／afterReferenceFileCheck
觀測點，尚未改交易。兩 methods／七 cases 共 11 issues（0.161 秒），
terminal exit 1：新引用在 GC 重驗後已提交，最後仍留下缺檔 owner；data、
file、prepared 三種 stage 在沒有 bytes 時仍回傳 token。三個保留 active
副本的對照通過。

第一個 initial-green v1 因 FileManager 非 Sendable 而編譯失敗，未進入
測試；原 log／exit／來源均保留。改用不可變 URL 的 descriptor 能力後，
原 red 測試不改的七 cases 全過（0.253 秒）、terminal exit 0、零 issues。
766 份來源只差三個 storage 產品檔，產品自此保持凍結。

## 交易與恢復控制

Reference 控制先讓 GC 取得寫入權，再放行已完成檔案 preflight 的新請求；
獨立 WAL observer 在 GC 交易內讀到零引用，最後確認 missing 不留下 row。
初始 green 後再擴充成同一 repository／不同 repository 連線兩 cases，
證明協調並非只靠單一 actor queue。

三種 stage 各測保留／失去 bytes：在 ingest 後以既有 barrier 暫停；有
active bytes 時正常登錄、commit、讀取精確內容；被未完成檔案移動轉回
quarantine、再被 GC 回收時則不登錄 token。同步等待仍為原 10 秒。

既有刪檔後交錯 fixture 配合交易邊界調整：新 stage 可先準備 active bytes，
SQL 登錄必須等 GC 完成，退休數歸舊 GC（1），另一 collector 為 0；新 staged
upload 尚無 blob row，容量以 staged bytes 記帳。原 token、bytes、容量、
namespace 與新 grace 斷言保留。既有 afterGarbageCollectionFileDelete 故障
仍在交易內：SQL rollback 保留 row，正常 reconcile 可清掉缺檔 index。

## 回歸與建置

FiliconTests 全模組：1135 Swift Testing methods／122 suites，加 16 XCTest，
terminal exit 0、零 issues（50.240 秒；一個外部 live 方法未啟用）。
相關 App：83 methods／七 suites 全過（44.458 秒），保存 84 PNG／hashes。
Core／App 的 766 份來源相同；其他 App suites 未重跑，不將歷史全套結果
計為本批驗收。

解析器原先只計 All tests，未計 filtered run 的 Selected tests，因而漏列
Core 的 16 XCTest；原解析器與輸出保留，僅重解析既有原日誌，沒有重跑或
改測試，且只計 top-level summary，沒有重複累加 nested suites。

在 macOS 26.7／Xcode 27.0／Swift 6.4 環境，以相同凍結來源與獨立
DerivedData 重新建置 Debug／雙架構 Release，並建立全新獨立 ad-hoc Release
package。三份均 build／正式 verify 成功，version 0.1.0、build 1；四個
執行檔簽章、App／XPC entitlements、KaTeX／Mermaid 資源與 deep strict
驗證均通過。

| 建置 | 架構／切片 | Hardened runtime 切片 | Bundle regular files |
| --- | --- | --- | --- |
| Xcode Debug | arm64／4 | 0 | 126 |
| Xcode Release | arm64＋x86_64／8 | 8 | 126 |
| 獨立 Release package | arm64／4 | 4 | 124 |

所有切片的 minos metadata 均為 14.0，不代表已在 macOS 14 執行。三份
bundle 各七語、每語 1822 keys／values，21 組 decoded maps 完全對應來源。
Debug／Release／package 分別有 8／14／6 個 warning lines（含 compiler
重複 echo），來自既有 Optional-to-Any coercion、Keychain deprecated API
與 AppIntents metadata extraction；沒有 build error。

證據位於 `.build/validation/attachment-gc-transaction-` 前綴，App render
使用 `AttachmentGCTransactionappV1`。七份固定 manifests 共 **1283 筆
SHA-256 entries** 核對，包含 766 份來源、red／compile failure／initial
green／Core／App 日誌與結束碼、原 red 測試 snapshot、解析器修正歷程、
84 PNG 與三份 bundle。來源差異證明 red 產品只增加觀測點、原 red 測試
不改即轉 initial green；其後只有上述測試控制擴充，產品未再修改。清單
不以跨批次 glob 或 manifest 自身建立循環雜湊。

## 邊界

這是同一 SQLite authority 下，GC 與經 Lifecycle 驗證的持有者登錄協調。
低層 repository 的無檔案 validator 呼叫、直接的原始檔案改動、不同 index
authority 與同時間值的 transition 身分仍有邊界。實測同一／不同 repository
連線，沒有宣稱已完成獨立 process 實測。

Unlink 不會因 SQLite rollback 而復原；既有 transition／reconcile 負責
故障後重播，未宣稱檔案與 SQL 能共同原子 rollback。沒有 launch／重啟
使用者 App 或 Xcode、改真實帳號／聊天、push 或發版。真人 UI／VoiceOver、
macOS 14 實機、外部帳號／公證仍待；48 項維持 42 歷史 complete、五 partial、
一不適用，整體仍為 partial。
