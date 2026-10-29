# 五項功能收尾清單

2026-10-26 起以完整使用流程安排收尾。48 項矩陣仍為 42 項歷史
complete、五項 partial、一項 NA；本表列出五項的現況、程式工作
與外部驗收，避免把局部可靠性補強當成整項功能進度。

## 剩餘工作

| 項目 | 已有的使用流程 | 本機仍需完成或核對 | 外部驗收 |
| --- | --- | --- | --- |
| UI-04 訊息呈現 | direct／group 的 Markdown、公式、三十類 Mermaid 圖、縮放與原文 fallback；隨附引擎的類型盤點已完成 | 複雜語法選項與排版差異、圖形引擎的硬性資源隔離 | 真人鍵盤／VoiceOver、OS 全螢幕、最低 macOS |
| AGENT-01 代理人管理與記憶 | 建立與管理代理人；八類原生狀態路由已盤點；私人／共享／專案記憶、歷史搜尋、自動整理與 episode；工作流程可先讀全文再帶版本提案改寫；群組文字連結會隨成員與代理設定變更撤銷 | 參考狀態操作的其餘差異，以及其餘群組／mailbox 共用 persona、context 生命週期 | 真實模型的完整管理與記憶流程 |
| AGENT-02 群組訊息 | 群組回覆、引用與討論串、選項問題、安全輸入、圖片／檔案、外部送件及反應；人工私聊節錄分享、獨立文字討論分支，以及人工確認後持續讀取群組文字的成員私聊連結 | 完整 session fork、其他方向的上下文共享及統一 runtime；其餘供應商專用卡片的替代行為需定義 | 真實模型、外部送件及真人互動 |
| AGENT-04 跨代理協作 | 手動與模型委派、核准、固定收件人、優先中止、群組續接、保存與重開；人工訊息草稿及已保存回覆恢復；同本機資料目錄的跨程序代理執行互斥及優先級讓路 | 其他來源與 host 的上下文共享、hidden fallback、跨程序公平順序及跨主機排程 | 真實多代理工作流與跨主機環境 |
| AUTO-03 平台事件 | 既有平台事件篩選、簽章／去重、條件編輯、模型提案核准及本機觸發；Slack 名稱解析核准；可選的 GitHub 分支最新提交 checks／statuses 彙整 | GitHub PR／required-check 與後續檢查排程差異、Slack 可信人類身分目錄、Teams 已登入使用者驗證與後端對接 | 平台帳號、訂閱及事件端到端驗收 |

原版差異沿用既有固定 commit 的核對；[矩陣](PARITY.md)、
[協作紀錄](Agent-collaboration-parity.md)、[圖形引擎](Offline-mermaid.md)
及[記憶快照核對](Memory-snapshot-audit.md)提供具體邊界。
尚未接入 production 的原版 helper 不單獨衍生新功能要求。

私人上下文共享與統一 runtime 是 AGENT-01／02／04 的共同工作，
只追蹤一筆共用工作；已有節錄副本、文字分支，以及人工授權的
單向「群組文字 → 成員私聊」持續連結。其他分享方向仍需界定
對象與撤銷，不能直接合併不同私人聊天歷史。平台事件
缺少可信身分時維持既有拒絕行為。

## 本批流程

### 圖表測試的 Vision 等待上限（2026-10-29）

上次全專案回歸中圖表畫面測試等待 Vision 同步辨識超過三分鐘。
該測試現在在背景執行辨識，最多等待十秒；逾時或取消會明確
失敗，並阻止該測試啟動後續辨識。原本的畫面文字與按鈕斷言
仍保留。這不會強制終止 Vision，也不保證其他測試的 Vision
呼叫不會卡住。

模擬卡住、逾時、取消與一般完成均通過；實際圖表 72 情境與
核准卡負例相關共 6 tests／3 suites 通過。僅調整測試；全專案
回歸與真人驗收仍待。

### 全專案回歸與群組問題測試（2026-10-29）

針對 `f001c5b` 執行不排除項目的全專案回歸。核心 1,239 tests
通過，先前兩組核准卡、外部圖片及群組反應測試也在本輪通過。
群組問題的兩個舊測試仍預期有效回答只需一次模型呼叫；更新
後分別檢查原提問者、提醒只帶 SendMessage，以及關閉不提醒。
群組問題、回覆及工具相關 50 tests／5 suites 通過。

整批在圖表 fallback 測試的 Vision 同步辨識卡住超過三分鐘，
日誌中有一筆尚未輸出完整細節的圖表問題，因此中止該次測試；
獨立重跑該方法 72 情境全部通過，卡住的原因尚未確定。未在
更新後重跑全專案，不能稱完整回歸通過；產品來源未變。

### 核准卡 OCR 回歸修正（2026-10-29）

先前兩組核准卡測試在 App 測試程序中漏讀部分混合中文與英文
的畫面。相同截圖在獨立程序可讀取；測試程序改用中文優先的
雙語辨識後可讀到先前漏掉的網址。測試現在先辨識原圖，必要時
使用雙語、重疊分區及縮放重試；每個標記仍須完整出現在單次
辨識結果中，不向辨識器提供預期文字或使用模糊比對。

112 張原生畫面在更新後的兩次重跑均通過；另驗證完整、缺字、
錯字與實際裁切四類負例／正例，相關核准與送件共 26 tests／
5 suites 通過。這批只調整測試；完整專案回歸、真人操作及最低
macOS 實機仍待，不能據此宣稱整體驗收完成。

### 群組問題回答的發布提醒（2026-10-29）

使用者選擇問題選項或自訂回答後，若原提問代理人只留下非
PASS 私人草稿，現在可在同一回合收到一次受限發布提醒；仍只
提供原有 SendMessage，草稿不自動公開。提醒核對已保存問題、
原提問者、回答 ID 與回答文字；關閉、退休或不相符的問題不
觸發。其他代理人不會因回答文字的 mention 被喚醒。額外模型
回合可能產生費用。

實際 App 先重現選項及自訂回答後沒有公開回覆；修正後群組
問題、圖片、反應與工具相關 72 tests／7 suites 通過，涵蓋
提問前有無圖片、關閉、收件對象與討論串。未使用真實模型或
外部帳號；全新 arm64 Debug build、package verify 與 deep strict
簽章通過。完整回歸與真人驗收仍待，AGENT-04 仍為 partial。

### 群組圖片請求的發布提醒（2026-10-29）

一般群組的當前人工請求包含圖片時，代理人若只留下非 PASS
私人草稿，現在也可在同一回合收到一次發布提醒。提醒只提供
原有 SendMessage，仍遵守現有發布與圖片權限；草稿不自動公開。
純圖片與附文字圖片均適用，問題回答的後續支援見上節；檔案、例行工作和其他
來源仍維持原有限制。額外一次模型回合可能產生費用。

隔離 App 測試先在原版重現六個情境未發布；修正後群組圖片、
回覆、反應與工具相關 65 tests／6 suites 通過，涵蓋三種圖片、
PASS、停止、保存重開及下次訊息不帶舊圖片。未使用真實模型；
全新 arm64 Debug build、package verify 與 deep strict 簽章通過。
完整回歸與真人驗收仍待，AGENT-04 仍為 partial。

### 集中回歸與提醒測試相容（2026-10-29）

在 `a2109a1` 排除兩項已知 OCR 漏讀測試後執行整批回歸；核心
1,238 tests 通過，App 1,056 tests 中有兩個方法失敗，其餘目標
通過。先前修正的 Markdown 任務核取方塊與群組捲動在整批中
通過。兩項外部 live 測試未啟用。

兩個失敗均與近期提醒行為的測試假設不符：圖片測試模型在提醒
回合重用工具 ID，群組表情測試則期待提醒回合仍有表情工具。
更新測試後，圖片在首次及提醒回合均拒絕跨收件重用，原回合的
表情操作與提醒只提供 SendMessage 也分別驗證。首次擴大重跑
發現模型變更影響損壞附件案例，限縮測試重試後相關 38 tests／
5 suites 通過。未修改產品程式；整批未在測試修正後重跑。兩項
OCR 測試的後續修正見上節，仍不能稱完整回歸通過。

### 核准卡 OCR 重驗診斷（2026-10-29）

重跑先前完整回歸失敗的 direct 與 group 核准卡畫面，原有兩組
測試合計仍有 70 個 OCR 漏讀；抽查畫面中的內容可見。測試中
嘗試關閉語言修正、PNG 重新解碼及指定 CPU 均未消除失敗。
以同一張圖重疊分區、要求每個標記完整出現在單次辨識結果，
測試程序內仍有 10 個漏讀；缺字、錯字與截斷負面案例通過。

獨立程序用同樣分區方法讀取該次保存的 112 張截圖，全部標記
均被辨識。兩個程序結果不同的原因尚未確定；試驗程式已撤回，
原斷言未減少。此批沒有產品修正，兩組測試及完整回歸仍未通過。

### 延續回合的工具呼叫 ID（2026-10-29）

模型延續回合若重用先前工具交換中的呼叫 ID，現在會在工具
執行前拒絕，避免重複發布或覆寫原工具活動。一般串流及互動式
工具供應商皆適用；先前呼叫不佔用新回合的工具數額。

工具迴圈、群組、排程與頻道提醒相關 54 tests／5 suites 通過；
另以實際 App 驗證重用 ID 不發布且保留原失敗記錄。初版 App
測試因工作資料夾等待逾時，改用不需資料夾授權的失敗發布後
通過；全新 arm64 Debug build、package verify 與 deep strict 簽章
通過。未使用真實模型或外部帳號，完整專案回歸仍待。

### 外部發布被拒絕後不再提醒（2026-10-29）

外部頻道收件的第一回合若提出發布並被使用者明確拒絕，host
不再為該回合啟動第二次回覆提醒，避免重新要求發布。格式錯誤
等非拒絕的失敗仍維持既有提醒，已發布和取消流程不變。這只
限制 host 的額外提醒，不攔截模型在第一回合自行提出的其他呼叫。

隔離 App 測試先重現拒絕後仍執行第二回合；修正後頻道核准、
提醒及群組工具相關 30 tests／4 suites 通過；全新 arm64 Debug
build、package verify 與 deep strict 簽章通過。未使用真實模型或
外部帳號；完整回歸與外部端到端驗收仍待。

### 外部頻道提醒的停止與委派驗證（2026-10-29）

接續下節工具限制，實際 App 的隔離測試再次確認第一回合仍有
委派與本機寫檔工具，提醒回合只有 `SendMessage`；原有的工具
核准與存取規則仍適用。停止、帳號、連線、綁定或 persona 變更
後，舊的提醒與發布核准不能復活；代理委派仍走各自審核。

四個測試方法共 44 情境通過，含兩個回合的取消與失效、遠端
發布核准及既有／新建 peer。未連接真實帳號或模型；本批僅補
測試，完整回歸和外部端到端驗證仍待。

### 外部頻道回覆提醒的工具限制（2026-10-29）

外部頻道收件後的第二次回覆提醒，現在只提供原有 `SendMessage`；
不再提供委派、本機檔案／程序等其他工具。第一次回合不受影響，
遠端發布仍須原有核准，私人草稿不會自動送出。提醒仍可能產生
額外一次模型費用。

隔離 App 測試先確認舊版提醒暴露 15 個工具；修正後外部頻道、
群組執行及排程共 50 tests／5 suites 通過，並補驗提醒時委派與
本機寫檔均被拒絕。全新 arm64 Debug build、package verify 和 deep
strict 簽章通過；未使用真實模型或外部帳號，完整回歸仍待。

### Markdown 近期變更整合驗證（2026-10-29）

表格資料列、對齊和參考連結的近期變更合併驗證：Markdown 解析、
行內公式、原生畫面及 WebKit 相關測試共 82 tests／5 suites 通過；
全新 arm64 Debug build、package verify 與 deep strict 簽章通過。
受限沙箱首次無法啟動 Xcode workspace，且 WebKit 無法寫入測試
快取，該測試中止；使用系統服務重跑後通過。完整專案回歸、
真人操作、最低 macOS 與真實外部帳號仍未驗收。

### 表格參考定義與相鄰段落（2026-10-29）

同一文字區塊內若有一般說明和獨立成段的單行參考定義，表格
現在可辨識該定義。混合一般文字的段落、程式碼以及可能含原始
HTML 的文字區塊仍不提供定義；原有網址限制和處理量上限不變。

先以前版重現相鄰文字使定義失效，修正後解析器、聊天投影、
公式表格與隔離負例共 27 tests／3 suites 通過。完整回歸、原生
套件建置及真人畫面未重驗；多行定義等其他情況仍待。

### 表格中的參考連結（2026-10-29）

普通與含行內公式的表格現在能使用同一則訊息內獨立、單行的
參考連結定義；定義可在表格前或後，重複標籤採首個定義。連結
仍套用既有 HTTP／HTTPS 安全政策，定義中的網址不自動產生預覽。
程式碼和混合文字段落不提供定義；超出數量或大小上限時保留原
標記，不啟用參考連結。多行及其他位置的定義仍不支援。

解析、共用聊天投影、公式表格及安全負例共 29 tests／3 suites
通過。較廣的測試在沙箱環境等待過久後中止，不算通過；完整
回歸、原生套件建置、WebKit 實際點擊及真人畫面未重驗。

### 沒有直線的表格資料列（2026-10-29）

表格中的單欄資料列即使沒有 `|`，現在也可補上其餘空欄；僅有
跳脫直線的資料列會保留直線文字。空行、標題、清單、引用、
程式碼圍欄、分隔線和公式等仍結束表格；補欄上限及多欄原文
保留不變。依 Markdown 表格語法，連續的普通文字在空行前會成為
單欄資料列。

解析器、行內公式、聊天投影與公式表格相關回歸共 33 tests／
4 suites 通過，新增單欄實際聊天投影測試亦通過。完整回歸、
原生套件建置和真人畫面未重驗；參考連結後續部分支援見上節。

### 表格資料列開頭的連結與標籤（2026-10-29）

先前保守區塊判斷會將 `[Docs](...) | active` 這類以連結開頭的
資料列拆出表格；現在辨識真正的參考連結定義後才終止表格，
`#tag` 也保留為資料列，而實際標題仍終止表格。測試確認一般
HTTP 連結在共用聊天投影中仍需由使用者點擊，且不觸發自動
metadata 請求；未擴大連結權限。

解析器、共用聊天投影與公式表格共 22 tests／3 suites 通過；
完整回歸、原生套件建置和真人畫面未重驗。參考連結後續部分
支援見上節，這不代表完整 GFM 支援。

### 表格資料列與其他區塊的邊界（2026-10-28）

帶有未跳脫直線的短資料列現在不必以直線開頭，也會補齊空欄。
標題、引用、清單或程式碼圍欄即使含有與標題數相同的欄位，
也不再被吸進前一個表格。為避免誤吞內容，對可能的其他區塊
採保守判斷；無未跳脫直線的資料列後續支援見上節，超出欄數
及補欄上限仍保留原文，因此並非完整 GFM 表格解析。

原版程式的短列與區塊邊界案例先重現失敗；修正後解析器與聊天
投影、公式表格相關回歸共 19 tests／3 suites 通過。完整回歸、
原生套件建置及真人畫面尚未重驗。

### Markdown 表格缺少欄位（2026-10-28）

以直線開頭的表格資料列若缺少欄位，現在會補上空白儲存格，
並保留其他列和各欄對齊。自動補欄累計限制為 16,384 格，超過
時剩餘原文保留在表格之外。多於標題欄數的列亦保留原文；沒有
起始直線的短列後續支援見上節。這是有界的部分支援，並非完整
GFM 表格行為。

Markdown 解析及聊天共用投影、公式表格相關測試共 18 tests／3
suites 通過；沒有重跑完整回歸、原生套件建置或真人畫面驗收。

### Markdown 表格欄位對齊（2026-10-28）

表格解析器保存各欄的預設、左、中、右對齊；原生表格和含行內
公式的 HTML 表格都對標題及資料儲存格使用相同設定。HTML 只輸出
固定樣式類別，不把訊息內容當作 CSS。沒有標記的欄位維持左對齊。

Markdown、原生呈現與行內公式相關回歸共 55 tests／4 suites 通過；
抽查離屏原生表格截圖，左、中、右三欄顯示正確。公式表格已驗證
產生的標題、儲存格與固定 CSS，尚未目視驗證其 WebKit 畫面。全新
arm64 Debug build、package verify 與 deep strict 簽章通過。其他表格
語法差異、完整回歸、真人操作與最低 macOS 仍待；UI-04 仍為 partial。

### Markdown 表格分隔線與跳脫直線（2026-10-28）

聊天表格現在接受只有一個以上連字號的分隔儲存格，並保留最後
一格結尾以反斜線跳脫的直線；偶數個反斜線後的直線仍可作為
表格邊界。分隔線每端最多一個對齊冒號，不合法時保留原文。
解析參照 [GFM 表格規格](https://github.github.com/gfm/#tables-extension-)，
欄位對齊的後續支援見上節；其他表格差異仍待。

相關 Markdown、原生呈現與行內公式共 52 tests／4 suites 通過；
先前短分隔線及無效冒號案例在原程式失敗；全新 arm64 Debug build、
package verify 與 deep strict 簽章通過。完整回歸、真人操作與最低
macOS 尚未重驗，UI-04 仍為 partial。

### 查詢頻道狀態後發布回覆（2026-10-28）

群組代理使用內建 `GetChannelStatus` 後若留下私人草稿，現在也能
收到一次受限的發布提醒；提醒回合只有原有 `SendMessage`，不會
再次查詢或委派。狀態工具可能對已設定的服務發出唯讀 profile
請求，核准規則和原有狀態檢查限制不變。私人草稿不自動發布。

先以隔離 App 測試重現未設定 Slack 時沒有公開回覆，修正後通過；
其他記憶／工作流程提醒及頻道狀態、連線生命週期相關測試共
34 tests／3 suites 通過；全新 arm64 Debug build、package verify 與
deep strict 簽章通過。未使用真實帳號或模型；已連線服務的
實際 App 提醒路徑尚未以真實外部服務驗證。額外模型回合可能
產生成本，其餘工具後的 fallback 和完整回歸仍待。

### 查閱後發布群組回覆（2026-10-28）

一般群組純文字人工請求中，代理人若只用內建 `SearchMemory`／
`ReadOwnWorkflow` 查閱，完成後留下未發布的私人草稿，會在原
執行 lane 中收到一次發布提醒。提醒回合只提供原有 SendMessage，
仍須遵守其原有核准與目的地限制；不重新執行查詢或委派。任何
其他非可信查閱工具呼叫、PASS、靜默、已發布訊息或反應都不觸發。這只涵蓋
可信內建查閱工具，不以外部工具名稱或描述推定其沒有副作用。

隔離 App 測試驗證記憶查詢後可發布，以及提醒時嘗試 SendToAgent
被拒絕；群組廣播、核准／拒絕、優先中止、停止、頻道及排程
相關回歸共 70 tests／8 suites 通過。額外模型 pass 可能產生成本；
全新 arm64 Debug build、package verify 與 deep strict 簽章通過。
另以實際 App 測試驗證工作流程查閱後發布及流程資料保持不變。
未使用真實模型；其餘工具後的 fallback、長核准卡 OCR 和完整
回歸仍待。

### Markdown 任務狀態控制項（2026-10-28）

私聊與群組訊息的任務清單使用唯讀 macOS 原生核取方塊，保留
勾選狀態、在地化的輔助使用標籤與說明；點擊不會修改原訊息。
先前 SwiftUI 控制項可見，但目前系統的離屏測試無法從 AppKit
階層檢查其狀態。現在兩種聊天入口均可驗證三個實際控制項的
狀態、停用、點擊前後不變及七語標籤。抽查畫面與先前一致。

相關 Markdown、行內公式與群組回覆共 34 tests／3 suites 通過；
全新 arm64 Debug build、package verify 與 deep strict 簽章通過。
第一版因 SwiftUI 環境覆蓋原生停用狀態而失敗，補上停用後通過，
紀錄保留。真人 VoiceOver、最低 macOS、其餘畫面測試及完整
回歸仍待；UI-04 仍為 partial。

### 群組委派與草稿提醒的交互修正（2026-10-28）

完整離線回歸發現，上一批草稿提醒在來源代理已呼叫委派工具後
仍啟動第二次模型回合，可能重複工具呼叫並使排隊的群組或代理
委派無法繼續。當時只對完全沒有呼叫工具的純文字回合啟動提醒；
後續受限的內建查閱支援見上節。非可信查閱工具即使被拒絕或失敗也不
額外重跑；私人草稿仍不會自動發布。

原版重現核准及拒絕時來源模型都執行兩次；修正後群組廣播、
建立後委派、工具、優先中止及頻道相關聚焦測試共 65 項通過。
首次新增斷言有 Swift async autoclosure 編譯錯誤，修正後的紅燈
才是有效重現。全套因上述失敗提前中止，另有一項多語介面渲染
失敗，原因尚未確認；單獨重驗耗時後中止，不能稱全套通過。
全新 arm64 Debug build、package verify 與 deep strict 簽章通過。

### 群組私人草稿的發布提醒（2026-10-28）

正常群組收到新的純文字人工請求時，若支援工具的成員成功完成
回合、沒有呼叫工具或只使用上述可信內建查閱工具，卻只留下非 PASS 的私人草稿，
host 會在同一代理執行 lane 中提醒一次，讓模型決定是否用原有
SendMessage 發布；草稿不直接公開，也不增加工具權限。明確
PASS、靜默、已發布訊息、反應、其他工具呼叫、停止與工具暫停不觸發提醒。
額外一次模型 pass 可能產生成本。圖片的後續支援見上節；檔案、
問題回答的後續支援見上節；例行任務、其他來源及其他 hidden fallback 保持原有行為；AGENT-04
仍為 partial。

相關群組執行、PASS／反應／停止、優先中止與頻道原流程回歸
通過，並確認私人草稿及提醒不會保存到群組歷史。全新 arm64
Debug build、package verify 與 deep strict 簽章通過；未使用真實
模型。首次反應測試因 fixture 缺少發布生命週期而失敗，修正後
通過；第一個原生建置在補齊附件排除條件前中止，紀錄均保留。

### 本機優先工作佇列與跨程序通知（2026-10-28）

同一 App 中，多個優先工作排在使用者工作之後時，後到的工作
不再因跨程序訊號誤中斷較早的工作；本機佇列保持既有順序。
排隊中的優先工作要等輪到本機執行才通知其他程序，因此不會
提前搶占本機前面的使用者工作。跨程序公平性和不同 host 的
全域先後順序仍未保證，AGENT-04 維持 partial。

先以新測試在前版重現較早優先工作被誤中斷，再修正並通過排程、
群組重送及頻道續接相關回歸；兩個獨立 Swift 程序的中止、清理
與交接也通過。全新 arm64 Debug build、package verify 與 deep
strict 簽章通過。較廣泛的頻道畫面測試因與本次排程變更無關且
耗時而中止，改跑相關路徑；中止紀錄保留，沒有算作通過。

### 分享私聊節錄前編輯文字（2026-10-28）

使用者可以在分享私聊訊息至群組前編輯節錄，刪去不想分享的
文字，再確認群組成員與模型並提出討論要求。原訊息可達
262,144 UTF-8 bytes；超過分享限制時必須自行刪減後才可送出，
不會自動截取或分享未確認的部分。修改過的文字在
群組歷史及模型脈絡中標示為使用者編輯，避免被當成原話；
原聊天不變。空白及超過原有長度限制的節錄不送出，群組或
帳號在確認期間改變時，既有的撤銷檢查仍生效。既有未編輯
紀錄可照常讀取。這是人工確認的一次性文字副本，完整 session
fork、其他持續共享方向及統一 runtime 仍待。

相關 App、保存／重開、群組分支與既有連結回歸通過；七語明暗
預覽及語系檔檢查通過，抽查繁中明色畫面。全新 arm64 Debug
build、package verify 與 deep strict 簽章通過，未使用真實模型。

### 圖表標籤中的換行（2026-10-28）

離線 Mermaid 引擎可能把流程圖標籤換行輸出成 HTML 的 `<br>`，
使原本的 XML 驗證拒絕整張圖。現在會在原輸出無法驗證時，僅
將該固定換行標記轉成 XML 空元素，重新套用完整內容與資源
檢查；顯示時只產生一個換行。腳本、連結、外部圖片及換行元素
內的內容仍拒絕。這改善私聊及群組的多行圖表，不代表所有語法
或圖形引擎硬性資源隔離已完成，UI-04 維持 partial。

先以前版實際引擎重現明／暗兩種外觀退回原文；修正後，包含
多行標籤、複雜圖表、安全負例、私聊／群組畫面與 viewer 生命
週期的相關回歸通過。已抽查明色私聊及暗色群組的 WebKit 圖片；
全新 arm64 Debug build、package verify 與 deep strict 簽章
通過。未執行真人 VoiceOver、最低 macOS 或 Release 驗收。

### 回答本機問題時續用群組脈絡（2026-10-28）

已連結群組的成員私聊，現在從本機選項問題選擇、自訂回答或
略過時，會重新讀取該回合的最新群組文字，再繼續原問題。群組
文字仍是一次有界的暫時快照，不存成私聊訊息或引用位址；回答
不是新工具授權。解除連結後的回答不再讀取；續接期間解除或
變更成員會取消該回合，已保存的人工回答保留。

外部頻道來源的問題卡片仍由原來源專屬續接，即使目的私聊已有
群組連結也不讀取它；credential 卡片、mailbox 與背景排程的
能力不因本次改動擴大。完整 session fork、其他分享方向及真實
模型驗收仍待，AGENT-01／02／04 維持 partial。

實際 App 測試先在原程式重現選項、自訂回答與略過都缺少已
連結快照；修正後這三種回答均帶入最新群組文字，解除連結則
不帶入。續接途中解除或成員變更會擋下晚到回覆，仍保留已保存
的人類回答；另以實際 channel listener 的隔離收件及問題續接驗證，即使
同一私聊有有效連結也不匯入群組文字。新三 methods／七情境、
相關 37 methods／六 suites 全過，包含原本本機問題、群組連結、
背景 routine 與 channel card 測試；未跑全專案或真實模型。
初版 red 測試在記錄缺失後因測試陣列索引越界而中止；修正
測試斷言後，原程式四情境中三種連結回答仍以六項斷言失敗
重現，解除連結情境通過。兩份原始紀錄保留。

全新隔離的 arm64 原生 Debug build、package verify／deep strict
簽章、四個 executable、126 個 bundle files 與七語各 1894 keys
的 bundle maps 均通過；790 份輸入與固定產物指紋於提交前後
核對，未覆蓋上一批建置目錄。這不等於 Release、公證或真人
／外部模型驗收。

### 同一本機資料目錄的跨程序優先級讓路（2026-10-28）

共用資料目錄的新版 hosts 會在優先工作輪到本機執行 lane 時，
透過系統 advisory lock 通知其他 host。同一代理人的背景執行會協作取消，並等
清理完成才釋放原執行鎖；使用者執行不會因此中斷。一般背景
工作在有優先請求時等待，請求取消或程序退出後，系統會釋放
訊號。不同代理人互不影響，帳號切換也會取消尚在登記的請求；
中斷是協作式，無法撤回已完成的外部副作用。

此協定僅適用同一資料目錄及參與此版協定的 hosts，不保證跨程序
FIFO、公平性、其他資料儲存的並行安全或跨主機排程；既有鎖與
訊號檔在 host 執行期間不得刪除或替換。AGENT-04 仍為 partial。

排程、跨程序鎖、群組工具 cleanup 與兩個 App host 的相關測試
通過；另以兩個獨立 Swift 程序執行實際排程器，確認背景取消、
清理及優先請求交接。全新 arm64 原生 Debug build、package
verify 與 deep strict 簽章通過。未執行真實模型或跨主機驗收。
初次測試的輔助程序同步等待卡住後中止；第二次因跨 host 測試
替身未配置工具目錄而有兩個失敗，修正後整組通過，原日誌保留。

### 同一本機資料目錄的跨程序代理執行互斥（前批，2026-10-28）

使用同一資料目錄的新版原生 hosts，會為每個代理人持有穩定的
advisory lock。另一程序的同一代理人必須等待目前執行與 cleanup
結束；不同代理人仍可並行。等待可取消，程序結束或意外退出時
由作業系統釋放鎖。本機 priority 可中止自己 host 的背景工作，
當時尚不能跨程序中止其他 host；後續優先級讓路範圍見上節。

鎖位於資料目錄的 agent-execution-locks，使用 UUID 檔名及私有
權限，不寫入聊天、模型或代理內容；執行期間不得刪除或替換鎖
目錄與檔案。拒絕符號連結、hard link 和非一般檔案，無法建立鎖
時不執行該工作。舊版 host 不參與此協定，不同資料目錄或遠端
主機亦不互斥；此鎖不保證其他應用資料儲存的跨程序寫入安全，
也不代表完整跨程序排程或跨主機排程。AGENT-04 仍 partial。

驗證涵蓋真實第二程序持鎖、程序終止後放行、不同代理人並行、
本機 priority 與等待取消、已取消工作清理完成前保持持鎖，以及
兩個 App host 與不安全鎖檔；新增六 methods／八情境。相關
80 methods／六 suites 全過，原有群組 redrive、mailbox 與
workflow scope 測試保留。首次 focused 的同程序測試先後順序
未固定，導致兩個斷言失敗；固定測試啟動時序後同範圍全過，
初次失敗紀錄保留。

原生 arm64 Debug 增量 build、package verify／deep strict 簽章、
四個 executable 與七語 bundle maps 通過；未連線真實模型或
進行跨主機驗收。這次誤用上一批的 DerivedData 目錄，覆寫了
上一批保存的 Filicon executable；原 build log 與原始雜湊保留，
但舊 bundle 的 126 個雜湊中有一個已無法在該路徑重驗。新產物
另存 byte-for-byte 副本並驗證簽章；Debug XPC 的檔案權限包含
原建置路徑，副本在新路徑的 package policy 檢查會拒絕，不能
把該副本當可直接搬移的 Debug app。驗證前綴為
`.build/validation/agent-process-lock-`。

### 群組文字至成員私聊的持續連結（2026-10-28）

在成員的 bound private chat 開啟 Model settings，選擇自己仍在的
群組，按「確認群組脈絡」，查看來源、接收代理人／provider／model、
目前完整文字及未來內容的分享說明，再按「連結群組脈絡」。保存
只寫明確偏好，不執行模型。Header 顯示來源，可隨時解除。

每次新的本機人工 Send 或本機問題卡回答才讀取目前群組文字，
每回合採固定快照；
最多 40 entries、完整 context JSON 不超過 64,000 bytes，連群組
名稱與省略 metadata 一併計入。唯讀快照不標已讀、不改來源，
不匯入附件、工具、卡片、私人 history、記憶或舊 message handles。
資料以 assistant untrusted context 放在新要求之前，只有真正新
輸入指示本輪；runtime 的引用／反應目錄不加入這份 ephemeral context。

連結保存於有界的 group-context-links.json，只有 IDs、成員與
設定 digest，不保存 persona 本文或聊天全文。重新啟動仍可使用，
之後讀到的是最新群組文字；其他聊天、mailbox、外部收件及背景
routine 不取得能力，saved-facts consent 亦不擴張。

成員、persona／model、reasoning、binding、unique binding 或
visibility 變更會撤銷連結與原確認，包括變更後還原。解除中止
正在使用它的 native turn；原 account／binding／persona／membership
憑證也組合至管理與保存 fence。已分享的舊私聊回覆不因解除而刪除。
保存失敗保持最後已保存的偏好並顯示錯誤；失敗的移除在當前
App 內阻止繼續讀取，須重試完成保存，不能稱已永久解除。

這是單向、有界的群組文字共享，不讀取其他私人 DM，不把所有
host 合併為同一 session。其他方向、完整 fork、hidden fallback、
跨程序與真人／live 模型驗收仍待；AGENT-01／02／04 維持 partial。

### GitHub 已回報 CI 檢查彙整

新增 signed GitHub route 時可選擇彙整模式，指定 github.com 的
單一儲存庫、確切分支與唯讀 token，簽章密鑰及 token 分開保存
於 Keychain，刪除 route 一併移除。未啟用的既有 route 維持
單一 push workflow 的原行為，不自動遷移或連線真實帳號。

簽章通過後，workflow_run／check_suite／check_run 的完成事件，
或 terminal commit status 會查詢已設定分支的 head、check suites、
latest check runs 與 combined statuses。兩次完整狀態須一致，且
最後仍是同一個 branch head；所有已回報來源結束後才產生
ci-passed／ci-failed。中途有失敗但其他來源仍 pending 時亦等待。
沒有 check run／status 或失敗 suite 不產生結果。回傳 runs 的數量
須符合各 suite 的 latest_check_runs_count。neutral／skipped 視為通過；
failure／timeout／cancelled／action_required／stale／startup_failure
視為失敗，包括尚未建立 check run 就失敗的 suite。

API host 固定，拒絕 redirect，每個 response 最多 1 MiB、每類
集合最多 500 筆，依固定 API 路徑每頁最多讀取 100 筆，並核對
分頁連結；不完整、資料變動或 API 錯誤拒絕，不回退
為單一 workflow。讀取失敗不保留 nonce，可由 sender 重試；等待
中的完整狀態則接收但不觸發，須靠最後完成來源的新通知再次查詢，
沒有背景 polling。停止、移除或 disable／enable 後還原 route，
會拒收舊查詢結果。

同 repository／branch／SHA 與已回報 check／status IDs 的邏輯
收據，讓不同 event kind／delivery ID 與重開後的通知不重複執行；
保護範圍沿用 automation history 的保留期。後來新增的檢查或
rerun 可產生新結果。這是已回報狀態的有界彙整，不等於預知未來
檢查、分支保護／required checks、PR CI 或 cloud relay 的排程。
官方 API 與使用方式見 [README](../README.md)。本機驗證結果見
下節；AUTO-03 與整體仍 partial。

### 先讀工作流程再提案改寫

互動中的私聊、群組與人工 mailbox 回合可使用 `ReadOwnWorkflow`，
只傳一個自己的可編輯定義 ID，取得完整名稱、說明、本文、啟用
狀態及 library revision。目錄仍只列 metadata，不自動把所有
本文注入模型；讀取不改檔、不執行、不建立核准或新權限。

改寫可帶 `expected_revision`，限既有 ID 的完整替換。讀取後
任何 library save，包括修改後還原或不相關定義變更，都會拒絕
舊版本提案；核准後的變更繼續由原生 commit revision 擋下。
成功收據重播仍可回報已保存的結果，不重複改寫。未帶版本的
相容入口仍逐次顯示完整 before／after 並核准。

讀取僅接受自己擁有的本機、手動、單提示定義，每 session
最多 16 次，與四次變更額度分開；本文最多 8,000 UTF-8 bytes，
回應 JSON 最多 65,536 bytes，不截斷。來源連結、managed、其他
owner、多步驟及非手動定義拒絕。背景例行任務即使同意讀取
saved facts，仍不取得此能力；外部 host 須明確 opt in。

### 八類原生狀態路由盤點

目前 `update_state` 的可達路由皆經管理 session、個別核准與
native commit，以下記錄當前接線，並非重新取得原版 source 的
完整逐行對照。`CreateAgent`／`UpdateAgent` 為另外兩個工具。

| target | 已接線操作 | 主要界線 |
| --- | --- | --- |
| profile | set | 自身公開名稱／摘要，私人 persona 不由此改寫 |
| memory | write／forget | 自身、明確共享及已加入專案的事實，維持帳號／成員防護 |
| avatar | set／clear | 內建頭像或另經來源／圖片核准的自身頭像 |
| routine | create／update／pause／resume／delete | 自身定義，平台事件限制依原生入口，不因核准建立連線 |
| workflow | write／delete | 自身可編輯定義，完整全文核准；ReadOwnWorkflow 為額外唯讀工具 |
| settings | set | 通知及自身唯一 bound chat 的側欄顯示 |
| channel | disconnect | 自身單一 Slack／Discord 既有連線；狀態查詢另走唯讀工具 |
| project | create／join／leave | 目前帳號、精確 slug 與自身成員關係 |

跨 session 的持續上下文共享、完整 fork 及統一 runtime 仍是
共同剩餘工作；工作流程庫為本機共享內容，不當作私人記憶。

### 隨附圖表引擎的完整類型盤點

固定版本的引擎登記 40 個 parser IDs，將別名合併後為 30 個圖表
家族，另三個為控制／診斷入口。所有家族已有真實私聊及群組的
代表例；這批新增類型也經 figure／viewer 流程，包含 architecture、
radar、treemap、Venn、Cynefin、swimlane、tree view、Ishikawa、
Wardley、event modeling 與四種 railroad 輸入。別名及入口分類見
[圖表目錄](Offline-mermaid.md#bundled-diagram-catalog)。

Architecture 與 Treemap 原先被輸出檢查擋下；本批只增加有界的
巢狀 SVG viewport、有限文字樣式及數字描邊限制。Treemap 補上
隨畫布變色的格線與文字描邊，保留圖表原填色。`info` 的診斷
SVG 缺少 viewBox，維持顯示原文；`---`／`error` 是控制入口。
沒有下載或註冊新外掛、圖示包或引擎版本。此盤點不代表每一種
語法選項、layout 或原版像素排版都已相同。

### GitGraph Sankey C4 與其他圖表

一次核對七類圖表：GitGraph、XY、Sankey、block、packet、Kanban
及 C4 context。GitGraph、Sankey 與 C4 在原產品的兩種外觀都因
輸出檢查而只顯示原文，本批修正後可在私聊、群組及放大預覽
顯示；其餘四類原已能渲染，這次加入完整入口驗證。實際畫面
驗證範圍由十二類擴為十九類。

GitGraph 只增加文字的標準空白屬性，Sankey 使用有限的靜態繪圖
樣式；C4 只接受固定雜湊的既有 48×48 人物 PNG，不接受其他圖片
來源。暗色 C4 的預設關係文字與線條跟隨畫布文字色，節點及
自訂關係配色保留。圖表仍透過原有獨立 SVG 檢查與離線 viewer，
不增加網路、檔案或工具權限；詳見[圖形引擎](Offline-mermaid.md)。

### 模型 Slack 排程的名稱解析與核准

本批已完成模型名稱提案、解析、人工核准、保存與重播的完整
使用流程；解鎖後的 focused 及整合回歸通過，驗證範圍見下節。

受監督的代理人回合可在建立／修改自身排程時提出
`channel: "#design"`。Host 只查目前帳號中屬於提案代理人的唯一
已啟用 Slack 連線，名稱必須精確對應其中一個已設定的頻道 ID。
查無名稱、同名結果或多個可用連線都拒絕，不借用其他代理人、
其他帳號的連線，也不解析使用者名稱。

同一提案最多八個條件，所有名稱共用一次有界目錄讀取，再把
ID 轉回標準條件；單一條件與混合 OR 都經完整人工核准。核准
畫面另外列出「名稱 → ID」與解析來源連線，保存仍是確切 ID，
沒有把名稱別名存進排程或立即執行工作。缺少 channel service
的相容入口維持原先只接受 ID 的契約。

連線設定、connector 或憑證變更會撤銷解析結果；該生命週期
檢查一直保留到 automation 的同步保存，而不只在顯示核准前
檢查。多個條件共用連線時只持有一次對應檢查，保存失敗後會
清除該次的檢查並允許重新核准重試。成功收據重播可使用原名稱
或等價的 ID，不再查目錄或新增第二份排程。

`bySelf: true` 與使用者名稱仍拒絕。這是名稱轉 ID 的提案能力，
沒有新增連線、scope、人類身分證明或放寬既有事件比對規則。

### 手動 Slack 排程的頻道名稱選取

建立或編輯排程的 Slack 條件可選擇目前帳號已啟用的 Slack 連線，
按「查詢名稱」後依名稱搜尋；每筆同時列出名稱與確切 ID，點選
才填入條件欄位。保存仍使用原有 ID 比對規則，不保存名稱別名，
後續改名不會改寫條件；排程不會因查詢或保存而立即執行。

查詢只讀取連線內已設定的 C／G 頻道，最多 50 個設定 ID，重複
ID 只查一次，已封存頻道略過；私人訊息不推定名稱。資料來自
[Slack conversations.info](https://docs.slack.dev/reference/methods/conversations.info/)，
沿用既有 token、HTTPS、redirect 拒絕與 rate-limit 處理。沒有
加入頻道、取得新 scope 或寫入 Slack。缺少讀取權限時仍可直接
輸入 ID，權限的調整由使用者自行完成。

帳號、憑證、連線設定或 connector 變更會拒收仍在等待的結果；
關閉或切換查詢會取消舊請求。同名或相似名稱由使用者依 ID 選取，
不自動猜測。Bot 的認證不是人類身分證明，參見
[Slack auth.test](https://docs.slack.dev/reference/methods/auth.test/)。
手動編輯器仍直接保存選取的 ID。模型的 `#channel-name` 後續已
接上前節的獨立解析與核准流程；bySelf 仍拒絕，ingress 的可信
身分政策保持原先限制。

### 從群組訊息建立討論分支

群組文字訊息的選單新增「在新群組延續討論⋯」。預覽實際帶入
的文字脈絡、來源群組、目前成員與模型；輸入新名稱後按「建立
分支」，才建立新的群組 ID。成員與公開群組目標沿用來源群組，
新群組的訊息列表、未讀紀錄與後續討論獨立，來源群組保持原樣。

脈絡只取到所選訊息，保留最近最多 40 筆可分享文字、entries
JSON 最多 64,000 bytes。每筆沿用文字節錄的 4,000 字／16,000
UTF-8 bytes 上限。較早、超限、工具活動、卡片、例行任務種子與
外部送件紀錄不帶入；預覽顯示實際內容及省略提示。新分支只有
靜態脈絡，等使用者送出新訊息才執行；歷史提及不決定新回應者。

分支可重開，也可在新討論上再次分支；前一層已確認的脈絡會
合併進同一份有界副本。舊 message ID／reply target、反應、圖片、
工具及核准不轉成新群組的互動或授權。這是原生文字討論分支，
持續同步、完整 session 執行狀態 fork 與統一 runtime 仍待完成。

同一份確認只建立一次。取消、帳號／成員／私人模型設定變更後
還原，以及封存成員會讓舊確認失效；保存失敗則整份群組及未讀
紀錄回滾，重新預覽後可重試。

### 私聊文字分享至群組

私聊訊息的「分享到群組⋯」開啟預覽：選擇群組後列出成員及其
模型、完整節錄與來源聊天標題，再另外輸入希望群組執行的要求。
按「分享並討論」才保存並開始群組回合。來源只接受已完成且可見
的 user／assistant 文字，最多 4,000 字／16,000 UTF-8 bytes；超限
不截斷。帶核准或安全輸入卡片的訊息不能作為分享來源。

副本與新要求分開保存。附件、推理、工具紀錄及私人記憶不複製，
模型不能藉此讀取來源聊天。節錄中的 @提及不參與成員路由，只有
新要求的提及決定本輪回應者。副本會保留在群組歷史，未來成員
也可看到；來源聊天後續編輯或刪除不會修改已確認的文字副本。

取消、帳號切換、成員變更後還原、私人設定變更後還原與成員
封存會讓舊確認失效。最終保存仍持有原帳號、成員及模型生命週期
憑證，同一份確認只保存一次。這是人工單段分享，持續 context
同步、完整 session fork 與統一 runtime 繼續列為剩餘工作。

### 人工訊息的已保存回覆恢復

Agents → Messages 的「恢復已保存回覆」只處理已開始且已結束的
原人工訊息。Host 核對目前帳號、原 mailbox 參與者、canonical
publication 與收件人的唯一既有聊天，按原訊息 ID 補回缺失回覆。
包含明確 SendMessage 及無工具模型的 final publication，不把
未發布草稿或錯誤文字當成回覆；不建立私人 context 或重跑工作。

這是保存成功但畫面寫入失敗後的人工恢復入口，不自動重播。
原聊天隱藏、刪除、歧義、已退休或缺少原 context 時拒絕；附件
仍驗證已保存 bytes，損壞不補入。原帳號、Stop、persona 與唯一
binding 憑證保留至同步保存，變更後還原不復活舊恢復請求。
已存在的回覆保持原樣，同一筆恢復可重試且不重複新增。

新增六 methods／33 情境通過，包含真正保存成功但投影失敗後的
重啟、文字／圖片／無工具模型回覆、重複恢復及拒絕案例。最後
相關 **1309 methods／138 suites，加 16 XCTest** 全過、零 issues；
一項外部 live 測試未啟用。範圍為 core、agents 與五組相關 App
suites，沒有重跑整份 App suite。七個雙程序生命週期情境的
14 個 worker／125 個 artifacts 亦已核對。

最後相關回歸保存 133 PNG，含七語恢復操作的 14 張明暗畫面；
繁中明色及法文暗色已抽查。777 份輸入自 focused v4 保持凍結。
初次 Debug 建置後新增原生擁有者／隱藏變更的即時撤銷，因此
最後來源另做增量 arm64 Debug 建置、deep strict 簽章、四個
executable、資源及七語各 1863 keys 的 bundle maps 驗證，均通過；
沒有重建 Release 或獨立 package。

證據前綴為 `.build/validation/manual-reply-recovery-`。最初鎖定
時的受保護檔案讀取失敗、fixture 日期精度／圖片色彩警告，以及
重啟 fixture 未走 Messages 頁快照重載的失敗日誌保留；原版面、
檔案保護及完整資料比對仍在。binding ABA fixture 改走原生 host
的已載入聊天變更，並補即時撤銷與 legacy／原生隱藏案例；憑證
只涵蓋原 host／repository 生命週期，不保證獨立 repository 或
跨程序的 ABA 偵測。真人／VoiceOver 與 Release／公證仍待；這不
取代跨 session 上下文共享或統一 runtime。

### 人工訊息草稿恢復

「人工送出代理人訊息 → 失敗或中止 → 重啟 → 檢查草稿 →
重新送出」已接線。Agents → Messages 的「重用為草稿」帶回原先
輸入的文字、圖片、收發代理人與優先順序；使用者清空現有草稿後
才可使用，並在再次按 Send 時建立新訊息。已保存的回覆與既有
工作結果保留，畫面提醒先前的工作可能已產生變更。

恢復入口限當前帳號的原人工訊息，兩名代理人須仍可用。模型
委派、完成的訊息與問題／安全輸入回答不會成為重試來源。讀取
草稿不寫入 mailbox、不標成已讀、不執行推論；帳號切換後原草稿
憑證失效，切回也須重新取得。圖片在正常 Send 入口再次檢查。

## 驗證與完成判定

- 開發中執行受影響的流程測試；一批功能收尾時集中跑整合回歸。
- 依改動選擇建置檢查，封裝或架構未變時不固定重建三份產物。
- 每批報告已完成的使用流程、仍缺的功能與所需外部條件。
- 測試數量、雜湊數量與提交次數作為驗證資料，功能清單另行記錄。

新版本的外部驗收與發佈，和歷史版本已通過的驗收分開記錄。
完成條件仍以[完成驗收入口](Parity-completion-audit.md)與原需求為準。

## 持續群組文字連結驗證（2026-10-28）

新增九 methods／30 cases，包含真實 private Send、群組新內容、
保存重開、解除與晚到回覆拒絕、帳號／成員／persona／binding／
reasoning／duplicate binding 的變更防護，以及兩種 memory consent
下的實際背景 routine 不讀連結。資料層另核對失敗保存／移除保持
原偏好、50-link 上限、錯誤狀態及完整 JSON 的 64,000-byte 邊界。

最後相關 scope 涵蓋 379 methods／35 suites，其餘通過，唯一
既有 unread sidebar 畫面初次逾時；該 command exit 1 保留。
同一凍結來源的完整十-method GroupReadAppTests 補驗全過，
未改時限、fixture 或斷言，初次根因仍未證實；補驗不重複加入
方法總數。首輪 427 PNG、補驗 14 PNG，新確認表單為七語明暗
14 張，繁中及法文已目視。精確失敗歷史見[完成驗收入口](Parity-completion-audit.md)。

第一份原生 Debug 建置完成後，最後補齊「尚無新訊息的文字
分支」之繼承 context 名稱與完整大小限制；最終只改一份產品
來源與兩份既有測試，其餘 784 份輸入保持一致。最終 focused-v7
的九 methods／三 suites／30 cases 全過，427＋14 張先前相關
畫面另保留，最終新確認表單再保存 14 PNG。前面的 379-method
scope 不當作這個最後小修之後的完整回歸。

最終原生 arm64 Debug 增量 build、package verify、deep strict
簽章、四個 executable 的 arm64／最低 macOS 14.0，以及 126
bundle files 已通過核對；七語各 1894 keys、零缺漏，source／
bundle decoded maps 一致。提交前另重驗現有 package 與七語
目錄，沒有再建置或改產品來源。787 份最終輸入、451 份產品／
建置輸入、先前 441 張與最終表單 14 張畫面的固定指紋均保留，
提交前後依同一份 inventory 核對。後續 2026-10-28 跨程序
建置誤用此 DerivedData，已覆寫當時 bundle 的 Filicon executable；
原始建置紀錄及雜湊仍保留，舊 bundle 在原路徑已無法完整重驗。

本批只驗證上述有界單向入口，不把相關 scope／重跑通過當作
全專案或完整 parity；沒有 launch 使用者 App、修改真實資料，
或執行 Release／公證與外部模型驗收。

## GitHub CI 彙整驗證（2026-10-27）

新增 13 methods／68 parameter cases，走完整 signed webhook、
fake HTTP、排程執行與保存重開；核對等待、錯誤重試、跨事件
去重、新 rerun IDs、缺少子檢查、startup failure、過期 head、
route ABA／Stop、憑證分開保存與刪除。原非 CI 及未配置路由
保留，沒有向真實 GitHub 發出請求。

最後同 scope 的 related-v2 **167 methods／16 suites** 全過、零
issues（core 124／8、automations 16／3、App 27／5），保存
224 PNG，其中新表單 28 張。最後繁中明色、法文暗色窄版已
抽查；七語各 1879 keys 零缺漏，bundle decoded maps 相符。

同一凍結來源的一次 arm64 原生 Debug build、package verify、
deep strict 簽章、四個 executable 的 arm64／minOS 14.0、126
bundle files 與資源檢查均通過。784 份輸入與 450 份產品／建置
輸入保持一致；不重建 Release／standalone package，不 launch
使用者 App，也不把這批相關測試當成全專案／live 驗收。

證據前綴 `.build/validation/github-ci-`，fixed manifests 與結果
在提交前後核對。focused 編譯／日期 fixture 及 related 舊文案
斷言失敗保留，修正與精確 scope 見[完成驗收入口](Parity-completion-audit.md)。
這關閉原生可選的已回報 CI 彙整流程；其餘 GitHub／Slack／Teams
功能與外部驗收仍按剩餘清單追蹤，AUTO-03 維持 partial。

## 工作流程檢視與版本改寫驗證（2026-10-27）

新增六 methods／39 情境，涵蓋 8,000-byte 完整本文、錯誤型別／
owner／來源回合、非手動與多步驟拒絕、並行讀取的 16 次上限，以及
讀取不耗用四次明確核准變更。讀後定義修改後還原、不相關
library edit、核准前後變更、成功收據重播及重新讀取後重試皆保留。

App 透過真正的群組、bound direct 與人工 mailbox 入口，各走
同一組核准／拒絕／Stop／帳號／核准前後變更，完整舊／新本文
在核准中可見，read 階段不產生核准或寫入。既有背景例行任務
測試另確認，不論是否允許 saved facts，都沒有 ReadOwnWorkflow。

最後相關 **1340 methods／138 suites，加 16 XCTest** 全過、零
issues：core 1205／126、agents 57／8、App 78／4。一項外部 live
未啟用，保存 413 PNG，包含既有七語完整定義核准；七個雙程序
情境／14 個 worker 的 125 個 artifacts 亦核對。

一次 arm64 Debug 建置、deep strict 簽章、四個 executable、
資源與七語各 1867 keys 的 bundle maps 通過。最後補正新增
App 測試的執行紀錄路徑為正式的 `runs.json`，同一方法的
18 cases 重跑確認沒有執行，不重複計入方法總數。最終 781
份來源指紋已核對，474 份產品／建置輸入未變，沿用該次原生
產物，沒有再重建或重跑全份 App suite。

證據前綴為 `.build/validation/workflow-inspection-`。此批完成
先檢視再提案改寫的互動流程與當前八類 native 路由盤點；真實
模型、Release／公證、其餘參考操作及共用 context 仍待，AGENT-01
與整體 partial 不變。

## 圖表類型目錄與 Architecture Treemap 驗證（2026-10-27）

從固定引擎的實際 registry 取得 40 IDs，測試將它們精確對應至
30 個家族及三個控制／診斷入口。兩條真實聊天路由各 36 個
參數案例，均涵蓋全部 30 家族、必要別名及原文 fallback；新增
類型也經原生 figure／viewer。這完成隨附版本的類型盤點，不
宣稱所有語法選項或配置均相同。

在產品仍為 `fcce403`、474 份產品／建置輸入不變時，formal red
32 個 cases 重現 Architecture／Treemap 在明暗兩種外觀的四個
unsafeOutput issues。修正後原案例全過；新增六 methods／62
情境，既有兩個 App methods 另增加 47 cases。最初探查誤把
railroad 不顯示的 title 當作可見文字，以及將無 viewBox 的
info 當作有效圖形，該 14-issue 日誌與後續正式 red 分開保留。

最後相關 **167 methods／22 suites** 全過、零 issues：rich
content 104／14、App 63／8，保存 383 PNG。確認巢狀圖示在
viewer 的實際尺寸、明暗 Treemap 格線／文字描邊及既有危險
資源、取消與縮放行為。30 類的實際路由案例另依 registry 分類
核對，沒有把 parser 別名重複算成新家族。

779 份輸入自最後 focused v3 凍結。同一來源的一次 arm64 Debug
建置、deep strict 簽章、四個 executable、資源與七語各 1863
keys 的 bundle maps 驗證全過；沒有重建 Release 或獨立
package。證據前綴為 `.build/validation/mermaid-catalog-`。
複雜語法、排版、硬性資源隔離與真人／VoiceOver／最低 macOS
仍待驗收，UI-04 及整體 partial 不變。

## Mermaid 圖表擴充驗證（2026-10-27）

在產品仍為 `4e76407` 時，七類／明暗共 14 個 engine cases 重現
GitGraph、Sankey、C4 的六個 unsafeOutput issues；其餘四類通過。
474 份產品／建置輸入在 red 期間保持不變，raw SVG 亦保留。
修正後相同案例全過，新增的靜態屬性、固定圖示與拒絕邊界共
六 methods／44 cases，另將兩個 App methods 擴充 21 個 cases。

最終相關 **161 methods／21 suites** 全過、零 issues，包含
rich content 98／13、App 63／8；保存 263 PNG。真實 direct／group
涵蓋十九類，新增七類亦走 figure／viewer 流程，並保留七語控制項、
危險輸出 fallback、取消、縮放及舊 callback 的測試。目視發現
C4 暗色預設關係標籤對比不足後補 CanvasText 適配，最後畫面及
computed style 重驗通過；也確認既有 PNG 在 viewer 真正解碼。

778 份輸入自最後 focused v3 凍結，一次 arm64 Debug 建置、
deep strict 簽章、四個 executable、資源與七語各 1863 keys 的
bundle maps 通過。本批沒有重建 Release 或獨立 package，沒有
啟動使用者的 App 或操作真實帳號。

證據前綴為 `.build/validation/mermaid-grammar-`，保留 red、初次
green 與暗色對比修正前後的資料。其餘圖形語法、原版排版差異、
硬性 CPU／記憶體隔離與真人／VoiceOver／最低 macOS 驗收仍待，
UI-04 及整體 partial 不變。

## 模型 Slack 頻道名稱提案驗證（2026-10-27）

新增九個 methods／40 情境，包含單一與混合 OR 的建立／修改、
完整原生核准、拒絕、取消、帳號切換、設定／憑證／connector
變更、保存失敗後重試，以及名稱／等價 ID 的成功收據重播。
查詢與提案未寫入 Slack、未立即執行排程，保存只保留標準 ID。

最後相關 **1339 methods／141 suites，加 16 XCTest** 全過，零
issues；一項外部 live 測試未啟用。範圍包含 core、channels、
automations 與六組相關 App suites，沒有重跑整份 App suite。
七個雙程序生命週期情境／14 個 worker 另核對 125 個 artifacts，
12 份正常回報確認已解鎖，另兩個 holder 按情境預期終止。

保存 252 PNG，含七語核准的 14 張明暗畫面；繁中明色與法文
暗色已抽查。776 份產品／建置／測試輸入自最後來源凍結；一次
arm64 Debug 原生建置、deep strict 簽章、四個 executable 與資源
驗證通過，七語各 1860 keys 的 decoded maps 與來源相同。

證據前綴為 `.build/validation/slack-routine-name-`。初版編譯錯誤
及 focused v1 的五個受保護 channels.json 重讀失敗日誌保留；
當時系統回報已鎖定。解鎖後同一凍結來源的 focused v2 與相關
回歸通過，檔案保護及斷言不變。測試使用離線 connector，真實
Slack 帳號、真人操作／VoiceOver、Release／公證仍待驗收。

## Slack 頻道名稱選取驗證

新增八 methods／29 情境，涵蓋實際 HTTP 請求只查設定內的頻道
metadata、去重／已封存略過、錯誤與權限不足、查詢不改檔或送件、
帳號／設定／憑證／connector 變更與取消的晚到結果，以及選取後
建立／編輯／重開仍保存確切 ID，沒有執行排程。

最後相關 **224 methods／19 suites** 全過、零 issues，範圍為
頻道、automations、平台事件與排程編輯器，沒有另跑整份 App
suite。保存 238 PNG，含七語查詢控制項的 14 張明暗渲染；已抽查
繁中明色與法文暗色。774 份輸入保持凍結，一次 arm64 Debug
原生建置、簽章／資源驗證與七語各 1855 keys 的 bundle maps 全過。

證據前綴為 `.build/validation/slack-name-`。早期 Swift 編譯器在
測試 macro 串接時的 assertion、巢狀 macro 與 fixture 缺參數的
失敗日誌保留；改為明確分步表達式及補齊參數後，focused v4
與相關回歸通過。測試使用離線 HTTP／connector fixture，未使用
真實 Slack 帳號；真人操作、平台端到端、Release／公證仍待。

## 群組討論分支驗證

新增六個 methods／18 情境，涵蓋有界歷史、只取到所選訊息、原群組
不變、新群組保持閒置、重開與再次分支、只由新要求決定回應成員，
以及取消／帳號／成員／私人模型設定變更與保存失敗的處理。

最後相關回歸加節錄分享補跑共 **1345 methods／144 suites，加
16 XCTest** 全過：core 1193、agents 57、App 95；兩項外部 live
測試未啟用。兩組 App 方法互不重複，補跑包含前批節錄分享的
全部四個 methods。
保存 287 PNG，含七語分支脈絡的 14 張明暗渲染，已抽查繁中明色
與法文暗色；真人點擊與 VoiceOver 仍列於上表。

772 份產品／建置／測試輸入自 focused v3 後保持不變。同一來源
的一次 arm64 Debug 建置、deep strict 簽章、四個 executable、
離線資源與七語各 1847 keys／values 的 bundle maps 全過；本批
未重建 Release 或獨立 package。證據前綴為
`.build/validation/group-fork-`；早期 fixture 的未知提及、Date
codec 精度及 helper 名稱遮蔽失敗日誌保留，修正後正常回歸通過。

## 私聊文字分享驗證

新增八個 methods／24 個情境，含七語預覽的 14 張明暗 PNG。
驗證預覽不保存或推論、確認只生效一次、原聊天不變、僅新要求的
提及決定回應者、重開後節錄仍可供後續群組回合參考，以及取消、
帳號／成員／私人設定變更和儲存失敗時不留下部分分享。

最後相關回歸 **1339 methods／142 suites，加 16 XCTest** 全過：
core 1190、App 92、agents 57；兩項外部 live 測試未啟用。保存
273 PNG，抽查繁中明色與法文暗色預覽；真人點擊與 VoiceOver
仍列於上表。770 份產品／建置／測試輸入自最後回歸凍結。

同一份來源的一次 arm64 Debug 原生建置、deep strict 簽章、四個
executable 與離線資源驗證通過；七語各 1838 keys／values 的
bundle decoded maps 與來源相同。本批未重建 Release 與獨立
package；最低 macOS 實機及外部帳號驗收仍依上表安排。

本批日誌使用 `.build/validation/chat-excerpt-` 前綴。初版 closure
轉接編譯錯誤與測試未載入聊天的失敗日誌保留，修正後 focused v3
及最後相關回歸通過，測試的隔離與完整資料比對維持原要求。

## 人工訊息草稿恢復驗證

新增四個 methods、16 個情境驗證原人工來源、重啟後讀取不改檔、
重新送出使用新 message／chain、舊結果保留、帳號切換後草稿失效、
已封存代理人／退休 origin 拒絕，以及圖片毀損時不入列或推論。
最後相關回歸為 **1276 methods／136 suites，加 16 XCTest**，全部
通過：core 1186、agents 57、App 33；一項外部 live 測試未啟用。

本批只做一次新的 arm64 Debug 原生建置，package verifier、deep
strict 簽章、四個 executable 與七語各 1826 keys／values 全過。
使用原生最低版本 metadata 14.0；真人點擊、VoiceOver 與最低
macOS 實機驗收仍依上表安排。

開始實作前，以 `b0143de` 同一組 766 份輸入完成一次無 filter
整批基準回歸：**2532 methods／272 suites，加 135 XCTest** 全過，
兩項外部 live 測試未啟用。這是新增功能前的基準，新增後的結果
以上述相關回歸為準。日誌分別使用 `.build/validation/` 下的
`parity-functional-closeout-` 與 `agent-message-draft-` 前綴。
