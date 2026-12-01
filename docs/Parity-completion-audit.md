# 完成驗收入口（2026-09-27）

## 2024 MCP HTTP＋SSE 相容傳輸（2026-11-10）

先前 `legacySSE` 設定實際仍只使用單一 POST 端點，無法連線至 [2024 HTTP＋SSE 規範](https://modelcontextprotocol.io/specification/2024-11-05/basic/transports) 的伺服器。現在仍先保留原有 2025 Streamable HTTP 初始化；收到 400／404／405 才開啟舊版 SSE，讀取 `endpoint` 事件後，將訊息 POST 到該端點，並在同一 SSE 串流接收 JSON-RPC 回覆。401／403 與不安全轉址不會觸發回退。舊版初始化宣告 `2024-11-05` 與空能力；沒有宣告或處理表單、sampling 或 roots，未支援的伺服器請求回覆錯誤。2025 傳輸路徑的既有能力保持不變。

伺服器提供的 POST 端點必須安全且與原 SSE URL 同來源；兩端均拒絕轉址，憑證不送往其他來源。共用串流上的客戶端請求序列化，串流事件與伺服器請求有界；ping 獨立回覆，取消先到時在讀取回呼同步撤銷尚未交接的 ping 回覆。請求須等 POST 接受及相符的串流回覆，錯誤、逾時、取消或串流中斷會退休連線；已交接的遠端動作可能結果未知。SSE GET 認證失敗可在來源與權限有效時更新並重試一次；唯讀 POST 的重試使用新的串流 ID，忽略已退休 ID 的遲到回覆，工具呼叫不自動重放。每連線最多保留 256 個退休 ID，超出時停止而非無限累積。

`filicon-http-plus-sse-refresh-red.log` 與 `filicon-http-plus-sse-post-refresh-red.log` 分別重現 SSE GET 與唯讀 POST 不更新過期憑證；`filicon-http-plus-sse-compile-v1.log`、`focused-v1.log`、`focused-v4.log`、`focused-v11.log` 為開發中的編譯失敗，不計為通過。`filicon-http-plus-sse-mcp-v1.log` 曾因測試伺服器回覆 405 前未讀完請求本文，造成重用連線的 HTTP 501；替身已修正，該輪不計為通過。`filicon-http-plus-sse-focused-v14.log` 的 22 項 XCTest 通過，含真實 URLSession／隔離 loopback 伺服器、工廠與服務的工具和資源讀取、來源及憑證檢查、重試 ID、舊回覆、ping 取消及佇列取消。Loopback 原測試另連續十輪通過；服務與資源路徑加入後的最後完整回歸另列。這些是本機替身，非真實第三方服務驗收。

`filicon-http-plus-sse-mcp-final.log` 的 331 項 MCP XCTest 與 74 項相關 Swift Testing 通過；`filicon-http-plus-sse-repeat-{1,2,3,4,5}.log` 的 22 項新測試連續五輪通過，包含服務與資源路徑。完整回歸及建置另列。

`filicon-http-plus-sse-full-v1.log` exit 0：各 bundle 共 3,041 項 Swift Testing 通過、7 項選擇性真實 Codex 測試略過，XCTest 零失敗；另有 6 筆原因未確認的 Core Data XPC 診斷。略過項目不作外部服務驗收。

`filicon-http-plus-sse-release.log` 的 Release 建置及 `filicon-http-plus-sse-native.log` 的未簽章 Xcode Debug 建置成功，後者確認兩個新傳輸檔案已編譯。`filicon-http-plus-sse-package.log` 與獨立 `filicon-http-plus-sse-package-verify.log` exit 0，隔離 `.build/validation/MCPHTTPPlusSSE2026/Filicon.app` 的四個執行檔、離線資源、app／XPC entitlements 與 deep strict 簽章通過。此為 Debug／ad-hoc 套件，沒有啟動，不是正式簽章、公證或乾淨安裝；既有編譯淘汰警告仍存在。

此批只針對明確設定 `legacySSE` 的帳號回退，不代表所有 Streamable HTTP 設定自動探索 2024 SSE；舊 SSE 的互動表單與主動客戶端取消通知仍未實作。舊版共享串流無法可靠證明伺服器請求屬於哪次呼叫，因此不能把它靜默當作已核准的表單。正式簽章、公證、乾淨安裝及真人無障礙與真實服務仍待驗收。

## MCP 帳號資源瀏覽（2026-11-10）

伺服器帳號設定新增「瀏覽資源」視窗，使用者明確選取資源後才讀取；文字與 Base64 二進位內容可預覽並由使用者複製，內容不會自動送進對話或寫入檔案。超過 100,000 字元的內容只顯示前段，複製仍包含完整內容。需要確認時，該讀取的表單顯示在同一個視窗，沿用欄位驗證與過期機制；舊版 stdio 的表單關聯仍只能推定，畫面明示此限制。

清單按頁在實際 I/O 邊界核對帳號、工作階段、設定版本與權限，最多 1,000 項／4 MiB；關閉、權限改變或設定退休會使未交接的讀取與表單答覆失效，已交接的遠端動作無法撤回。視窗使用獨立識別，不綁定或修改對話；切換資源及多視窗不共用表單或結果。自訂連線須遵守新的 guarded 清單與互動讀取契約，否則拒絕操作。

`filicon-resource-browser-focused-v1.log` 的截圖測試因透明背景而無法辨識；`v2.log` 另顯示英文視窗錯用系統語言，均不計為通過。視窗改用自己的 locale 後，`filicon-resource-browser-focused-v5.log` 的 13 項資源 XCTest 及 25 項相關 App Swift Testing 通過，包含設定模型入口、表單、內容、不同視窗、權限撤銷及分頁交接；英文與繁中清單、英文表單與結果已用隔離 hosting view 目視檢查。七語各 1,956 個字串、0 missing；尚未驗證實際點擊設定按鈕、真人 VoiceOver 或真實服務。完整回歸與建置另列。

`filicon-resource-browser-full-v1.log` 在發現空資源完成後缺少提示時由操作者中斷（exit 130），不計為完整回歸；現已加入完成狀態與空內容提示，`filicon-resource-browser-focused-v6.log` 的 13 項資源 XCTest 與 26 項相關 App Swift Testing 通過，空結果提示也已用 hosting view 檢查。`filicon-resource-browser-localization-final.log` 七語各 1,957 字串、0 missing。最後來源完整回歸與建置另列。

`filicon-resource-browser-full-v2.log` exit 0：各 bundle 共 3,041 項 Swift Testing 通過、7 項選擇性測試略過，XCTest 零失敗；另有 6 筆原因未確認的 Core Data XPC 診斷。略過的真實 Codex 測試不作外部服務驗收。

`filicon-resource-browser-repeat-{1,2,3,4,5}.log` 的 13 項資源 XCTest 與 8 項 App Swift Testing 連續五輪通過。`filicon-resource-browser-release.log` 的 Release 建置及 `filicon-resource-browser-native.log` 的未簽章 Xcode Debug 建置成功，後者日誌確認新瀏覽視窗 source 已編譯；既有淘汰警告仍存在。

`filicon-resource-browser-package.log` 與獨立 `filicon-resource-browser-package-verify.log` 均 exit 0；全新隔離 `.build/validation/MCPResourceBrowser2026/Filicon.app` 的四個執行檔、離線資源、app／XPC entitlements 及 deep strict 簽章檢查通過。此為 Debug／ad-hoc 套件，沒有啟動，不代表正式簽章、公證或乾淨安裝。預設 `legacySSE` 傳輸目前仍未啟用表單能力；真實服務、實際點擊入口及真人無障礙操作仍待驗證。

本節取代下方歷史紀錄中「App 沒有資源挑選與表單入口」的描述；目前資源只在設定視窗中瀏覽，尚未提供直接附加至對話的流程。

## MCP 資源讀取與多輪互動（2026-11-10）

`filicon-resource-read-red.log` 重現兩版協定的標準資源內容缺少工具內容使用的 `type` 欄位時，原讀取程式會拒絕合法結果。現在依資源的 `uri`、`text` 或 Base64 `blob` 解析，保留文字與二進位內容，不再靜默截斷；格式不符、超過 1,000 項或結果編碼超過 4 MiB 時回報錯誤。多個資源內容各保留其 URI 與 MIME 類型。協定依據：[2025 資源](https://modelcontextprotocol.io/specification/2025-11-25/server/resources)與 [2026 資源](https://modelcontextprotocol.io/specification/2026-07-28/server/resources)。

`filicon-resource-read-red-v2.log` 另重現新版資源讀取收到 `input_required` 時被當成缺少內容的錯誤。現可依 [新版多輪請求](https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/mrtr)保留 URI、原樣狀態及獨立新請求 ID 繼續；需要使用者輸入時，呼叫端必須提供綁定原讀取的處理器及權限，沒有處理器則明確拒絕。服務介面在設定更動、取消或授權撤銷時阻止尚未交接的重試與遲到結果；已交接的遠端行為無法撤回。App 目前沒有資源挑選與表單入口，`prompts/get` 也尚未實作，不能視為整體資源／提示功能完成。

`filicon-resource-read-focused-v3.log` 的 15 項資源及 HTTP 協商 XCTest 通過，含兩版標準內容、格式及大小限制、實際 stdio 子程序、HTTP 測試載入器、多輪互動、撤銷與服務設定移除。`filicon-resource-read-mcp-v1.log` 是最後一次服務層回傳檢查與正向服務測試加入前的 MCP 回歸；完整回歸與建置另列。這些均為隔離替身，不等於真實服務驗收。

`filicon-resource-empty-red.log` 重現空 `inputRequests` 被誤認成必須取得表單處理器；現在空集合回送空 `inputResponses`，非空集合仍需實際處理器。`filicon-resource-read-full-v1.log` 在發現此缺陷後由操作者中斷（exit 130），不計為完整回歸。

最後來源的 `filicon-resource-read-mcp-final.log` 有 307 項 MCP XCTest 與 66 項相關 Swift Testing 通過。`filicon-resource-read-full-v2.log` exit 0：各 bundle 共 3,033 個 Swift Testing 通過、7 個選擇性測試略過，XCTest 零失敗；另有 6 筆原因未確認的 Core Data XPC 診斷。略過的真實 Codex 測試不是外部服務驗收。

`filicon-resource-read-repeat-{1,2,3,4,5}.log` 的 16 項資源與 HTTP 協商 XCTest 連續五輪通過。`filicon-resource-read-release.log` 的 Release 建置與 `filicon-resource-read-native.log` 的未簽章 Xcode Debug 建置成功，既有淘汰警告仍存在。這些不等於正式簽章、公證、乾淨安裝、真人無障礙或真實服務驗收。

## MCP HTTP 呼叫完成後的表單（2026-11-10）

`filicon-http-lifecycle-red.log` 重現舊版 HTTP 工具已回傳最終結果，等待使用者輸入的表單卻使呼叫持續阻塞。現在收到經檢查、ID 相符的最終 SSE 回覆時，會原子地撤銷尚未決定的表單，並在有限時間內盡力回覆取消；已決定並開始送出的回覆仍受原授權及工作階段圍欄約束。遲到的處理器結果不會送出；無法召回已交接的外部效果。無效的最終回覆會失敗並取消等待中的處理器。重複伺服器請求 ID 仍依本串流的已見集合拒絕，工作階段跨串流的完整唯一性尚未驗證。

`filicon-http-lifecycle-focused-v2.log` 觸發 Swift 編譯器在測試巨集後直接呼叫閉包時的內部 assertion，該輪不計為通過；拆開測試表達式後 `filicon-http-lifecycle-focused-v3.log` 的三個傳輸層案例與 18 個 App 案例通過，涵蓋處理器不配合取消、已決定的回覆、錯誤結果 ID、畫面撤除與過期表單不能提交。`filicon-http-lifecycle-mcp-v1.log` 的 293 個 MCP XCTest 與 65 個相關 Swift Testing 通過；該輪早於新增兩個傳輸層與一個 App 案例。以上均為隔離替身，完整回歸及建置結果另列。

`filicon-http-lifecycle-full-v1.log` exit 0：各 bundle 共 3,033 個 Swift Testing 通過、7 個選擇性測試略過，XCTest 零失敗；另有 6 筆原因未確認的 Core Data XPC 診斷。略過的真實 Codex 測試不能算作外部服務驗收。

`filicon-http-lifecycle-repeat-{1,2,3,4,5}.log` 的三個新增傳輸案例與 App 表單案例五輪均通過。`filicon-http-lifecycle-release.log` 的 Release 建置與 `filicon-http-lifecycle-native.log` 的未簽章 Xcode Debug 建置成功；建置仍有既有淘汰警告。這些結果不代表真實 MCP 服務、正式簽章、公證、乾淨安裝或真人無障礙驗收完成。

## MCP 舊版伺服器 ping（2026-11-10）

`filicon-server-ping-red.log` 重現舊版 stdio 初始化與閒置時無法回覆 ping、HTTP 獨立事件串流回覆錯誤，以及呼叫中的 ping 被交給表單處理器。現會在舊版 stdio 初始化、閒置及呼叫中回覆空物件，並以連線圍欄、有限數量與寫入期限控制回覆；同一方向的重複未完成 ID 會失敗，伺服器取消可撤銷尚未交接的回覆。HTTP 也會在舊版事件串流回覆 ping；等待使用者表單時 ping 可獨立處理，表單仍依收到順序處理。新版 wire 不接受舊版伺服器請求；探索期間若尚未知道伺服器版本，stdio 的 ping 依舊版相容處理。依據：[2025 ping](https://modelcontextprotocol.io/specification/2025-11-25/basic/utilities/ping) 與 [2026 版本相容性](https://modelcontextprotocol.io/specification/2026-07-28/basic/versioning)。

`filicon-server-ping-parallel-red.log` 重現 HTTP 表單阻塞後續 ping；`filicon-server-ping-initialize-red.log` 重現初始化串流已指定工作階段，但 ping 回覆沒有帶上該 ID。預設載入器現先提供經來源檢查的回應標頭，回覆前核對端點、狀態、工作階段與協定版本，串流結束再核對標頭一致；自訂載入器須實作同等標頭回報契約，否則初始化期間的 ping 會失敗。回覆收到同端點 401 時會在授權與工作階段仍有效的情況下更新憑證並最多重試一次；伺服器收到的既有輸入與外部效果無法撤回。

`filicon-server-ping-refresh-red.log` 重現回覆 401 未更新授權；`filicon-server-ping-modern-wire-red.log` 重現新版 HTTP 標頭仍將舊版 ping 交給處理器。`filicon-server-ping-focused-v1.log` 的 stdio 假伺服器錯誤假設下一行一定是 ping 回覆，已改成可處理並行輸入，該輪不計為通過。`filicon-server-ping-repeat-1.log` 發現重複 ID 錯誤可能被取消掩蓋，現先保留原始協定錯誤。`filicon-server-ping-focused-v11.log` 的 292 項 MCP XCTest、24 項 MCP Swift Testing 與 41 項相關 App Swift Testing 通過；`filicon-server-ping-focused-v12.log` 的 118 項相關 XCTest 通過；`filicon-server-ping-fixed-repeat-{1,2,3,4,5}.log` 五輪通過。stdio 相同已完成 ID 連續重用測試另重複十輪。

`filicon-server-ping-full-v1.log` exit 0：各 bundle 共 3,032 項 Swift Testing 通過、7 項選擇性測試略過，XCTest 零失敗；仍有 6 筆原因未確認的 Core Data XPC 診斷。`filicon-server-ping-release.log` 的 Release 建置與 `filicon-server-ping-native.log` 的未簽章 Xcode Debug 建置成功。

更正先前說法：2025 版 MCP 規範要求請求發送方在同一工作階段不得重用 ID，因此 HTTP 串流拒絕已見 ID 不是拒絕符合該版規範的重用；先前將它描述為合法重用有誤。現有 HTTP 檢查的範圍是單一事件串流，尚未證明跨串流涵蓋整個工作階段；stdio 對已完成 ping ID 的重用是對不合規伺服器的寬容，不代表該重用符合 2025 規範。[2025 MCP 請求 ID 規則](https://modelcontextprotocol.io/specification/2025-11-25/basic/index)

仍未實作定期主動 ping；真實服務、正式簽章、公證、乾淨安裝及真人無障礙驗收仍未完成。本節取代下方「閒置伺服器 ping 尚未支援」的歷史描述。

## MCP 舊版 stdio 表單互動（2026-11-10）

`filicon-legacy-stdio-interaction-red.log` 重現舊版 stdio 初始化未宣告表單能力。預設工廠現宣告並處理舊版表單請求；同一連線的請求序列化，等待請求完整寫出後才開始處理，回覆在實際寫入邊界檢查呼叫、表單與連線授權。伺服器取消會撤銷待處理表單；重複 ID、超過 20 個未完成互動及過量資料會關閉連線。排隊請求取消不應中斷其他呼叫；工具已結束時會取消尚未送出的表單工作。已交接的程序輸入或外部效果不能撤回。協定依據：[stdio 傳輸](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports)、[表單互動](https://modelcontextprotocol.io/specification/2025-11-25/client/elicitation)與[取消](https://modelcontextprotocol.io/specification/2025-11-25/basic/utilities/cancellation)。

舊版 stdio 未提供可驗證的原始呼叫識別，序列化只能按接收時正在執行的請求推定歸屬；伺服器仍可能在另一個呼叫期間送出遲到或主動發起的表單。App 在此類表單明確顯示關聯無法驗證，並保留使用者拒絕／取消與欄位驗證；這不是密碼或支付資料輸入流程。無進行中請求的伺服器主動 ping 尚未支援，URL 模式與其他伺服器互動也不因此完成。自訂客戶端需明確啟用舊版 stdio 表單，原有只啟用新版選項的行為保留。

`filicon-legacy-stdio-focused-v4.log` 發現同次讀取中工具已結束時仍可能啟動表單；現先確認呼叫仍有效再啟動。`filicon-legacy-stdio-focused-v9.log` 因畫面測試使用不支援的三組參數而編譯失敗，均不計為通過。`filicon-legacy-stdio-focused-v12.log` 的 262 項 MCP XCTest、24 項 MCP Swift Testing 及 41 項相關 App Swift Testing 通過，包含同次讀取、阻塞寫入、並行呼叫、排隊取消、重複 ID、互動上限、伺服器取消、授權撤銷與 App 表單；`filicon-legacy-stdio-repeat-{1,2,3,4,5}.log` 的相關案例連續五輪通過。英文與繁中窄版畫面已檢視；真人無障礙操作仍未驗證。

`filicon-legacy-stdio-full-v1.log` exit 0：各 bundle 共 3,032 項 Swift Testing 通過、7 項選擇性測試略過，XCTest 零失敗；仍有 6 筆原因未確認的 Core Data XPC 診斷。`filicon-legacy-stdio-release.log` 的 Release 建置及 `filicon-legacy-stdio-native.log` 的未簽章 Xcode Debug 建置成功。

上述均為隔離替身，非真實服務、正式簽章、公證或乾淨安裝驗收。本節取代下方歷史紀錄中舊版 stdio 表單尚未支援的描述。

## MCP 目錄背景重連與審核撤銷（2026-11-10）

`filicon-mcp-background-red-v2.log` 重現工具訂閱失效後，服務未在背景重新探索，也未處理移除伺服器與延遲關閉的競態。新版 HTTP 與 stdio 訂閱失效時，服務先撤銷舊連線與目錄版本，再關閉舊連線、背景重試探索並通知 App；連線持續失敗或快速失效時採退避，設定移除、停用或替換會取消過時工作。App 收到更新後會替換工具清單，按目錄版本撤銷舊審核與表單，並以版本序號避免延遲畫面更新覆蓋新狀態。已交接的遠端操作仍無法撤回；背景重連可能重新啟動使用者設定的子程序或重新連線到使用者設定的伺服器。

`filicon-mcp-background-red.log` 的首個測試替身可能掛住而中止，不能作為有效結果；`filicon-mcp-background-focused-v2.log` 因測試程式的非同步 XCTest 寫法編譯失敗，已修正，不計為通過。`filicon-mcp-background-focused-v5.log` 的 34 項相關 XCTest 與 39 項 Swift Testing 通過，涵蓋失效後自動探索、失敗重試、移除期間延遲關閉、舊版與遲到審核撤銷、審核通知排序及 App 工具清單更新。`filicon-mcp-background-final-repeat-{1,2,3}.log` 的相關案例三輪通過。這些是隔離替身，並非真實服務驗收。

`filicon-mcp-background-full-v1.log` exit 1，不計為通過：已撤銷的 stdio 授權原預期直接取消，實際收到遠端結果可能未知；另有 6 筆 Core Data XPC 診斷。其後新增進入呼叫流程前的授權檢查及不啟動連線測試；`filicon-mcp-background-focused-v6.log` 的 53 項 XCTest 和 39 項 Swift Testing 通過，包含原失敗案例，`filicon-mcp-background-fixed-repeat-{1,2,3,4,5}.log` 五輪通過。修正後的整輪結果待驗證；已交接的遠端動作仍可能結果未知。

`filicon-mcp-background-full-v2.log` exit 0：各 bundle 共 3,030 項 Swift Testing 通過、7 項選擇性測試略過，XCTest 零失敗；仍有 6 筆原因未確認的 Core Data XPC 診斷。

`filicon-mcp-background-release.log` 的 Release 建置與 `filicon-mcp-background-native.log` 的未簽章 Xcode Debug 建置成功；不等於正式簽章、公證、乾淨安裝或實際服務驗收。

本節取代下方歷史紀錄中工具清單背景重連尚未實作的描述。其他訂閱類別、舊版 stdio 表單、真實服務、正式簽章、公證、乾淨安裝及真人無障礙操作仍待驗證，不可據此宣稱整體可正式上線。

## MCP 新版 stdio 工具目錄訂閱（2026-11-10）

`filicon-stdio-subscription-red.log` 重現伺服器宣告工具變更能力後，客戶端未建立新版訂閱，無法取得要求先訂閱的目錄。stdio 現在先以 `subscriptions/listen` 傳送篩選並等待相同 subscription ID 的確認，再取得目錄；共用 stdout 的訂閱通知依 ID 核對。工具清單變更、無效 ID、訂閱結束或程序中斷會使連線失效；下次服務目錄查詢重新探索並更新目錄版本。關閉會盡力送出取消通知並終止子程序；寫入忙碌或程序退出時不保證取消通知送達。舊版未宣告此能力的通知行為保持既有路徑。規範見 [MCP Subscriptions](https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/subscriptions)。

stdio 現有健康檢查及寫入交接圍欄；訂閱變更與工具清單回應落在同一次 stdout 讀取時，不交付舊目錄。已交給子程序的請求與外部效果無法撤回。`filicon-subscription-cleanup-red.log` 另重現 HTTP 連線因其他請求失效時背景訂閱未取消；現在連線失效會取消相應串流與等待確認的工作。

`filicon-stdio-subscription-focused-v3.log` 的 247 項 MCP XCTest、24 項 MCP Swift Testing 與相關 App 測試通過，涵蓋確認／錯誤 ID、關閉、同次讀取競態、服務重新探索及 HTTP 訂閱清理；`filicon-stdio-subscription-repeat-{1,2,3,4,5}.log` 的訂閱與子程序完整回覆後立即退出案例五輪通過。隔離測試不等於實際服務驗收；其他訂閱類型、自動背景重連、舊版 stdio 表單、正式簽章、公證與乾淨安裝仍待處理或驗證。

`filicon-stdio-subscription-full-v1.log` exit 0：各 bundle 共 3,027 項 Swift Testing 通過、7 項選擇性測試略過，XCTest 零失敗；另有 6 筆原因未確認的 Core Data XPC 診斷。

`filicon-stdio-subscription-release.log` 的 Release 建置及 `filicon-stdio-subscription-native.log` 的未簽章 Xcode Debug 建置成功；不等於真實服務、正式簽章、公證或乾淨安裝驗收。

## MCP 新版 HTTP 工具目錄訂閱（2026-11-10）

`filicon-modern-subscription-red.log` 重現新版 HTTP 伺服器宣告工具變更通知時，客戶端沒有開啟訂閱。現在該伺服器在 `server/discover` 宣告 `tools.listChanged` 時，客戶端以 `subscriptions/listen` POST 取得確認後才探索及發布目錄；依 JSON-RPC ID 核對確認及通知的 subscription ID。收到工具變更時在網路回呼同步撤銷連線權限；串流結束或中斷也撤銷舊目錄，後續 `catalog()` 會重新連線、探索及更新目錄版本。這不是背景即時重連；斷線期間未接收的通知不會重播。若伺服器拒絕確認工具變更，或自訂載入器不支援受保護的串流，本實作拒絕公開目錄。規範見 [MCP Subscriptions](https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/subscriptions)。

串流使用同端點、受授權圍欄保護的 POST，不送 `Last-Event-ID`；認證 401 最多更新一次，跨端點挑戰不更新。工具清單尚未返回時失去串流會拒絕舊清單，變更先於工具交接時會阻止交接；已開始的遠端動作不能撤回。自訂串流載入器必須自行遵守同端點驗證、事件順序、取消與實際 I/O 交接契約。

`filicon-modern-subscription-focused-v2.log` 的 URLProtocol 替身未正確處理 URLSession 的上傳 body stream，導致探索逾時；該輪不計為通過。修正替身後，`filicon-modern-subscription-focused-v7.log` 的 239 項 MCP XCTest、24 項 MCP Swift Testing 與相關 App 測試通過；`filicon-modern-subscription-focused-v8.log` 加上服務層重新探索與版本變更的案例後通過，`filicon-modern-subscription-repeat-{1,2,3}.log` 三輪通過。涵蓋預設 URLSession、確認／ID 錯誤、斷線、取消、交接競態、401 與跨端點。這些是隔離測試，不等於真實服務驗收。

`filicon-modern-subscription-full-v1.log` exit 0：各 bundle 共 3,027 項 Swift Testing 通過、7 項選擇性測試略過，XCTest 零失敗；另有 5 筆原因未確認的 Core Data XPC 診斷。

`filicon-modern-subscription-release.log` 的 Release 建置及 `filicon-modern-subscription-native.log` 的未簽章 Xcode Debug 建置成功，不等於真實服務、正式簽章、公證或乾淨安裝驗收。

本節記錄當時 HTTP 的工具清單變更訂閱；新版 stdio 工具清單訂閱以其後上方專節為準。其他通知類型及完整自動重連仍未實作或驗收。下方歷史紀錄中新版 HTTP 訂閱未實作的描述以本節為準；真實服務、正式簽章、公證與乾淨安裝仍待驗收。

## MCP HTTP 工具參數標頭（2026-11-10）

`filicon-http-param-red.log` 重現無效 `x-mcp-header` 工具仍出現在目錄、有效參數沒有送出標頭，以及使用者設定可能覆蓋參數標頭。新版 Streamable HTTP 工具探索現檢查標註的路徑、欄位名稱、型別與不區分大小寫的唯一性；不合規的工具從目錄排除。有效標註依已探索的 schema 擷取原工具參數，安全編碼後只放入 HTTP 標頭，互動重試沿用同一組值；null／缺值省略，型別不符或超出安全整數範圍拒絕送出。設定不可覆蓋 MCP 協定與參數標頭。完整重新探索前先使舊 schema 的傳送權限失效；已交接的遠端動作不能撤回。規範見 [MCP Streamable HTTP](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http)。

`filicon-http-param-focused-v1.log` 因直接呼叫新版 HTTP 工具現在先探索目錄，既有測試仍預期不探索而失敗；斷言已依新流程更新，該輪不計為通過。`filicon-http-param-focused-v4.log` 的 225 項 MCP XCTest、24 項 MCP Swift Testing 與相關 App 測試通過，涵蓋目錄過濾、巢狀參數、編碼、授權派送、重試、重新探索競態、null、型別及整數邊界；`filicon-http-param-repeat-{1,2,3}.log` 三輪通過。隔離替身不等於真實服務驗收。

`filicon-http-param-full-v1.log` exit 0：各 bundle 共 3,027 項 Swift Testing 通過、7 項選擇性測試略過，XCTest 零失敗；另有 6 筆原因未確認的 Core Data XPC 診斷。

`filicon-http-param-release.log` 的 Release 建置與 `filicon-http-param-native.log` 的未簽章 Xcode Debug 建置成功；不等於真實服務、正式簽章、公證或乾淨安裝驗收。

本節取代下方歷史紀錄中 `x-mcp-header` 尚未實作的描述。此實作對 schema 走訪設有深度與節點上限，超出者排除；HTTP 名稱值超過 8 KiB 拒絕。新版 `subscriptions/listen`、舊版 stdio 表單、真實服務、正式簽章、公證與乾淨安裝仍未完成驗收。

## MCP HTTP 新舊協定與名稱標頭（2026-11-10）

`filicon-http-negotiation-red-v2.log` 重現雙版本 HTTP 伺服器被選成舊版；先前測試 `red.log` 含替身無法解碼通知的錯誤，不計為有效結果。標準 Streamable HTTP 現先以新版探索，若 HTTP 400／404 帶有可辨識的新版 JSON-RPC 錯誤，保留並驗證回應 ID，不將它當成舊版而回退；未認證及不安全轉址也不回退。未辨識的 400／404／405 才嘗試舊版初始化。既有 legacy SSE 與自訂傳輸維持原行為。規範見 [Streamable HTTP backward compatibility](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http)。

`filicon-http-name-red.log` 重現工具名稱含空白、Unicode 或較長時被刪改，以及資源 URI 沒有送出 `Mcp-Name`。現在保留安全 ASCII，其他值及碰撞 sentinel 以 UTF-8 Base64 編碼，超過 8 KiB 則拒絕；不再截斷後傳出不一致的標頭。新版 `x-mcp-header` 工具參數標頭及 `subscriptions/listen` 通知尚未實作；本批不宣稱完整新版 HTTP 支援。

`filicon-http-negotiation-focused-v2.log` 因舊版授權測試替身未處理新版探索而失敗，不計為通過；替身現明確以 400 表示舊版。`filicon-http-negotiation-focused-v4.log` 的 218 項 MCP XCTest、24 項 MCP Swift Testing 與相關 App 測試通過，涵蓋新版雙版本選擇、舊版回退、版本／標頭錯誤、錯誤 ID、401、表單回合及名稱編碼。`filicon-http-negotiation-repeat-{1,2,3}.log` 的探索與標頭案例三輪通過。以上為隔離替身，不等於真實服務驗收。

`filicon-http-negotiation-full-v1.log` exit 1，不計為通過：兩項 MCP App 測試的舊版替身未處理新版探索；另有兩項離線圖表／聊天圖表案例未就緒。測試期間系統有一段時間指令與檔案讀取緩慢，但不能據此確定圖表失敗的原因；已補正 MCP 測試替身，並須重跑這些案例及完整回歸。

`filicon-http-negotiation-retry.log` 的 16 項相關測試通過，包括上述兩項 MCP App 案例及兩組圖表案例（4 和 26 組參數）；獨立重跑不能取代完整回歸，也不能確定先前圖表失敗原因。

後續 `filicon-http-negotiation-full-v2.log` exit 0：各 bundle 共 3,027 項 Swift Testing 通過、7 項選擇性測試略過，XCTest 零失敗；先前的 MCP App 與圖表案例也在整輪通過。另有 6 筆原因未確認的 Core Data XPC 診斷；這輪結果不能證明前一輪圖表失敗原因。

`filicon-http-negotiation-release.log` 的 Release 建置及 `filicon-http-negotiation-native.log` 的未簽章 Xcode Debug 建置成功；不等於正式簽章、公證、乾淨安裝、真人操作或真實服務驗收。

## MCP stdio 新舊協定探索（2026-11-08）

`filicon-stdio-negotiation-red.log` 重現同時支援兩版的子程序被選成舊版，以及舊版錯誤／沉默情境無法正確回退。stdio 現先送出新版 `server/discover`；辨識新版版本錯誤時不回退，舊版錯誤則在原程序初始化。探索已完整寫入而逾時時才回退，並丟棄該探索的一筆遲到回應；未完成寫入、其他不相關或重複回應仍會關閉連線。並行連線共用一次探索，取消不啟動回退。

`filicon-stdio-negotiation-focused-v3.log` 發現部分舊版子程序對未知方法直接退出，導致既有工具授權案例失敗；不計為通過。現在僅在確認探索程序已經結束後，以新的程序嘗試舊版握手；若原程序不結束則不啟動替代程序。新程序啟動本身可能有外部效果，並不能保證任意伺服器啟動具冪等性。`filicon-stdio-negotiation-focused-v4.log` 的 212 項 MCP XCTest、24 項 MCP Swift Testing 與相關 App 測試通過，包括雙版本、舊版錯誤、靜默與遲到、退出重啟、仍存活不重啟、取消、並行連線和既有授權。隔離測試不等於真實服務驗收。

`filicon-stdio-negotiation-repeat-{1,2,3}.log` 的協定探索與回退案例三輪均通過。

`filicon-stdio-negotiation-full-v1.log` 完整回歸 exit 0：各 bundle 共 3,027 項 Swift Testing 通過、7 項選擇性測試略過，XCTest 零失敗；另有 6 筆原因未確認的 Core Data XPC 診斷。`filicon-stdio-negotiation-release.log` 顯示 Release 建置完成；`filicon-stdio-negotiation-native.log` 的未簽章 Xcode Debug 建置成功，這些結果不等於真實服務、正式簽章、公證或乾淨安裝驗收。

`filicon-stdio-service-integration.log` 的 32 項相關 XCTest 通過；新增隔離子程序案例經預設工廠、工具目錄、一次性授權與 dispatcher，驗證雙版本伺服器使用新版表單並將回覆送回原呼叫。這是測試替身，不是實際服務或真人介面驗收。

本節取代下方對 stdio 固定優先舊版握手的描述；HTTP 與自訂傳輸仍維持原握手順序。舊版 stdio 表單、真實服務、正式簽章、公證與乾淨安裝等仍待驗收，不能據此宣稱整體完成。協定依據：[stdio backward compatibility](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/stdio)。

## MCP 新版 stdio 工具表單（2026-11-08）

`filicon-modern-stdio-red.log` 的隔離子程序重現：新版伺服器在探索時收不到表單能力，連線因而結束。現對實際選用 2026-07-28 的 stdio 連線宣告 form 能力；工具回應若要求表單，在原工具呼叫的上下文中取得答案，使用新的 JSON-RPC ID、原工具參數及原樣 requestState 進行下一輪，並在送出時檢查原呼叫及全部答案的權限。每次最多十輪、每輪最多 16 個請求，未宣告支援的 sampling、roots、URL 表單或不明請求會拒絕。此處僅處理 tools/call；resources/read 的新版互動仍未實作。協定依據：[MCP multi round-trip requests](https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/mrtr)。

`filicon-modern-stdio-focused-v4.log` 通過 204 項 MCP XCTest、24 項 MCP Swift Testing 與相關 App 測試，涵蓋隔離子程序、同時呼叫的答案歸屬、撤銷、取消後遲到答案及不支援的互動。這些測試不是實際服務驗收；遠端收到的工具請求及其影響不能撤回。

`filicon-modern-stdio-full-v1.log` exit 0：各 bundle 共 3,027 項 Swift Testing 通過、7 項選擇性測試略過，XCTest 零失敗；另有 4 筆原因未確認的 Core Data XPC 診斷。

`filicon-modern-stdio-release.log` 的 Release 建置及 `filicon-modern-stdio-native.log` 的未簽章 Xcode Debug 建置成功；兩者不等於正式簽章、公證、乾淨安裝、真人操作或真實服務驗收。

現有連線順序仍先嘗試 2025-11-25 initialize，僅在特定不支援錯誤時回退新版探索；同時支援兩種版本的伺服器會優先選到舊版，舊版 stdio 表單仍未支援。新版協定建議先探索（[stdio backward compatibility](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/stdio)），安全探測、逾時後的程序恢復與更多伺服器的相容性尚需實作及驗證。整體尚未達正式上線驗收。

## MCP 串流 OAuth 更新及回覆授權（2026-11-08）

`filicon-mcp-listener-oauth-red.log` 重現背景通知串流遇 401 後持續使用舊憑證，未觸發更新。現在經端點驗證的背景 GET、其未確認伺服器回覆及工具 POST 恢復 GET 可使用既有 OAuth 更新機制；只重試安全的 GET 或未確認通知回覆，不重送原工具 POST。連續拒絕會停止受影響連線，避免無限輪換憑證；成功接收串流或確認回覆後可處理未來的再次到期。更新期間若工作階段已關閉或重建，不會再啟動舊 GET；更新綁定原端點，其他端點不可觸發更新。

`filicon-mcp-resume-oauth-reply-red.log` 及 `filicon-mcp-custom-refresh-reply-red.log` 重現恢復後的表單回覆仍使用舊憑證；現將更新後憑證傳到同一次互動的回覆。`filicon-mcp-resume-reply-authority-red.log` 另重現傳輸層呼叫者撤銷原工具授權後，未自行附加權限的表單回覆仍可送出；現在回覆交接同時檢查原呼叫、回覆及工作階段權限，重複權限會去重。已交接的資料與遠端動作不能撤回。

`filicon-mcp-listener-oauth-focused-v10.log` 的 MCP 與相關 App 測試通過，涵蓋背景與恢復 GET 的 401、反覆拒絕、成功連線後再次到期、跨端點、重建／關閉／撤銷、更新後互動與自訂載入器。自訂載入器仍須遵守端點驗證、回呼與授權交接契約；隔離測試不等於真實服務驗收。

`filicon-mcp-listener-oauth-repeat-{1,2,3}.log` 的背景串流、恢復及權限圍欄案例三輪均通過。

最終 `filicon-mcp-listener-oauth-full-v1.log` exit 0：各 bundle 共 3,027 項 Swift Testing 通過、7 項選擇性測試略過，XCTest 零失敗；另有 6 筆原因未確認的 Core Data XPC 診斷。

`filicon-mcp-listener-oauth-release.log` Release 建置及 `filicon-mcp-listener-oauth-native.log` 未簽章 Xcode Debug 建置成功。以上隔離結果不等於真實服務、正式簽章、公證或乾淨安裝驗收。

## MCP 已完成回應的串流結束（2026-11-08）

`filicon-mcp-complete-response-red.log` 重現完整工具回應後網路中斷，舊實作仍嘗試恢復，重播回應可能被誤判為重複；`filicon-mcp-complete-open-red.log` 重現完整回應後伺服器保持串流開啟，呼叫會等到逾時。預設載入器現在收到完整 JSON-RPC 回應並處理當前資料後結束串流；如果網路已中斷，也保留完整收到的回應。呼叫仍須通過原有回應 ID、格式、工作階段及授權驗證；尚未完成的伺服器互動仍須處理，不會因提早結束而略過。

`filicon-mcp-complete-response-focused-v3.log` 的 MCP 與相關 App 測試通過，涵蓋結果後斷線、無游標、錯誤回應 ID、伺服器不關閉串流及前置表單互動。隔離測試不等同真實服務驗收；資料已交給遠端後，其結果仍不可撤回。

`filicon-mcp-complete-response-full-v1.log` 完整回歸出現多個審核、圖片與原生畫面案例失敗，不計為通過。檢查時系統回報 Mac 已鎖定且負載偏高；這是環境觀察，不足以證明各項失敗的根因，需在適當環境下逐項確認及重跑。

`filicon-mcp-complete-response-release.log` Release 建置及 `filicon-mcp-complete-response-native.log` 未簽章 Xcode Debug 建置成功。獨立 MCP 重複測試第一輪通過，第二輪 `testNetworkDisconnectResumesUsingCursor` 在三秒期限下逾時，日誌記錄該案例耗時約 250 秒（`filicon-mcp-complete-response-repeat-2.log`）；未執行第三輪，原因未確認，需在解鎖後重測。

後續系統仍回報鎖定時，`filicon-mcp-complete-response-lock-diagnostic.log` 的 11 項隔離 MCP 恢復測試通過。這只能證明該次局部執行結果，不能解釋先前逾時，也不取代解鎖後的完整 App 回歸。

在鎖屏狀態下進一步以較低並行度隔離診斷，原失敗的審核卡片 14 組及圖片發布 12 組均通過（`filicon-mcp-complete-response-lock-review-diagnostic.log`、`filicon-mcp-complete-response-lock-gallery-diagnostic.log`）。`filicon-mcp-complete-response-lock-remaining-diagnostic.log` 的另外六項先前失敗案例通過，但大圖庫 30 組中的 100 張混合圖片直接路徑再次失敗：等待閒置的十秒期限結束時仍有執行工作，後續配額檢查仍有一筆預留。此診斷不能證明失敗根因，也不能取代解鎖後的完整回歸。

暫停前 `filicon-mcp-complete-response-gallery-repeat-1.log` 的大圖庫 30 組均通過；第二輪因使用者要求暫停而中止（exit 130），不計為通過。恢復工作時系統回報已解鎖，後續驗證需重新執行。

解鎖後 `filicon-mcp-complete-response-unlocked-focused.log` 通過 11 項 MCP 恢復 XCTest 及大圖庫 30 組案例。此結果不能解釋先前失敗的根因，也不取代完整回歸。

後續解鎖狀態的 `filicon-mcp-complete-response-unlocked-full.log` exit 1：11 項 stdio XCTest 因子程序逾時、未產生訊號檔等失敗，另有 `fileTransportHonorsALockHeldByAnotherProcess` 跨程序訊號未出現。檢查時系統顯示解鎖，但 10 核心系統的負載平均值約 66；其他程式亦在使用資源。這些觀察不足以證明失敗原因，此輪不計為通過。

`filicon-mcp-complete-response-unlocked-stdio-retry.log` 的 stdio 生命週期與讀取測試共 30 項，以及跨程序鎖案例獨立重跑均通過；獨立重跑不能取代完整回歸，也不能證明前次失敗原因。

後續解鎖狀態的 `filicon-mcp-complete-response-unlocked-full-v2.log` exit 0：各 bundle 共 3,027 項 Swift Testing 通過、7 項選擇性測試略過，XCTest 零失敗；另有 6 筆原因未確認的 Core Data XPC 診斷。此輪使用較低 Swift Testing 並行度，不能據此確定先前失敗根因。

完整回歸中的 XPC 診斷出現在三個原生 App 測試的輸出附近；`filicon-coredata-xpc-isolated.log` 獨立重跑這三個案例均通過，且沒有 Core Data XPC 訊息。專案來源搜尋未發現直接使用 Core Data；上述觀察不足以確定訊息來源或根因。

## MCP 工具 POST 串流恢復（2026-11-07）

`filicon-mcp-post-resume-red.log` 重現伺服器送出游標後正常關閉工具 POST SSE 時，舊實作直接報沒有回應。預設 URLSession 現可在 2025-11-25 工作階段中，以最後收到的完整事件 ID 和同一 session 發出 GET 接續，遵守伺服器 retry、原始呼叫期限與授權；不重送原工具 POST。表單互動仍由原呼叫的處理器處理。若沒有游標、期限耗盡或伺服器不提供恢復，呼叫仍會失敗，已送出的遠端動作結果可能不明，需先確認再重試；伺服器未重播的訊息無法由客戶端還原。自訂載入器需實作恢復介面並自行遵守交接權限及事件順序。規範見 [MCP transports](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports)。

`filicon-mcp-post-resume-focused-v3.log` 與 `v4.log` 的網路斷線測試失敗：替身立刻報錯時，URLSession 尚未交付游標，不能判斷失敗由錯誤型別造成；改為先交付游標後再模擬斷線，`filicon-mcp-post-resume-focused-v5.log` 通過。`filicon-mcp-post-resume-focused-v6.log` 的 MCP 與相關 App 測試通過，涵蓋正常關閉、網路中斷、互動、無游標、原期限及授權撤銷。這些隔離測試不等於真實服務驗收。

`filicon-mcp-post-resume-full-v1.log` exit 1：郵箱互動案例 `returnedMailboxReactionCanUseAdmittedOwnersHumanHistory` 未在等待範圍內到達預期狀態，原因未確認，此輪完整回歸不計為通過。

該案例獨立重跑三次均通過（`filicon-mcp-post-resume-mailbox-retry-{1,2,3}.log`）；獨立重跑不能取代完整回歸，也不足以證明失敗原因。

後續 `filicon-mcp-post-resume-full-v2.log` exit 0：各 bundle 共 3,027 項 Swift Testing 通過、7 項選擇性測試略過，XCTest 零失敗；郵箱案例亦通過，另有 6 筆原因未確認的 Core Data XPC 診斷。

`filicon-mcp-post-resume-repeat-{1,2,3}.log` 的恢復案例三輪均通過；`filicon-mcp-post-resume-release.log` Release 建置及 `filicon-mcp-post-resume-native.log` 未簽章 Xcode Debug 建置成功。這些隔離結果不等於真實服務、正式簽章、公證或乾淨安裝驗收。

## MCP 獨立串流長時間接收（2026-11-07）

`filicon-mcp-standalone-lifetime-red.log` 重現獨立 SSE 即使每個事件正常，累積超過 4 MiB 仍遭強制中止；`filicon-mcp-standalone-deadline-red.log` 重現固定總期限會中止仍開啟的串流，可能在伺服器不支援重播時產生通知空窗。

預設載入器現對獨立串流限制單一事件的累積大小（4 MiB），不保留整個串流的內容，也不施加固定總回應期限；一般請求仍保留原本的整體大小與期限限制。系統網路閒置或資源期限仍可能結束連線，斷線後依既有游標與重連設定處理。`filicon-mcp-standalone-lifetime-focused-v1.log` 的相關案例通過，包含累積超過 4 MiB 的多個事件、單一超量事件及取消長連線；隔離測試不證明所有伺服器均支援重播。

`filicon-mcp-standalone-lifetime-full.log` exit 0：各 bundle 共 3,027 項 Swift Testing 通過、7 項選擇性測試略過，XCTest 零失敗；另有 6 筆原因未確認的 Core Data XPC 診斷。

`filicon-mcp-standalone-lifetime-repeat-{1,2,3}.log` 的長串流與重連案例三輪均通過；`filicon-mcp-standalone-lifetime-release.log` Release 建置及 `filicon-mcp-standalone-lifetime-native.log` 未簽章 Xcode Debug 建置成功。這些隔離驗證不等於真實服務、正式簽章、公證或乾淨安裝驗收。

## MCP 獨立 HTTP 通知串流（2026-11-07）

2025-11-25 初始化後，預設 URLSession 現可開啟獨立 GET SSE 串流，攜帶工作階段、協定版本及已處理事件游標；伺服器以 405 表示不支援時停止監聽。串流會遵守 `retry` 欄位並在斷線後以 `Last-Event-ID` 重連；事件佇列有界，游標只在該事件處理完成後前進。未綁定對話的表單請求回覆取消，其他未支援請求回覆錯誤；不會把它們誤顯示在任一對話。工具清單變更立即撤銷交接權限並退休傳輸，下次讀取目錄會重新探索並產生新版本。重新初始化或關閉會取消舊串流，舊事件不能退休新工作階段。

`filicon-mcp-standalone-focused-v6.log` 的 MCP 與相關 App 測試通過，涵蓋分段解析、空白啟始事件、游標重設、伺服器重連時間欄位、預設 URLSession、斷線重連、未綁定的確認回覆、405、目錄變更與工作階段切換。自訂載入器必須實作獨立串流介面並正確遵守權限與事件回呼契約；一般通知尚未顯示。此恢復僅適用獨立 GET，原工具 POST 回應串流的恢復仍未完成，資料一旦交接遠端便無法撤回。規範見 [MCP transports](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports) 與 [SSE event parsing](https://html.spec.whatwg.org/multipage/server-sent-events.html#parsing-an-event-stream)。

`filicon-mcp-standalone-full-v1.log` exit 0：各 bundle 共 3,027 項 Swift Testing 通過、7 項選擇性測試略過，XCTest 零失敗；另有 6 筆原因未確認的 Core Data XPC 診斷。測試使用隔離伺服器，不等同真實服務驗收。

`filicon-mcp-standalone-repeat-{1,2,3}.log` 的串流與目錄失效案例三輪均通過；`filicon-mcp-standalone-release.log` Release 建置及 `filicon-mcp-standalone-native.log` 未簽章 Xcode Debug 建置成功。正式簽章、公證、乾淨安裝及真實服務仍待驗收。

## MCP HTTP 工作階段失效（2026-11-07）

`filicon-mcp-session-expiry-red.log` 重現帶有 session ID 的請求收到 HTTP 404 後，並行等待交接的工具仍可能啟動；`filicon-mcp-session-expiry-resource-red.log` 重現資源列舉或讀取發現失效後仍保留舊目錄與核准。互動回覆失效也曾因取消期限而把 404 掩蓋成普通取消（`filicon-mcp-session-expiry-interaction.log`）。

現在有狀態工作階段收到 404 時會退休連線、撤銷其交接權限，下一次探索建立新連線與目錄版本；不會自動重送原工具動作。預設 URLSession 收到 404 標頭即撤銷權限並停止下載，不必等待內容結束；自訂非 session-aware 載入器只能在完整結果返回時發現。舊工作階段的晚到 404 不得關閉新工作階段，無 session ID 的一般 404 也不會被當作工作階段失效。互動與資源路徑均會傳播連線失效；已交接的動作仍可能有未知遠端結果。協定要求見 [MCP Streamable HTTP](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports)。

端到端測試替身的首次嘗試未能由 URLSession 請求讀取測試內文而逾時（`filicon-mcp-session-expiry-real-http.log`），第二次替身未提供內容型別，並再次逾時（`filicon-mcp-session-expiry-real-http-v2.log`）；加入內容型別後 `filicon-mcp-session-expiry-real-http-v3.log` 通過，尚未證明第二次逾時的完整原因。`filicon-mcp-session-expiry-focused-v3.log` 的 MCP 與相關 App 案例通過，但不含後加的完整 URLSession 案例；此次修正並未完成獨立 HTTP 通知串流、SSE 恢復或 stdio 表單。

`filicon-mcp-session-expiry-full.log` exit 1：遠端執行恢復測試未觀察到輪詢或取消；該測試先前只讓出執行緒 100 次就中斷，未確保輪詢已開始，現改為有限時間內確認實際輪詢後再中斷，保留原斷言。另有圖片審核英文深色 320 點案例的 OCR 未辨識到完整標題，原因尚未確認；此輪不可計為通過。

修正後 `filicon-mcp-session-expiry-unrelated-retry.log` 的遠端執行案例與 28 組圖片審核畫面均通過；獨立重跑不能取代完整回歸，也不足以證明上次 OCR 失敗原因。

後續 `filicon-mcp-session-expiry-full-v2.log` exit 0：各 bundle 共 3,027 項 Swift Testing 通過、7 項選擇性測試略過，XCTest 零失敗；先前兩項案例也在此輪通過，仍有 6 筆原因未確認的 Core Data XPC 診斷。

`filicon-mcp-session-expiry-repeat-{1,2,3}.log` 的工作階段失效案例三輪均通過；`filicon-mcp-session-expiry-release.log` 的 Release 建置及 `filicon-mcp-session-expiry-native.log` 的未簽章 Xcode Debug 建置成功。這些隔離驗證不等於真實服務、正式簽章、公證或乾淨安裝驗收。

## MCP 原始工具請求啟動邊界（2026-11-07）

`filicon-mcp-tool-start-red.log` 的受控 HTTP 載入器重現：撤銷對話授權或移除伺服器先於實際送出時，舊程式仍可能啟動工具；`filicon-mcp-tool-start-cancel-red.log` 另重現呼叫取消後，不配合取消但會遵守權限檢查的載入器仍可能晚到啟動。`filicon-mcp-tool-start-redirect-red.log` 重現請求開始後撤銷權限仍會跟隨同來源轉址。

已將對話、帳號、伺服器、授權 generation、呼叫取消及連線權限綁到預設 HTTP 的 URLSession 啟動與 stdio 的寫入交接；HTTP 轉址交接也重新檢查權限。先撤銷者阻止尚未交接的工具請求；一旦交接先發生，遠端動作及其後果不能撤回，應先確認結果再重試。尚不支援 guarded 介面的自訂連線或 HTTP 載入器會拒絕授權工具派送；宣稱支援的自訂實作必須自行在真正 I/O 交接點遵守 authority，非合作實作或外部程序不受保證。這些保護針對工具派送，並不聲稱保護所有探索、通知或其他網路操作。

`filicon-mcp-tool-start-reinitialize-red.log` 重現工具請求在解析標頭期間發生重初始化時仍可使用新權限啟動；`filicon-mcp-tool-start-old-notification-red.log` 重現舊工作階段的晚到通知會關閉新工作階段；`filicon-mcp-session-notify-red.log` 也重現舊通知可能送出。現於請求開始時固定工作階段及權限，舊初始化回覆與舊事件不能覆蓋或關閉新工作階段；預設 HTTP 通知的交接亦核對該工作階段，自訂一般載入器只能在返回前後核對。期間中止的 `filicon-mcp-tool-start-final-full.log` exit 130，不計為通過。

`filicon-mcp-tool-start-focused-v9.log` 通過 153 項 MCP XCTest、24 項 MCP Swift Testing 與 36 項相關 App 測試，涵蓋撤銷、取消、移除、轉址、交接後不明結果、工作階段重初始化、預設 URLSession／stdio 子程序、自訂實作拒絕及 App 對話授權。這些隔離測試不等於真實服務驗收；獨立 HTTP 通知串流、stdio 表單互動及 SSE 斷線恢復仍未完成。

`filicon-mcp-tool-start-final-full-v2.log` exit 1：例行工作的 `confirmationsPreserveClickOrderEvenIfTheWallClockMovesBack` 未在等待範圍內到達預期狀態，不計為通過。該案例獨立重跑三次均通過（`filicon-mcp-tool-start-routine-retry-{1,2,3}.log`）；完整回歸失敗的原因仍未確認，不能以單獨重跑取代完整結果。

後續 `filicon-mcp-tool-start-final-full-v3.log` exit 0，前述案例亦在完整回歸中通過：各 bundle 共 3,027 項 Swift Testing，7 項選擇性測試略過，XCTest 零失敗；另有 6 筆原因未確認的 Core Data XPC 診斷。此次回歸設置較低的 Swift Testing 並行度，但不足以證明前次失敗的根因。

`filicon-mcp-tool-start-final-release.log` Release 建置成功，含既有棄用警告；`filicon-mcp-tool-start-final-native.log` Xcode 原生 Debug 建置成功，關閉簽章且未啟動 App。這些結果不等於正式簽章、公證、乾淨安裝或真實服務驗收。

## MCP 輸出通知與重新探索（2026-11-07）

`filicon-stdio-read-red.log` 的隔離子程序重現：合法通知會被當成錯誤回覆；子程序寫完完整回覆立即退出時，呼叫也可能逾時。stdio 現以有背壓的逐段讀取保留 stdout／stderr 順序，接受格式有效的單向通知，處理已讀的完整回覆後再關閉；未完成的行及超過 4 MiB 的行會拒絕。程序退出但後代仍持有 stdout 時，最多等待三秒後結束連線。一般通知目前不顯示，stdio 的伺服器互動請求仍不支援。

`filicon-stdio-rediscovery-red.log` 重現相同設定重新探索後，舊目錄仍可派送；現在每次成功探索都更新目錄版本，舊核准和長期授權不會沿用至新目錄。stdio 或 HTTP 請求的 SSE 串流收到 `notifications/tools/list_changed` 時會關閉舊連線，需手動重新整理目錄並重新核准。`filicon-http-list-change-red.log` 重現該通知原本可被後續成功回覆掩蓋；`filicon-http-change-reply-red.log` 另重現通知已讀取但載入器尚未回報時，另一表單回覆仍可能送出。現在具事件回呼的 HTTP 載入器在讀到該通知時同步使回覆權限失效；僅交回完整緩衝結果的自訂載入器只能在結果交回後檢查，HTTP 獨立通知串流及 SSE 斷線恢復仍未支援。遠端動作已開始時結果可能不明，應先確認再重試。協定依據見 [MCP transports](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports) 與 [notifications](https://modelcontextprotocol.io/specification/2025-11-25/basic)。

`filicon-stdio-read-focused-v4.log` 的一項舊斷言因錯誤文字更新而失敗；`v7.log` 的初始化測試替身對事件載入的行為與一般載入不一致，已修正替身。最終 `filicon-stdio-read-focused-v10.log` 通過 137 項 MCP XCTest、24 項 MCP Swift Testing 與 35 項相關 App 測試；`filicon-stdio-read-repeat-{1,2,3}.log` 的 stdio 讀取與 HTTP 同步競態案例三輪均通過，涵蓋分段與大小邊界、立即退出、未完成行、受限排水、標準錯誤輸出、通知驗證、重新探索授權及 HTTP 並行回覆競態。隔離測試不等於真實服務驗收。

`filicon-stdio-read-final-full.log` exit 0：各 bundle 共 3,026 項 Swift Testing，7 項選擇性 live Codex 測試略過，XCTest 零失敗；另有 6 筆原因未確認的 Core Data XPC 診斷。

`filicon-stdio-read-final-release.log` Release 建置成功，含既有棄用警告；`filicon-stdio-read-final-native.log` 原生 Debug 建置成功並編入 stdio 讀取程式，關閉簽章且未啟動 App。這些建置不是正式簽章、公證或乾淨安裝驗收。

## MCP stdio 管線寫入（2026-11-07）

`filicon-stdio-blocked-write-red.log` 以不讀取 stdin 的隔離子程序重現：大請求填滿管線後，關閉無法及時完成；子程序退出時測試程序另收到 SIGPIPE（signal 13）。這一輪測試失敗，不計為通過。

stdio 現以可停止的非同步 I/O 序列化完整 JSON-RPC 行，避免慢速子程序的寫入阻塞傳輸 actor；管線斷開時轉為錯誤而非向宿主送 SIGPIPE。請求寫入尚未完成時即使先收到回覆，也須等完整寫入成功才交付回覆。取消或關閉會停止待處理寫入並關閉連線；若完整請求已送出、仍在等待回覆且管線閒置，會以有限長度非阻塞原子寫入盡力送出取消通知，部分訊息、忙碌或已滿的管線不插入通知，也不取消 `initialize`。協定依據見 [MCP transports](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports) 與 [cancellation](https://modelcontextprotocol.io/specification/2025-11-25/basic/utilities/cancellation)。

`filicon-stdio-blocked-write-focused-v6.log` 的 119 項 MCP XCTest、24 項 MCP Swift Testing 及 20 項相關 App 測試通過；`filicon-stdio-blocked-write-final-repeat-{1,2,3,4,5}.log` 的 stdio 案例五輪均通過，涵蓋未讀取的子程序、逾時、取消、關閉、斷線、並行大訊息、取消排隊中的通知、過早回覆與取消通知。這些隔離結果取代下方歷史節點對同步寫入的描述；stdio 表單互動及共用串流上的互動歸屬仍未實作。已交給作業系統或子程序的資料、已開始的外部動作不能撤回；取消通知只盡力送出，子程序也可能忽略終止訊號。

其後 `filicon-stdio-cancel-id-red.log` 重現取消通知將超過浮點精確範圍的整數請求 ID 改變；已改為直接以整數編碼，`filicon-stdio-blocked-write-focused-v7.log` 的相關測試通過。補強期間中止先前的 `filicon-stdio-blocked-write-final-full.log`（exit 130），該輪不計為通過，最終版本需重新完整回歸。

最終 `filicon-stdio-blocked-write-final-v2-repeat-{1,2,3,4,5}.log` 的 stdio 案例五輪均通過；`filicon-stdio-blocked-write-final-full-v2.log` exit 0：各 bundle 共 3,025 項 Swift Testing，7 項選擇性 live Codex 測試略過，XCTest 零失敗；另有 6 筆原因未確認的 Core Data XPC 診斷。隔離測試不等於真實服務或正式發行驗收。

`filicon-stdio-blocked-write-final-release.log` Release 建置成功，含既有棄用警告；`filicon-stdio-blocked-write-final-native.log` 原生 Debug 建置成功並編入 stdio 寫入程式，關閉簽章且未啟動 App。這些建置不是正式簽章、公證或乾淨安裝驗收。

## MCP stdio 啟動與期限（2026-11-07）

隔離子程序測試 `filicon-stdio-start-red-v2.log` 重現：憑證解析期間關閉連線後仍會啟動子程序並送出請求；兩個並行請求也可能各自啟動子程序。`filicon-stdio-cancel-start-red.log` 另重現取消後仍可能啟動程序；`filicon-stdio-deadline-red.log` 重現解析器不配合時，關閉或逾時無法及時結束等待。

現在同一傳輸的啟動作業會排隊並共用程序，在解析後重新核對取消及關閉狀態。請求期限涵蓋憑證解析和排隊，關閉也會解除等待中的請求及通知；逾時後仍在執行的不合作解析器無法被強制停止，但晚到結果不能啟動程序。已送出的 stdio 請求逾時仍會關閉共用連線；已開始的外部動作無法撤回。請求以獨立的內部識別碼追蹤，防止舊取消影響其他使用相同 RPC ID 的呼叫。`filicon-stdio-start-focused-v4.log` 通過 109 項 MCP XCTest、24 項 MCP Swift Testing 與 20 項相關 App Swift Testing。

stdio 表單互動仍未實作；此變更沒有解決共用串流上的互動歸屬。現行 stdio 寫入仍為同步操作，若子程序不讀取而填滿管線，尚不能保證傳輸可及時取消；這是後續需處理的限制。協定背景見 [MCP transports](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports)。

`filicon-stdio-start-final-full.log` exit 0：各 bundle 共 3,025 項 Swift Testing，7 項選擇性 live Codex 測試略過，XCTest 零失敗；另有 6 筆原因未確認的 Core Data XPC 診斷。隔離測試不等於真實服務或正式發行驗收。

`filicon-stdio-start-final-release.log` Release 建置成功，含既有棄用警告；`filicon-stdio-start-final-native.log` 原生 Debug 建置成功，關閉簽章且未啟動 App。這些建置不是正式簽章、公證或乾淨安裝驗收。

## MCP 回覆撤銷與目錄版本（2026-11-07）

`filicon-mcp-reply-fence-red.log` 的受控測試重現：互動處理器返回後、回覆開始送出前撤銷授權或移除伺服器，舊實作仍會啟動回覆。現在預設 URLSession 載入器在同一同步邊界核對對話、帳號、伺服器、單次呼叫及連線的回覆權限，並啟動回覆；撤銷先取得該邊界時不會啟動，送出先交給 URLSession 則無法撤回。自訂連線或載入器必須在自己的實際送出邊界遵守回覆 authority；非合作實作或外部程序不受此協調。此保護針對互動回覆，不能撤銷或保證尚未完成的原始工具呼叫。

`filicon-mcp-stale-catalog-red.log` 另重現舊工具目錄在設定替換後將核准導向新端點。應用程式現在把工具綁定目錄的伺服器設定版本，在顯示核准前及工具派送前核對；設定改回原值也使用新版本。`filicon-mcp-reply-fence-final-focused-v2.log` 通過相關隔離測試，涵蓋撤銷先後順序、帳號與對話隔離、HTTP 回覆、舊目錄、設定改回原值及核准畫面開啟期間更換設定。這些檢查不等於真實服務驗收。

隨後發現長期核准也須綁定設定版本，否則更換設定期間取得的舊核准可能適用於新設定；因此補上版本比對與跨版本測試，`filicon-mcp-reply-fence-final-focused-v3.log` 通過 101 項 MCP XCTest、24 項 MCP Swift Testing 及 34 項 App 測試。補強期間中止了舊版的 `filicon-mcp-reply-fence-final-full.log`（exit 130），不計為通過，最終版本須重新完整回歸。

`filicon-mcp-reply-fence-final-full-v2.log` 在核心測試停滯，取樣 `filicon-mcp-reply-fence-full-v2-stall.sample.txt` 顯示主執行緒停在 `independentProcessWriteIsPreservedWhenAnEventIsAccepted` 的 `Process.waitUntilExit()`，檢查時子程序已不在程序列表。該輪中止（exit 130），不計為通過；測試改在背景等待子程序，保留跨程序寫入斷言，`filicon-process-wait-focused.log` 與五次 `filicon-process-wait-repeat-{1,2,3,4,5}.log` 均通過。取樣顯示等待位置，不能單憑此證明停滯的完整原因。

最終版本 `filicon-mcp-reply-fence-final-full-v3.log` exit 0：各 bundle 共 3,025 項 Swift Testing，7 項選擇性 live Codex 測試略過，XCTest 零失敗；另有 6 筆原因未確認的 Core Data XPC 診斷。隔離測試不等於真實服務或正式發行驗收。

`filicon-mcp-reply-fence-final-release.log` Release 建置成功，含既有棄用警告；`filicon-mcp-reply-fence-final-native.log` 原生 Debug 建置成功，關閉簽章且未啟動 App，並非正式簽章、公證或乾淨安裝驗收。

## MCP HTTP 表單確認（2026-11-07）

標準 Streamable HTTP 連線現在宣告表單 elicitation。已授權的工具呼叫收到 `elicitation/create` 時，在原對話顯示伺服器、帳號、工具、參數摘要、訊息及欄位；使用者可送出、拒絕或取消。表單支援文字、數字、布林、單選及多選，檢查必填、預設值及支援的限制；未知限制、無效表單及未宣告的 URL 模式回報錯誤。畫面提示不要輸入密碼、存取權杖或付款憑證。沒有對話範圍的表單請求回覆取消，不會借用另一個呼叫的處理器。依據見 [MCP elicitation](https://modelcontextprotocol.io/specification/2025-11-25/client/elicitation) 與 [Streamable HTTP](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports)。

每個工具呼叫有獨立處理器與期限，回覆使用原 session、版本及授權標頭另行 POST；預設載入器對回覆禁止所有重新導向，並要求原端點回傳空的 202。取消、逾時、伺服器移除及授權 generation 失效時會拒絕晚到結果；若遠端請求已送出，無法撤回或保證其結果。這些檢查和協調限於合作的執行個體，不能保證外部程序或最後檢查之後的競態。自訂注入載入器必須自行實作無轉址回覆；最終 SSE 也核對已處理的請求，避免漏送事件被當成成功。

`filicon-mcp-elicitation-app-v1.log` 與 `filicon-mcp-elicitation-app-v3.log` 分別因測試初始化介面及巢狀測試巨集編譯失敗；`filicon-mcp-interaction-transport-v3.log` 的 URLProtocol 測試未讀取 URLSession 提供的 body stream 而逾時。調整測試後，`filicon-mcp-elicitation-app-v7.log` 的 63 項 MCP XCTest、24 項相關 App／MCP Swift Testing 通過，涵蓋同 session 的實際隔離 URLSession 往返、並行呼叫、401 更新、不可重新導向、重複 ID、逾時與晚到回覆、對話撤銷、表單驗證及 App 到 HTTP 的模擬整合。原生 hosting view 以英文、繁中、日文及 380／650 點寬度呈現，人工檢視英文及繁中窄版；七語各 1,946 keys、0 missing。

此功能尚未支援 URL 模式、stdio 互動、SSE 斷線恢復或任意 JSON Schema；未支援的表單限制會拒絕而不忽略。表單與規則有大小及時間上限，正規表示式由 Foundation／ICU 處理，不保證與所有 JSON Schema 正規表示式完全一致。尚未用真實 Gmail、帳號及敏感動作驗收，也未完成正式簽章、公證與乾淨安裝驗收。

首次完整回歸 `filicon-mcp-elicitation-final-full.log` 因重複圖片卡片的英文 320 點畫素比較 exit 1。這次取得兩張合成畫面：320×800 中有 14 個像素不同，均為文字或圖示邊緣灰階相差 1／255，位置分散；以 `sips` 轉為同格式後逐像素比較。該測試保留尺寸與版面比對，僅允許最多 32 個像素、每個通道相差最多 1；另測較大色差及超過 32 個像素均不通過。首次整輪仍記為失敗，後續須重新執行。

第二輪 `filicon-mcp-elicitation-final-full-v2.log` 中圖片案例通過，但例行工作確認順序及郵件通道一個參數案例未在測試等待期間抵達預期狀態，整輪 exit 1；`filicon-mcp-interaction-cancel-red.log` 中兩項隔離重跑通過，不能據此確認原始失敗原因。該紅燈測試另重現單一表單授權撤銷、HTTP 取消或逾時會關閉其他呼叫共用的連線；現將這些 HTTP 單次呼叫中止與連線故障分開處理，stdio 取消仍關閉其程序連線。遠端動作可能已開始，呼叫不會自動重送。

第三輪 `filicon-mcp-elicitation-final-full-v3.log` exit 0：各 bundle 共 3,015 項 Swift Testing，7 項選擇性 live Codex 測試略過，XCTest 零失敗，另有 4 筆原因未確認的 Core Data XPC 診斷。之後將表單狀態及提交驗證集中，並限制同時最多 20 項待處理表單；`filicon-mcp-elicitation-final-focused-v4.log` 的相關狀態、超額拒絕、畫面及 MCP 測試通過，最終程式仍須完整回歸。

`filicon-mcp-elicitation-native-actions-v1.log` 因測試主執行緒標記編譯失敗；修正後 `filicon-mcp-elicitation-native-actions-v2.log` 的隔離 hosting view 找不到獨立的 AppKit 按鈕。`filicon-mcp-elicitation-accessibility-v1.log` 與 `v2.log` 也只取得 hosting group，無法在此測試環境直接操作 SwiftUI 無障礙子元素。故目前以原生 hosting 畫面與畫面使用的狀態／提交路徑測試驗證，尚未證明實體點擊或 VoiceOver 操作，仍列為人工驗收項。

第四輪 `filicon-mcp-elicitation-final-full-v4.log` exit 0：各 bundle 共 3,018 項 Swift Testing，7 項選擇性 live Codex 測試略過，XCTest 零失敗，另有 3 筆原因未確認的 Core Data XPC 診斷。隨後 `filicon-mcp-interaction-close-red.log` 重現關閉或重新初始化後，等待中的不合作處理器使呼叫持續至逾時；現在會主動取消該連線的進行中互動。`filicon-mcp-elicitation-final-focused-v5.log` 涵蓋單一與多個並行互動、關閉、重新初始化及晚到回覆；最終程式仍須完整回歸。

最終產品程式的 `filicon-mcp-elicitation-final-full-v5.log` exit 0：各 bundle 共 3,018 項 Swift Testing，7 項選擇性 live Codex 測試略過，XCTest 零失敗；另有 6 筆原因未確認的 Core Data XPC 診斷。之後只新增測試，`filicon-mcp-elicitation-final-focused-v6.log` 使用隔離模型及原生面板，以 OCR 檢查本對話的表單可見而另一對話的表單不顯示，並重跑相關測試通過；未變更產品程式。這不等於真實服務或實體點擊驗收。

`filicon-mcp-elicitation-final-release.log` Release 建置 exit 0，含既有棄用警告；`filicon-mcp-elicitation-final-native.log` 原生 Debug 建置成功，確認表單、互動傳輸與 UI 程式均編入，關閉簽章且未啟動 App。上述建置並非正式簽章、公證、乾淨安裝或真實 Gmail 驗收。

## MCP SSE 漸進事件解析（2026-11-07）

`filicon-mcp-interactive-stream-red.log` 的隔離案例重現兩個問題：標準允許的空白啟始事件遭拒；伺服器送出確認請求並等待時，客戶端要到逾時才會失敗。現在預設 HTTP 載入器在接收時解析 SSE 行及事件，支援跨封包 UTF-8、CR、LF、CRLF、BOM、多行資料與空白啟始事件；不支援的伺服器請求會立即中止並回報，不會繼續等待串流結束。回應仍受 4 MiB 上限與總期限約束。規範依據為 [MCP Streamable HTTP](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports)。

這仍未實作伺服器確認的表單、使用者介面、授權綁定或 JSON-RPC 回覆，也未支援 SSE 中斷後恢復；客戶端沒有宣告 elicitation 能力。自訂載入器不保證在接收期間解析；最終回應仍會以既有檢查拒絕未處理請求。遠端已進行的動作不能撤回。`filicon-mcp-interactive-stream-focused-v3.log` 通過相關 MCP 與 App 測試，包含合法啟始事件、開放串流內的請求、僅 CR 行尾、逐位元組分段、無效 UTF-8 與未完成事件；使用隔離假伺服器，並非真實 Google 驗收。

首次完整回歸 `filicon-mcp-interactive-stream-final-full.log` exit 1：重複圖片卡片英文 320 點案例的兩張畫面像素不一致，與上一節先前的偶發失敗相同。測試增加僅在不一致時盡力保存合成影像的診斷，保留原逐位元組斷言；`filicon-mcp-interactive-stream-final-full-v2.log` exit 0，未重現差異，因此未取得差異影像，也未釐清原因。第二輪各 bundle 合計 3,009 項 Swift Testing，其中 7 項選擇性 live Codex 測試略過，XCTest 零失敗；另有 5 筆原因未確認的 Core Data XPC 診斷。之後將診斷存檔改為盡力執行、避免存檔失敗遮蔽原斷言，並以 `filicon-mcp-interactive-stream-final-focused.log` 重測該案例及 MCP 串流測試通過；第二輪完整回歸使用的是該項測試診斷調整前的程式，產品程式碼相同。

`filicon-mcp-interactive-stream-final-release.log` Release 建置 exit 0，含既有棄用警告；`filicon-mcp-interactive-stream-final-native.log` 原生 Debug 建置成功並編入漸進解析程式碼，關閉簽章且未啟動 App，並非正式簽章、公證或乾淨安裝驗收。

## MCP HTTP 回應接收與伺服器請求（2026-11-07）

`filicon-mcp-streaming-safety-red.log` 的隔離假伺服器重現：回應超過 4 MiB 後仍完整下載，取消以網路錯誤傳出，以及串流中先出現的伺服器互動請求被後面的成功結果掩蓋。預設 HTTP 載入器現在在接收期間檢查宣告及實際大小、以請求期限限制整體接收時間，並中止取消、超時、超量和不安全的重新導向。RPC 請求完成後的 SSE 回應逐一檢查訊息，允許通知，但對尚不支援的伺服器請求明確報錯，拒絕格式錯誤及多個回應。自訂注入的載入器仍須自行在接收期間實施上限；傳輸層只能檢查它交回的結果。

當時版本先緩存整個回應才解析 SSE，可能等到期限才失敗；上方「MCP SSE 漸進事件解析」記錄後續改進。遠端已開始或完成的動作不能因本地報錯而撤回，結果可能不明。MCP 支援伺服器在串流內提出請求，以及表單／URL 確認，參見 [Streamable HTTP](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports) 和 [elicitation](https://modelcontextprotocol.io/specification/2025-11-25/client/elicitation)；完整的綁定原工具呼叫、使用者確認及回覆仍待實作與驗收。

`filicon-mcp-streaming-safety-focused-v1.log` exit 0：64 項 MCP XCTest、24 項 MCP Swift Testing 及 14 項 App 測試通過；新增案例涵蓋宣告與實際超量、恰好上限、取消、總期限、通知、被掩蓋的伺服器請求、格式錯誤與多個回應。使用隔離 URLProtocol，不代表真實服務驗收。

首次完整回歸 `filicon-mcp-streaming-safety-final-full.log` exit 1：一項重複圖片卡片的英文 320 點畫素比較不符，一項郵件通道案例未在等待期間抵達預期狀態。兩項在 `filicon-mcp-streaming-safety-app-retry-{1,2,3,4,5}.log` 隔離重跑皆通過，但原始失敗原因未確認；首次整輪不計為通過。

降低 Swift Testing 並行數的第二輪 `filicon-mcp-streaming-safety-final-full-v2.log` 在既有 `independentProcessWriteIsPreservedWhenAnEventIsAccepted` 案例中長時間停滯，程序取樣 `filicon-mcp-safety-test-wait.sample.txt` 顯示該測試位於 `Process.waitUntilExit()`；檢查時子程序已不在程序列表，確切原因未確認。該輪由本次驗證中止，exit 130，不計為通過。

第三輪 `filicon-mcp-streaming-safety-final-full-v3.log` exit 0：各 bundle 合計 3,009 項 Swift Testing，其中 7 項選擇性 live Codex 測試略過，XCTest 零失敗；另有 6 筆原因未確認的 Core Data XPC 診斷。前兩輪問題的原因仍未確認，隔離假服務與略過案例不算真實服務驗收。

`filicon-mcp-streaming-safety-final-release.log` Release 建置 exit 0，含既有棄用警告；`filicon-mcp-streaming-safety-final-native.log` 原生 Debug 建置成功並編入新傳輸程式碼，關閉簽章且未執行 App，並非正式簽章、公證或乾淨安裝驗收。

## Gmail MCP 預覽設定與授權目的地（2026-11-07）

MCP Servers 新增 Google Gmail MCP 的使用者操作設定入口：固定 Google 官方端點、桌面 OAuth 用戶端 ID、單次 loopback PKCE 與 `access_type=offline`；預設僅請求 Gmail 讀取權限，選擇草稿時才增加 `gmail.compose`，畫面明示該 scope 也可傳送郵件。每次新增使用獨立識別碼，既有伺服器不被覆蓋。Google 將此服務列為開發者預覽，需使用者的 Google Cloud 專案、預覽資格及標記為 AI 代理人的 OAuth 用戶端；依據見 [Google Gmail MCP 設定文件](https://developers.google.com/workspace/gmail/api/guides/configure-mcp-server) 與 [Gmail 權限說明](https://developers.google.com/workspace/gmail/api/auth/scopes)。這是遠端 MCP 預覽設定，不是內建 Gmail API 連接器或聊天安裝卡；部分伺服器確認請求尚未支援，真實 Google 連線、帳號、權限與動作仍未驗收。

`filicon-mcp-oauth-destination-red.log` 的隔離 App 測試重現授權交換期間替換 MCP 端點仍可提交憑證。現於 OAuth 流程核對原設定識別與端點；新 OAuth 與手動 HTTP 授權的 Keychain 項目亦綁定原始端點，解析或更新時拒絕缺少或不符的目的地。含秘密標頭的預設 HTTP 載入器拒絕重新導向。舊版未綁定的 OAuth Keychain 格式需要重新授權；舊版純文字憑證為相容性仍可使用，不具新綁定保障。非合作程序與自行注入的網路載入器不受同一個執行個體協調，已送往遠端的請求也不能撤回。

`filicon-mcp-standard-handshake-red.log` 重現標準 MCP HTTP 伺服器拒絕初始化前的版本標頭，以及客戶端先送非標準探索請求。現先送 `initialize`，成功後使用協商的 `2025-11-25` 版本及伺服器 session ID；只有明確不支援初始化時才回退原本的探索擴充。假伺服器測試不是 Google 真實服務驗收；目前不支援所有 MCP 版本、伺服器向客戶端提出的互動請求或完整 session 恢復。標準握手依據見 [MCP lifecycle](https://modelcontextprotocol.io/specification/2025-11-25/basic/lifecycle) 和 [Streamable HTTP](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports)。

`filicon-mcp-oauth-destination-focused-v1.log` 與 `filicon-gmail-mcp-focused-v1.log` 分別在取消／期限測試未觀察到 URLProtocol 停止時失敗；測試改為等待實際開始與停止，期限案例仍使用獨立總期限。`filicon-gmail-mcp-focused-v2.log` 的重新導向替身未完成回應而逾時，修正替身後保留不接觸目標的斷言。最終 `filicon-gmail-mcp-focused-v7.log` 通過 MCP XCTest、24 項 MCP Swift Testing 與 14 項 App 測試，涵蓋固定 Google URL／scope、既有伺服器不覆蓋、無效 client 不建立設定、目的地替換、舊 OAuth 格式、重新導向、標準握手及隔離 Keychain。初次使用 ImageRenderer 的 Form 預覽是空白；改用原生 hosting view 後，以英文、繁中、日文和 380／650 點寬度產生畫面，人工檢視英文與繁中窄版，並以 OCR 檢查英文標題。七語各 1,940 keys、0 missing。

首次完整 `filicon-gmail-mcp-final-full.log` exit 1：App 1,107 項測試通過，但 FiliconTests 程序未輸出完成摘要，也沒有明確單項失敗或對應崩潰報告；該輪不計為通過。`filicon-gmail-mcp-core-retry.log` 的 1,329 項核心測試單獨重跑通過；事後螢幕未鎖定，原終止原因仍未確認。

`filicon-gmail-mcp-final-full-v2.log` exit 0：各 bundle 合計 3,009 項 Swift Testing，其中 7 項選擇性 live Codex 測試略過，XCTest 零失敗；另有 6 筆原因未確認的 Core Data XPC 診斷。`filicon-gmail-mcp-final-release.log` Release 建置 exit 0，含既有棄用警告；`filicon-gmail-mcp-final-native.log` 獨立原生 Debug 建置成功，關閉簽章且未執行 App。這些隔離測試不算真實 Google、Codex 或其他服務驗收，也不是正式簽章、公證或乾淨安裝驗收。

## MCP OAuth 權杖更新（2026-11-07）

OAuth provider 發給的 access token、refresh token、公開 client ID、token endpoint 與到期資訊現在一起保存在受保護的 Keychain 項目，帳號／伺服器 JSON 只保存引用。請求會在已知期限前更新，或在收到同來源 401 後使用 refresh token 更新；讀取／探索請求可重試一次，工具呼叫不自動重送，並提示先確認遠端結果。舊版已授權帳號只有 access token，須重新授權才能取得 provider 發出的 refresh token；provider 未提供 refresh token 時仍須在到期後重新授權。此功能目前使用 public client，並不支援需要 client secret 的 provider。

同一 credential store 以引用為單位協調更新與刪除；更新回應提供新 refresh token 時先保存整組資料，寫入失敗時在程序存活期間保留新資料供後續重試。這不能保證 provider 已輪替而回應遺失、或尚未持久化就當機時仍能恢復；可能需要重新授權。不同程序或直接存取 Keychain 的非合作程式不受此鎖協調。開始新 OAuth 授權仍先使舊授權失效；本機登出亦不撤銷 provider 上已發出的權杖。實際 provider 與正式上線驗收仍待完成。

本節取代下方歷史紀錄中「refresh token 尚未保存或更新」的當時狀態；協定依據見 [OAuth 2.0 RFC 6749](https://www.rfc-editor.org/rfc/rfc6749.html#section-6) 及 [HTTP 401 RFC 9110](https://www.rfc-editor.org/rfc/rfc9110.html#section-15.5.2)。

`filicon-mcp-oauth-refresh-focused-v2.log` 因到期處理的 Swift 初始化錯誤編譯失敗，修正後 `filicon-mcp-oauth-refresh-focused-v4.log` 通過 49 項 MCP XCTest、24 項 MCP Swift Testing 和 9 項 App 測試。涵蓋輪替與重啟讀取、並行 401、寫入失敗及不明結果、更新期間登出、無 refresh token、錯誤與欄位驗證、HTTP 請求重試、關閉期間的憑證解析，以及隔離 Keychain／假 token 服務；不等同真實 provider 驗收。

首次完整 `filicon-mcp-oauth-refresh-final-full.log` exit 1：一項郵件通道的晚到回應案例未在期限內到達預期狀態；單獨 `filicon-oauth-refresh-mailbox-repeat-{1,2,3,4,5}.log` 均通過，但原失敗原因未確認。首次完整回歸不計為通過。

`filicon-mcp-oauth-refresh-final-full-v2.log` exit 0：各 bundle 合計 3,004 項 Swift Testing，其中 7 項選擇性 live Codex 測試略過，XCTest 零失敗；另有 6 筆原因未確認的 Core Data XPC 診斷。`filicon-mcp-oauth-refresh-final-release.log` Release 建置 exit 0，含既有棄用警告；`filicon-mcp-oauth-refresh-final-native.log` 獨立原生 Debug 建置成功，關閉簽章且未執行 App。略過案例不算真實服務驗收，這些建置也不是正式簽章、公證或乾淨安裝驗收。

## MCP 連線與設定並行（2026-11-07）

`filicon-mcp-service-coordination-red.log` 使用暫停的假連線重現：移除伺服器後，晚完成的舊連線仍能執行工具及重建目錄；舊連線失敗會恢復已移除的錯誤狀態；先前的設定更新在等待關閉連線時可能覆蓋較新的設定。現在設定變更會在等待關閉之前先失效該伺服器的既有連線及建立嘗試，同一版本的並行建立會共用進行中的嘗試；完成與失敗均須核對版本才能發布。移除後重加完全相同設定也有不同版本。工具和資源結果在交付前再核對連線；若工具已開始執行時設定變更，會提示遠端結果可能不明，不能宣稱已撤回遠端動作。這些協調限於同一 MCPService 實例，已提交至遠端的操作無法由此撤銷。

`filicon-mcp-service-coordination-focused-v2.log` 通過 6 項連線競態 XCTest、24 項 MCP Swift Testing 和 8 項 App 測試，涵蓋移除、晚到錯誤、重疊更新、相同設定重加、全部斷線及已開始的工具呼叫。假連線不等於真實 MCP 服務驗收；OAuth refresh token 更新仍未完成。

首次完整回歸 `filicon-mcp-service-coordination-final-full.log` exit 1：外掛目錄取消測試未觀察到預期的兩次停止、並行附件安裝測試回報損壞，以及通道測試未在期限內觀察到第二筆事件。這一輪不算通過。受控的 `filicon-attachment-install-race-red.log` 將安裝暫停於目的檔已出現而暫存硬連結尚未移除的時點，三種寫入路徑均重現誤判；改為排他性原子搬移後，`filicon-mcp-and-attachment-recovery-focused-v1.log` 的三種路徑與既有附件安全案例通過，未放寬連結或內容檢查。檔案系統若不支援排他搬移會回報失敗，不會覆寫既有檔案。

外掛取消測試現以個別請求的啟動和停止事件同步，避免固定延遲下請求尚未開始或停止回呼尚未送達。通道測試單獨重跑五次通過；檢視後發現測試在重啟監聽器後未等待替代串流就緒，事件可能送至舊測試串流，現增加明確就緒等待。這兩項調整不證明原始整輪失敗的唯一原因，仍須完整回歸。

最終 `filicon-mcp-service-attachment-final-full-v2.log` exit 0：各 bundle 合計 3,003 項 Swift Testing，其中 7 項選擇性 live Codex 測試略過，XCTest 零失敗；另有 6 筆原因未確認的 Core Data XPC 診斷。`filicon-mcp-service-attachment-final-release.log` Release 建置 exit 0，含既有棄用警告；`filicon-mcp-service-attachment-final-native.log` 獨立原生 Debug 建置成功，關閉簽章且未執行 App。略過案例不算真實服務驗收，這些建置也不是正式簽章、公證或乾淨安裝驗收。

## MCP 帳號與憑證保存（2026-11-07）

隔離測試 `filicon-mcp-account-durability-red.log` 重現帳號儲存失敗時先刪除舊憑證、共用憑證遭提前刪除、登出後沿用舊 Authorization，以及已移除帳號由舊設定復活。現在先持久化帳號變更及待清理引用，再嘗試刪除憑證；同一帳號庫或共用設定儲存中仍引用的憑證會保留。刪除結果不明或失敗時保留清理佇列，後續啟動、帳號重載、重新整理或設定變更可重試。已移除 runtime 使用持久化標記防止舊設定自動復活，使用者明確新增時可重用識別碼。HTTP runtime 以帳號狀態重建 Authorization；手動重新授權採用每次獨立的 Keychain 引用，並在保存前核對帳號狀態。

OAuth 回傳後同樣以待授權帳號狀態核對提交，失敗時清理未提交的測試或使用者憑證；啟動 OAuth 仍會先移除舊授權，refresh token 仍未儲存或自動更新。這些保障限定同程序中合作的單一帳號庫及共用設定儲存實例，不保證其他程序、其他儲存實例或直接編輯檔案的程式遵守；遠端管理操作也無法在本地保存失敗時回滾。刪除以冪等操作為前提，未能辨識的其他憑證使用者不在保證範圍。帳號檔支援讀取舊陣列及 schema 1，寫入後升為 schema 2；舊版程式無法讀取，降版前須備份。原有檔案保護未降低。

最初 `filicon-mcp-account-durability-focused-v1.log` 中測試程序以 SIGBUS 結束，原因未確認，當時檢查螢幕未鎖定；後續獨立重跑不代表已找出原因。`filicon-mcp-account-durability-focused-v3.log` 通過帳號持久化與 OAuth 傳輸 XCTest、24 項 MCP Swift Testing 及 8 項 App 測試，涵蓋保存失敗、共用引用、清理失敗與不明結果後重啟、舊格式升級、並行變更及登出期間晚到權杖。使用隔離資料和合成 Keychain，並非真實服務驗收；七語字串檢查各 1,931 keys、0 missing。

`filicon-mcp-account-durability-final-full.log` exit 0：各 bundle 合計 3,002 項 Swift Testing，其中 7 項選擇性 live Codex 測試略過，XCTest 零失敗；另有 4 筆原因未確認的 Core Data XPC 診斷。略過案例不算真實服務驗收。`filicon-mcp-account-durability-final-release.log` Release 建置 exit 0，含既有棄用警告；`filicon-mcp-account-durability-final-native.log` 獨立原生 Debug 建置成功，關閉簽章且未執行 App，不是正式簽章、公證或乾淨安裝驗收。

## MCP OAuth 授權邊界（2026-11-07）

`filicon-mcp-oauth-safety-red.log` 使用隔離 URLProtocol 與假授權代碼重現：權杖回應完整下載後才檢查上限；不符預期或非 HTTPS 的端點仍可能先收到請求；取消被包成一般網路錯誤；授權設定在 prepare 後改變仍可交換；取消、全部取消或新嘗試後，已開始交換的舊嘗試仍可回傳權杖。`filicon-mcp-oauth-query-red.log` 另重現 endpoint 預先帶入 `state`、`redirect_uri` 或 token 交換欄位時會形成歧義。這些是 coordinator／transport 的隔離案例；App 原本也有 account attempt 檢查，不能把每個 library 紅燈都描述成已證實的 App 權杖提交。

現在 token 請求在送出前核對 HTTPS、精確端點及 POST，逐段限制 1 MiB、30 秒期限並拒絕所有重新導向，即使注入的 session delegate 允許轉址亦然。`filicon-mcp-oauth-response-origin-red.log` 另重現自訂 transport 回報不同端點或 3xx 時，原 coordinator 仍可能接受回應；現在 coordinator 也核對其回報的 endpoint 與 status，這不保證惡意 transport 回報的資料真實。授權／token URL 拒絕預先指定由流程管理的協定欄位，仍允許 `login_hint` 等無衝突的提供者參數。Prepared request 綁定完整設定；交換後重新檢查取消、generation 與期限，`cancelAll` 也失效已進入交換的嘗試。App 入口另有真實 loopback／fake transport 的登出中斷測試，檢查晚到憑證不會寫入該測試帳號。回應已從遠端領取後無法自動撤銷，外部程式在最後檢查後仍須依自己的生命週期邊界驗證；這不代表真實 Google／其他服務驗收。Refresh token 仍未持久保存或自動更新，Gmail 連接器與安裝卡仍未實作。

拒絕重複協定欄位的依據是 [OAuth 2.0 RFC 6749](https://www.rfc-editor.org/rfc/rfc6749.html) 對 endpoint query、TLS、POST 及重複參數的規定；PKCE 欄位見 [RFC 7636](https://www.rfc-editor.org/rfc/rfc7636.html)。`filicon-mcp-oauth-safety-focused-final.log` 通過 10 項傳輸／邊界 XCTest、24 項 MCP Swift Testing 與 7 項 App 測試；`filicon-mcp-oauth-timing-{1,2,3}.log` 的傳輸邊界測試各自通過。外部服務、資料及權杖均使用測試替身；App 套件中既有其他案例使用隨機識別的合成 Keychain 項目，不能當作真實帳號驗收。

首次完整 `filicon-mcp-oauth-safety-final-full.log` 因發現前述 transport 回報端點缺口而由本輪主動中止，exit 130，不計作完整回歸；修正後須重新執行。

`filicon-mcp-oauth-safety-focused-v5.log` 以最後程式碼通過 11 項傳輸／邊界 XCTest、24 項 MCP Swift Testing 及 7 項 App 測試，另涵蓋自訂 transport 回報錯誤端點、3xx 和 query 控制字元。

`filicon-mcp-oauth-safety-final-full-v2.log` exit 0：各 bundle 合計 3,001 項 Swift Testing，其中 7 項選擇性 live Codex 測試略過，XCTest 零失敗；另有 6 筆原因未確認的 Core Data XPC 診斷及 1,192 筆色彩空間訊息。略過測試不算真實服務驗收。`filicon-mcp-oauth-safety-final-release.log` Release 建置 exit 0，含既有 API 棄用警告；`filicon-mcp-oauth-safety-final-native.log` 獨立原生 Debug 建置成功，關閉簽章且未執行 App，不是正式簽章、公證或乾淨安裝驗收。

## 外掛目錄傳輸與快取（2026-11-07）

`filicon-catalog-transport-red.log` 使用封閉的假 URLProtocol 重現：目錄即使宣告或實際超過 10 MiB，舊實作仍下載完整回應才拒絕；注入自訂 URLSession 時，跨來源重新導向亦會被跟隨。現在每個請求直接設定 delegate，接收時檢查宣告與實際大小、限制 60 秒總期限及最多五次同來源 HTTPS 重新導向；拒絕網址中的憑證／片段，僅在同來源重新導向保留 bearer token。相同限制亦適用於有自訂 delegate 的注入 session。測試不連接真實網路，無法取代真實目錄／TLS 驗收。

`filicon-catalog-cache-red.log` 重現清除快取後舊請求仍能重新寫回，以及手動重新整理失敗被舊資料掩蓋。現在清除會取消等待者並丟棄舊結果；多個等待者共用請求，個別取消不會中斷其他等待者，最後一人取消才停止底層請求。明確重新整理回報錯誤；一般瀏覽只在指定的暫時網路錯誤時可回退舊資料。系統時間倒退不再使快取永久新鮮，重複外掛 ID 會拒絕。已經交給畫面或使用者的舊目錄仍可能過時；這不是政策撤銷機制、簽章或來源身分驗證。

設定入口現在在寫入偏好前套用相同網址驗證，既有不合法設定不會自動啟動目錄請求；不刪除原設定。`filicon-catalog-final-related-v2.log` 的 71 項外掛／技能 XCTest 與 3 項 App 測試通過；`filicon-catalog-timing-{1,2,3}.log` 的目錄非同步測試各自通過。涵蓋有寬鬆 session delegate 的跨來源重新導向、同來源授權、重新導向迴圈、大小邊界、逾時、取消、快取失效及時間倒退。`filicon-catalog-localization.log` 七語各 1,930 keys、0 missing。目錄與下載內容仍未驗證簽章或 digest。

`filicon-catalog-final-full.log` exit 0：各 bundle 合計 2,999 項 Swift Testing，其中 7 項選擇性 live Codex 測試略過，XCTest 零失敗。另有 4 筆原因未確認的 Core Data XPC 診斷及 1,192 筆色彩空間訊息；略過測試不算真實服務驗收。`filicon-catalog-final-release.log` Release 建置 exit 0，含既有 API 棄用警告；`filicon-catalog-final-native.log` 獨立原生 Debug 建置成功，關閉簽章且未執行 App，不是正式簽章、公證或乾淨安裝驗收。

## 外掛安裝與設定回復（2026-11-07）

`filicon-plugin-transaction-red.log` 使用隔離資料重現四項問題：未登記的同名目錄被覆蓋、個人匯入取代必要的團隊外掛、必填欄位驗證失敗後憑證已變更，以及安裝紀錄寫入失敗後設定未回復。現在同名目的地必須有相符的已安裝紀錄；更新不得變更擁有者，團隊更新必須符合已保存的 team ID，必要政策不可降級。舊團隊紀錄沒有 team ID 時不自動覆寫；這個識別只是目錄中繼資料，不證明來源或套件真實性。

安裝與移除在同一 installer 中序列化；設定寫入先驗證全部必填欄位、保存原有設定及受影響憑證，操作失敗或取消時嘗試回復。紀錄變更使用同一 store actor 的比較後寫入，避免等待憑證時覆蓋較新的紀錄；成功更新保留上一版於 `plugins/.Replaced`，移除仍移至 `.Removed`。若檔案或設定無法回復，明確回報並保留可用的復原副本。App 的 Keychain adapter 僅將明確的項目不存在視為空值，其他讀取錯誤會中止操作；測試使用模擬錯誤，尚非實際鎖定 Keychain 驗收。

`filicon-plugin-transaction-final-focused-v3.log` 共 57 項外掛／技能 XCTest 與 2 項 App 測試通過，涵蓋更新成功、備份、Team ID 與政策、安裝／移除持久化失敗、寫入後憑證失敗、回復失敗、等待中及寫入期間取消、並行紀錄更新，以及 App 同名目錄錯誤顯示。隔離測試不使用真實帳號或憑證。序列化與比較寫入限於合作的單一 installer／store 實例；不同程序、直接改檔、非合作實例及斷電中途不受這個交易保證。舊版團隊外掛缺乏可信來源時需要另行遷移；復原副本需自行管理，且可能含敏感檔案。

`filicon-plugin-transaction-final-full.log` exit 0：各 bundle 合計 2,999 項 Swift Testing，其中 7 項選擇性 live Codex 測試略過，XCTest 零失敗。另有 3 筆原因未確認的 Core Data XPC 診斷及 1,192 筆色彩空間訊息；略過測試不算真實服務驗收。`filicon-plugin-transaction-final-release.log` Release 建置 exit 0，含既有 API 棄用警告；`filicon-plugin-transaction-final-native.log` 獨立原生 Debug 建置成功，關閉簽章且未執行 App，不是正式簽章、公證或乾淨安裝驗收。

## ZIP 實際內容的解壓前驗證（2026-11-07）

`filicon-zip-forged-red.log` 使用隔離封存檔重現兩個情境：中央目錄與本機檔名不一致時，`ditto` 寫入本機檔名；即使兩份紀錄都謊報較小的展開大小，也可先寫出較大的實際內容，之後才被既有檢查拒絕。現在 ZIP 預檢核對中央與本機紀錄、資料描述、路徑和項目類型，拒絕未列入或重疊的本機資料，並用 zlib 固定大小緩衝區驗證實際展開大小與 CRC；驗證不寫入解壓內容。ZIP64、加密、非標準前綴及非 stored／deflate 格式不支援。目的地必須為空，避免覆蓋既有項目。

`filicon-zip-validation-focused-final.log` 的 41 項外掛／技能測試通過，包含偽造檔名、展開大小、路徑穿越、符號連結、損壞資料和未列入資料，以及系統 `zip`／`ditto` 產生的檔案、空檔和串流資料描述。相容性測試亦發現 `ditto` 無法解開合法的無簽章資料描述；此類 ZIP 在相同預檢後改用系統 `unzip`。兩者皆為系統工具，這些測試不證明兩個解壓器對所有可能額外欄位的解讀一致，也不處理非合作程序在驗證後直接改寫私人快照。目錄 artifact 仍缺少來源簽章或摘要驗證。

`filicon-zip-validation-final-full.log` exit 0：各 bundle 合計 2,999 項 Swift Testing，7 項選擇性 live Codex 測試略過，XCTest 零失敗。日誌另有 6 筆原因未確認的 Core Data XPC 診斷，及 1,192 筆色彩空間相關訊息；上一輪完整回歸也有同數量色彩空間訊息。略過的測試不算真實服務驗收。`filicon-zip-validation-final-release.log` Release 建置 exit 0，含既有 API 棄用警告；`filicon-zip-validation-final-native.log` 的獨立原生 Debug 建置成功，且產生的 App 執行檔連結系統 `libz.1.dylib`。此原生建置關閉簽章，未執行 App，不是正式簽章、公證或乾淨安裝驗收。

## 外掛封存匯入與下載（2026-11-07）

`filicon-plugin-tar-preflight-red.log` 以隔離的 1 MiB 高壓縮檔重現原 tar 解壓先寫入內容才拒絕的情況。現在先檢查 tar 目錄中的路徑、項目類型、數量、宣告大小與總壓縮比；ZIP 仍使用既有中央目錄檢查。解壓執行程序限制輸出與時間，並處理取消；封存來源先複製到有大小上限的私人快照，避免原路徑在檢查與解壓之間被替換。手動匯入改用同一次暫存內容驗證並安裝，目錄下載改為 HTTPS 限量串流到專屬目錄，不再刪除共用暫存區的同名檔案。

`filicon-plugin-focused-final.log` 的 36 項外掛／技能 XCTest 通過，包含真實 tar、ZIP 替換、取消、執行程序輸出上限、假 HTTP 回應與來源替換；測試使用隔離檔案及假網路。目錄 artifact 目前只比對 ID／版本，沒有簽章或摘要驗證；任意其他程序直接更改檔案、真實目錄重新導向及外部連線仍未完整驗證。私人快照有額外磁碟與複製成本。真正 Gmail 設定卡、真實服務、乾淨 Mac、正式簽署及公證仍未驗收；[OpenAI 官方文件](https://learn.chatgpt.com/docs/mcp-server)亦將現有 Codex app-server 介面列為實驗性且不支援正式環境。

`filicon-plugin-archive-final-full.log` exit 0：各 bundle 合計 2,999 項 Swift Testing，7 項選擇性 live Codex 測試略過，XCTest 零失敗；另有 3 筆原因未確認的 Core Data XPC 診斷。這些略過的測試不算真實服務驗收。`filicon-plugin-archive-final-release.log` Release 建置 exit 0，含既有 API 棄用警告；這不是正式簽章或公證。

## 大附件驗證與既有副本完整性（2026-11-07）

`filicon-attachment-existing-corruption-red.log` 重現接收資料時，已損壞的現存 blob 被新增引用；`filicon-selected-store-integrity-red.log` 另重現直接選檔會重用損壞 blob，或沿 shard 符號連結寫到其他目錄。現在既有副本必須與輸入逐段一致，選檔來源與儲存目錄使用固定描述符、拒絕符號連結及非正規檔案，並檢查複製期間來源是否改變；資料安裝保留原有的 `completeFileProtectionUnlessOpen` 寫入設定。測試涵蓋同長度損壞、8 個分段邊界／副本位置組合、符號連結、硬連結、FIFO、目錄與隔離恢復；直接修改路徑的非合作程序仍不受生命週期鎖協調。

以隔離測試將 200 MiB 影片重建為 active 與 quarantine 雙副本，再以相同資料重暫存，分別在修改前後各跑三次。修改前 `filicon-attachment-benchmark-before*.log` 的程序峰值 RSS 約 1.466–1.531 GB；最終 `filicon-attachment-benchmark-pool-{1,2,3}.log` 約 281.2 MB。量測包含測試程序與其資料配置，只代表此 Mac 上該合成情境，不代表整個 App 的記憶體上限或正式負載。改善來自分段比對及釋放讀取暫存物件；未依少量快取敏感測試宣稱通用速度改善。

`filicon-attachment-streaming-final-related.log` 的 61 項核心／通道與 129 項 App 測試通過。最初完整回歸 `filicon-attachment-streaming-pool-final-full.log` 有一項例行工作確認測試未在等待期限內到達預期狀態；該案例單獨六次及後續完整回歸均通過，但初次失敗原因未確定。先前 `filicon-attachment-streaming-final-full.log` 因發現進一步記憶體改善而主動終止，不計作完整回歸。相同程式的 `filicon-attachment-streaming-pool-final-full-v2.log` exit 0：Swift Testing 各 bundle 合計 2,999 tests、7 項 opt-in live Codex tests skipped，XCTest 零失敗；另有 6 筆原因未確認的 Core Data XPC 診斷。`filicon-attachment-streaming-pool-final-release.log` 的 Release 建置 exit 0，含既有棄用警告。實際服務、乾淨 Mac、正式簽署及公證仍須另行驗收。

## 附件重複副本的保全（2026-11-07）

`filicon-attachment-duplicate-safety-red.log` 在隔離資料上重現：active 與 quarantine 同時有同名項目時，原 restore／quarantine 會直接移除來源，即使它是唯一完整副本或同名目錄。現在只有兩份都是直接正規檔案、各自符合檔名所代表的 SHA-256，且檔案在讀取期間未改變，才會移除多餘副本；損壞、目錄、符號連結或硬連結會報錯並保留原狀。取消後的清理仍可完成已開始的驗證與隔離；此保證依賴合作程序遵守附件生命週期鎖，直接修改路徑的其他程式不受協調。

`filicon-attachment-duplicate-safety-final-related.log` 首次相關回歸的副本測試通過，但草稿預覽測試因帳號還原後的非同步草稿載入尚未完成而失敗。啟動現會等待當前帳號／對話的草稿還原，既有 generation 檢查仍保護期間的輸入與導航。修正後 `filicon-attachment-duplicate-safety-fixed-related.log` 的 47 項生命週期與 130 項 App 測試通過；`filicon-attachment-duplicate-safety-repeat-{1,2}.log` 再各通過 130 項。包含 6 種副本內容、4 種連結、目錄、取消清理、實際 reconcile 與修復後重試；代理人提問文件亦依已驗證的直接聊天與受支援 peer 路徑更新。

`filicon-attachment-duplicate-safety-final-full.log` exit 0：Swift Testing 各 bundle 合計 2,992 tests、7 項 opt-in live Codex tests skipped，XCTest 零失敗；另有 6 筆原因未確認的 Core Data XPC 診斷。`filicon-attachment-duplicate-safety-final-release.log` 的 Release 建置 exit 0，含既有棄用警告。這些是隔離資料與假服務的結果；大檔重複驗證效能、實際服務、乾淨 Mac、正式簽署及公證仍須另行驗收。

## 損壞附件的恢復隔離（2026-11-06）

中斷送出恢復遇到單一損壞／遺失檔案或訊息不一致時，保留該項的草稿與送出標記，繼續處理其他項目，再回報第一個完整性錯誤；系統性儲存錯誤與取消仍會停止該次處理。啟動時遇到損壞的既有附件，仍會為其他正常附件補齊引用，但跳過當輪附件清理，避免移動或刪除可疑資料。對話草稿載入只恢復同一帳號及對話的標記，不再因其他對話的損壞資料誤報失敗。損壞項目仍需修復後重試；這不是對任意外部寫入或所有儲存故障的自動修復。

`filicon-attachment-recovery-isolation-app.log` 的 42 項生命週期與 2 項實際 App 測試通過，涵蓋同帳號與跨帳號隔離、損壞檔案和不一致訊息、正常項目繼續恢復、修復後重試及切換對話。先前 `filicon-attachment-recovery-isolation-full.log` 因發現需要增加對話範圍隔離而主動終止，不計作完整回歸。最終 `filicon-attachment-recovery-isolation-final-full.log` exit 0：Swift Testing 各 bundle 合計 2,987 tests、7 項 opt-in live Codex tests skipped，XCTest 零失敗，另有 4 筆原因未確認的 Core Data XPC 診斷。`filicon-attachment-recovery-isolation-final-release.log` 的 Release 建置 exit 0，含既有棄用警告。測試使用隔離資料；實際服務、乾淨 Mac、正式簽署及公證仍須另行驗收。

## 暫存附件送出與中斷恢復的完整性（2026-11-06）

草稿送出準備、暫存附件提交與已保存訊息的中斷恢復，現在在更改持久化歸屬前，驗證索引所指向的 active／quarantine 實體檔案。整批草稿先逐一驗證，全部通過後才寫入送出標記；驗證失敗時保留暫存上傳與恢復標記，修復後可重試。檢查在合作中的附件生命週期鎖內執行，不保證能阻止未遵守該鎖的程式直接修改資料。大檔重複雜湊的效能尚未完成正式負載驗收。

`filicon-attachment-handoff-integrity-app.log` 的 40 項生命週期與 127 項 App 恢復測試通過，包含同長度損壞檔案、整批草稿不建立部分標記、恢復保留與修復後重試，以及實際 App 保留未送出文字和附件。先前 `filicon-attachment-handoff-integrity-full.log` 因使用者暫停而終止，不能作為完整回歸。恢復後的 `filicon-attachment-handoff-integrity-resumed-full.log` exit 0：Swift Testing 各 bundle 合計 2,983 tests、7 項 opt-in live Codex tests skipped，XCTest 零失敗，另有 4 筆原因未確認的 Core Data XPC 診斷。`filicon-attachment-handoff-integrity-release.log` 的 Release 建置 exit 0，包含既有棄用警告。隔離測試不能取代真實服務、乾淨 Mac、正式簽署及公證驗收。

## 附件引用的內容完整性（2026-11-06）

既有附件新增引用時，現在先以固定目錄及檔案描述符分塊核對長度與 SHA-256，並檢查讀取期間檔案是否改變；若 active 與 quarantine 同時存在，驗證與後續 restore 相同的 active 副本。接收資料建立引用時，也先核對宣告的 digest 與大小，才安裝檔案。這避免同長度的損壞檔案取得新引用，以及不匹配的資料先留下額外 CAS 檔案。檢查與引用寫入都在合作中的 attachment lifecycle 鎖內；直接修改檔案或不遵守鎖的舊版本仍不在此保證範圍。

`filicon-attachment-integrity-final.log` 的 37 項生命週期及 127 項 App 整合測試通過，包含 active／quarantine 損壞、錯誤 digest／大小、重啟恢復及 30 個代理人圖片案例。先前無並行上限的 `filicon-attachment-integrity-integration.log` 有三項 issues：配額重試可能在測試讀取兩份狀態之間完成，另有重送測試在 UI 恢復 gate 解除前觸發；測試改為控制重試與等待可觀察的恢復狀態，保留原失敗紀錄。完整 `filicon-attachment-integrity-full.log` exit 0：Swift Testing 各 bundle 合計 2,979 tests、7 項 opt-in live Codex tests skipped，XCTest 零失敗；另有 3 筆 Core Data XPC 診斷，原因未確認。

完整回歸後，高並行 `filicon-attachment-integrity-parallel-final.log` 又顯示一項測試有相同的配額重試競爭；修正該測試及另一個有相同時間假設的測試後，產品程式未再變更。`filicon-attachment-integrity-parallel-final2.log` 與 `filicon-attachment-integrity-repeat-{1,2}.log` 的 127 項 App 整合測試連續三次通過。`filicon-attachment-integrity-release.log` 的 Release 建置 exit 0，含既有 Keychain API 棄用警告。這些是隔離資料與假服務的結果，不能取代實際服務、乾淨 Mac、正式簽署及公證驗收。

## 通道待交接事件的公平輪詢（2026-11-06）

`channel-handoff-fairness-red-v2.log` 在實際 App 入口重現：前 50 筆待交接事件持續因識別衝突而失敗時，原 worker 每次都只重試這 50 筆，後續健康事件無法處理。現在每輪仍最多嘗試 50 筆，但會記住同一帳號下接續掃描的順序；失敗項目保留並在繞行後再試。若另一實例已移除下一筆，會從原快照中仍存在的後繼項目繼續，不會永遠回到前 50 筆。帳號變更仍由原執行票據與來源 fence 保護。

`channel-handoff-fairness-related-v1.log` 的 51 tests／5 suites 通過，包含實際 App 的 50 筆失敗與後續健康事件、另一實例先確認下一筆、重複交付及跨帳號隔離；`channel-handoff-fairness-repeat-v1.log` 的 11 項相關測試連續六輪通過。完整串行 `channel-handoff-fairness-full-v1.log` exit 0：2,904 tests／299 suites、7 項 live Codex 測試預設略過，另有 5 項 Core Data XPC 診斷。原生 Debug、全新獨立 Debug／Release 建置與各自驗證通過，日誌為 `channel-handoff-fairness-native-v1.log`、`channel-handoff-fairness-package-{debug,release}-v1.log` 及其 `-verify-v1.log`。

輪詢位置只在 App 記憶體中，重啟會從最早項目重新掃描；此修正不保證失敗事件的嚴格順序，也不解決已撤銷來源的待交接管理、目標在首次接收時擷取、舊版混用或 10,000 筆容量限制。以上為隔離假通道與 ad-hoc 簽章，真實平台、正式簽署及公證仍待驗收。

## 收據查詢記憶體用量（2026-11-06）

封存查詢仍會逐段讀取、驗證雜湊及每筆紀錄，並以 key 集合檢查重複；現在只保留符合查詢或待封存 key 的完整收據，不再保留整段所有收據物件。追加封存時仍會拒絕已存在的 key。`workflow-receipt-memory-related-v1.log` 的 59 tests／5 suites 通過，新增案例確認目標以外的損壞／重複紀錄仍被拒絕，且已存在 key 不能被追加。

`workflow-receipt-isolated-benchmark-v1.log` 使用同一份 28,243,486 bytes、99,488 筆集中於單一分片的合成資料，以 `swiftc -Onone` 分別編譯變更前後的掃描器，交錯各執行三輪、每輪四次查詢。測試程序峰值 RSS 由約 144.7–145.0 MB 降至 64.9–67.4 MB；耗時分別為 2.99–3.29 秒與 2.84–3.27 秒，波動重疊，不宣稱速度改善。這是隔離程序的集中壓力情境，不代表整個 App 的記憶體上限、Release 效能或長期流量；查詢仍隨相關分片資料量增加，key 集合亦隨單段筆數增長。

完整串行 `workflow-receipt-memory-full-v1.log` exit 0：2,903 tests／299 suites、7 項 live Codex 測試預設略過，另有 6 項 Core Data XPC 診斷。`workflow-receipt-memory-repeat-v1.log` 的完整性、輪替與 App 入口重點案例連續六輪通過；原生 Debug、全新獨立 Debug／Release 建置與各自驗證通過，日誌為 `workflow-receipt-memory-native-v1.log`、`workflow-receipt-memory-package-{debug,release}-v1.log` 及對應 `-verify-v1.log`。這些結果不取代長期效能、真實平台、正式簽署與公證驗收。

## 收據讀取的系統錯誤與截斷（2026-11-06）

`workflow-receipt-read-error-red-v1.log` 使用真實 `pread` 錯誤重現：封存讀取原先把系統 I/O 錯誤與檔案提早結束都回報為格式損壞。現在保留 I/O 的 POSIX 錯誤碼，繼續在 `EINTR` 時重試；真正的提早 EOF 和不合法的讀取長度仍視為資料損壞，不會接受不完整收據。`workflow-receipt-read-error-related-v1.log` 58 tests／5 suites 通過，涵蓋真實目錄讀取錯誤、截斷及工作流程與實際事件入口。此修正保留錯誤來源，不能單憑它宣稱所有下游重試情境均已驗收。

完整串行 `workflow-receipt-read-error-full-v1.log` exit 0：2,902 tests／299 suites、7 項 live Codex 測試預設略過，另有 5 項 Core Data XPC 連線診斷。原生 Debug、全新獨立 Debug／Release 建置及各自驗證通過，日誌為 `workflow-receipt-io-native-v1.log`、`workflow-receipt-io-package-{debug,release}-v1.log` 及對應 `-verify-v1.log`。以上為隔離測試與 ad-hoc 簽章，正式簽署、公證、真實平台與長期效能驗收仍待完成。

## 工作流程收據分段輪替（2026-11-06）

`workflow-receipt-rollover-red-v1.log` 使用縮小的分段上限重現：單一分片寫滿後，即使仍有空間也不能接收新事件。現在每個分片可依序增加檔案，每段仍有 128 MiB 上限；原分片檔名與資料保留，主紀錄明確保存後續各段的已提交長度、筆數與雜湊。查詢封存時會檢查該分片的所有已提交分段，任何一段損壞或缺失都會拒絕該查詢，不因先前段找到收據而掩蓋問題。新段先同步寫入，再由主紀錄提交；中斷時未提交段不生效，重試可安全覆寫其未提交內容。

執行紀錄升為 schema 5，可讀 schema 1–4 及原有單段封存；舊版程式不能讀取更新後格式。`workflow-receipt-rollover-related-v1.log` 的 65 tests／6 suites 涵蓋單次大量舊紀錄遷移、多次輪替、跨段去重與內容衝突、中斷後重試、分段遺失／損壞／符號連結、錯誤格式拒絕、多實例競爭，以及實際 App 入口重開後去重；`workflow-receipt-rollover-repeat-v1.log` 七項重點測試連續六輪通過。

完整串行 `workflow-receipt-rollover-full-v1.log` exit 0：2,901 tests／299 suites、7 項 live Codex 測試預設略過，另有 2 項 Core Data XPC 連線診斷。原生 Debug、全新獨立 Debug／Release 建置與各自驗證通過，日誌為 `workflow-receipt-rollover-native-v1.log`、`workflow-receipt-rollover-package-{debug,release}-v1.log` 及對應 `-verify-v1.log`。查詢仍須讀取並驗證相關分片的所有已提交段，極長期資料量下的效能未完成驗收；磁碟容量、異常中斷留下的未參照檔案及備份／還原整個資料根目錄仍需處理。以上是隔離測試及 ad-hoc 簽章，正式簽署、公證與真實平台驗收仍未完成。

## 更新簽章金鑰傳遞（2026-11-06）

`release-key-argument-red-v1.log` 以隔離的發行腳本和假金鑰重現：公鑰產生器收到一個命令列參數，原流程會將更新簽章私鑰放入程序參數。現在由標準輸入傳遞，並從公鑰產生器的環境移除該變數；產生器拒絕命令列參數及過大的輸入。`release-key-stdin-focused-v1.log` 的 5 項測試通過，涵蓋假金鑰的實際 Ed25519 公鑰、無效輸入、參數與環境、發行網址預檢及封裝 stub。私鑰仍由發行程序持有並供後續 feed 簽署使用，這不是對同一使用者所有程序或記憶體的保密保證；未使用真實金鑰或執行正式發行。

## 發行網址預檢（2026-11-06）

`release-url-preflight-red-v1.log` 使用隔離的發行腳本副本與封裝 stub 重現：沒有主機、無效／超範圍連接埠及不完整 IPv6 等網址會通過舊的字串預檢，並在建立發行目錄後才遇到後續問題。現在更新來源及 release notes 網址均先解析 HTTPS、主機、連接埠、IPv6 與跳脫語法，拒絕憑證、查詢、片段、空白及反斜線，且在讀取更新簽章金鑰或建立產物之前失敗。網址經標準輸入傳給驗證器，不把其內容放入命令列。

`release-url-preflight-focused-v2.log` 的隔離測試以更新來源及 notes 兩條入口檢查 13 類不合法網址，確認既不建立發行目錄也不到封裝步驟；另確認無效網址不會觸發 Keychain 查詢，合法 HTTPS／IPv6 到達 stub。這不是實際簽署或發行，尚需原本的正式環境驗收。

## Codex 正式環境與驗證方式限制（2026-11-06）

唯讀確認本機 `codex-cli 0.166.0-alpha.6` 的 `codex app-server --help` 仍將 app-server 標示為 experimental。當時 Filicon 的推論橋接與模型目錄均使用此命令。OpenAI 將 app-server 列為實驗介面，正式環境需依上游支援狀態驗收。[Codex MCP 遷移文件](https://learn.chatgpt.com/docs/mcp-server)

OpenAI 的 [app-server 驗證文件](https://learn.chatgpt.com/docs/app-server#auth-endpoints) 另區分本機／開源應用與商業或託管服務：前者可繼續既有驗證並建議遷移至 Sign in with ChatGPT；文件表示後者從未獲准使用 app-server 驗證。README 已補上此區別。是否採用何種發行模式及是否取得適用的上游授權尚未確定；單獨變更登入方式也不會消除 app-server 命令的正式環境限制。

## 發行政策與離線資源驗證（2026-11-06）

在 Mac 鎖定期間，以不含使用者資料的隔離 fixture 驗證發行輔助政策：`release-policy-entitlements-v1.log` 11 項測試通過；`release-policy-resource-signing-v1.log` 7 項測試、84 個 assertions 通過；`release-policy-localization-v1.log` 七語各 1,896 keys、零缺漏。這些檢查不等於實際 Developer ID 簽章、Gatekeeper 或公證驗收。

`release-policy-katex-v1.log`／`release-policy-mermaid-v1.log` 最初因缺少匯入來源封存檔而分別略過 2／3 項測試。依專案鎖定檔從公開 npm registry 取得 Mermaid 及 72 個元件封存檔，逐一核對 SHA-512，元件另核對鎖定的大小與 SHA-256；73 個檔案共 34,343,089 bytes，留於 `.build/validation/release-inputs-v1/`。`release-policy-katex-import-v1.log` 6 項測試／127 assertions、`release-policy-mermaid-import-v1.log` 9 項測試／420 assertions 均通過，兩者皆零略過，涵蓋重複匯入與來源資源位元組一致、目的地符號連結及缺檔拒絕。未執行下載的套件程式。

這批只補足發行政策和離線資源的隔離證據；受保護資料的實際 App 整合及完整回歸仍待解鎖，正式簽章、公證、乾淨安裝和真實平台驗收仍待完成。

## 工作流程事件收據封存（2026-11-06，驗證進行中）

`workflow-receipt-capacity-red-v1.log` 以舊版格式的 100,000 筆已完成收據重現：即使沒有待執行目標，新事件也因固定筆數上限遭拒。現有實作將已完成收據分片追加至受保護的獨立檔案，主執行紀錄保存各分片的已提交長度、筆數與 SHA-256；新事件及待執行目標仍由主紀錄保存。舊事件重送會查詢封存並核對原內容、帳號與觸發條件，不因封存而重新執行。分片先同步寫入，再由主紀錄原子提交參照；中斷後超出已提交長度的尾端資料不生效，重試會重新寫入。

檔案格式升為 schema 4，可讀取 schema 1–3；舊版程式不能讀取新版紀錄。封存目錄與主紀錄位於同一資料根目錄，備份和還原必須保留兩者；分片損壞、遺失、被替換為符號／硬連結或權限不安全時，受影響事件會失敗，不假裝是新事件。每個分片目前有 128 MiB 上限，磁碟容量、極長期效能、斷電後檔案系統保證及異常中斷留下的未參照目錄仍需考量；此設計不是無限容量或完整備份方案。

`workflow-receipt-capacity-focused-v1.log` 驗證 100,000 筆舊收據遷移後仍可接收新事件並識別舊重送；`workflow-receipt-archive-focused-v4.log` 驗證中斷前後重試、已有入場的取消、寫入已提交但回報失敗、存活中的待辦、不同實例競爭，以及 256 個分片的重開。`workflow-receipt-archive-related-v1.log` 的 53 tests／6 suites 通過。後續補充了目錄／硬連結檢查與實際 App 入口測試；`workflow-receipt-archive-integration-v1.log` 遇到受保護暫存檔 `Operation not permitted`，該輪未通過，解鎖後仍須重跑並完成完整回歸，不將本節視為最終驗收。

原生 Debug 及全新獨立 Debug／Release 的建置與各自套件驗證通過，日誌為 `workflow-receipt-archive-native-v1.log`、`workflow-receipt-archive-package-{debug,release}-v1.log` 及對應 `-verify-v1.log`；使用 ad-hoc 簽章，尚非正式簽章或公證。

後續 `workflow-receipt-overflow-red-v1.log` 重現待執行佇列滿載時仍先建立無法提交的封存目錄；現在先檢查佇列容量、重複 run ID 與序號，再開始封存。`workflow-receipt-overflow-focused-v2.log` 涵蓋三種拒絕情況並確認主紀錄及封存目錄未改動。最後 source 的原生 Debug、全新獨立 Debug／Release 建置與驗證通過，日誌為 `workflow-receipt-admission-native-v1.log`、`workflow-receipt-admission-package-{debug,release}-v1.log` 及對應 `-verify-v1.log`；受保護資料的整合與完整回歸仍待解鎖後重跑。

`workflow-receipt-synthetic-validation-v3.log` 使用無敏感資料、未加檔案保護的合成唯讀 fixture，在鎖屏期間補充驗證封存內容格式與檔案拒絕規則：17 種正常／損壞／權限／連結情境，以及中斷後未提交尾端不取代主紀錄。另重跑三種入場拒絕情境，4 個測試方法均通過。這些合成讀取不能取代受保護寫入、實際 App 入口或完整回歸。

`workflow-receipt-missing-directory-red-v1.log` 另重現封存目錄遺失時，查詢未曾使用的分片會直接回傳不存在，使新事件可能繼續入場；現在只要已有封存清單，查詢任何分片前都會開啟並檢查目錄。`workflow-receipt-missing-directory-focused-v1.log` 使用合成 fixture 驗證 21 種讀取情境，包含目錄遺失、符號連結及權限不安全時查詢未使用分片均拒絕，正常目錄的未使用分片仍可查詢；另重跑前述入場及中斷尾端檢查。最後 source 的原生 Debug、全新獨立 Debug／Release 建置及驗證通過，日誌為 `workflow-receipt-directory-native-v1.log`、`workflow-receipt-directory-package-{debug,release}-v1.log` 及其 `-verify-v1.log`。受保護寫入、實際 App 入口與完整回歸仍未重跑。

解鎖後 `workflow-receipt-final-integration-v1.log` exit 0：99 tests／6 suites，包含受保護寫入、100,000 筆舊收據、實際 App 入口封存後重送、工作流程持久協調及通道整合。完整回歸 `workflow-receipt-final-full-v1.log` 出現五項子程序輸出或跨程序鎖等待逾時後中止，exit 130；當時多個 iOS 模擬器服務大量使用 CPU，不能直接將全部失敗歸因於負載，相關案例與完整回歸仍須重驗。該輪不計為通過。

五個逾時案例在 `workflow-receipt-timeout-recheck-v1.log` 單獨重跑均通過；重新執行完整串行 `workflow-receipt-final-full-v2.log` exit 0：2,894 tests／299 suites、7 項 live Codex 測試預設略過，日誌另有 4 項 Core Data XPC 診斷。`workflow-receipt-final-repeat-v1.log` 對 100,000 筆遷移、中斷、損壞、入場復原、多實例及實際 App 入口連續六輪通過。這些是隔離 fixture 及 ad-hoc 簽章結果；不取代 live 平台、正式簽署、公證、實機相容性或長期容量驗收。

## 通道 HTTP 回應大小與重新導向（2026-11-06）

`channel-http-limit-red-v1.log` 以超過 16 MiB 的有效 JSON 重現 Slack／Discord 原先會完整接收並接受過大的 API 回應。現在 API 回應以串流讀取，成功回應的資料上限為 16 MiB；附件成功回應限制於已驗證的宣告大小，提前宣告超限或實際串流超限均取消傳輸。非成功回應有獨立預算，避免短附件遇到較長的 429／5xx 錯誤內容時無法依原規則重試。讀取前及取得回應後均檢查 HTTPS、允許的來源與 URL userinfo，且拒絕自動重新導向。

隔離的 Slack／Discord fixture 驗證超大 API 回應、超大 Content-Length、分塊附件超限、停止 listener 時取消下載，以及失敗時不保存 blob 或推進游標；另涵蓋短附件遇到較長 503 內容後重試成功、含 userinfo 的附件 URL 在發出請求前遭拒，以及重新導向不會送往不受信任的目的地。`channel-http-redirect-red-v1.log` 暫時允許重新導向後，兩平台的測試均偵測到送往不受信任來源；保護已還原，最終 `channel-http-limit-repeat-v2.log` 八項測試連續六輪通過。最初的重新導向 fixture 只等到逾時，已修正為立即結束且檢查明確錯誤；`channel-http-limit-full-v1.log` 因測試預期誤改而失敗並中止，已修正，不計為通過。

最後完整串行 `channel-http-limit-full-v2.log` exit 0：2,882 tests／299 suites，7 項 live Codex 測試預設略過；日誌含 6 項 Core Data XPC 連線診斷。原生 Debug、全新獨立 Debug／Release 建置及各自驗證均通過，日誌為 `channel-http-limit-native-v1.log`、`channel-http-limit-package-{debug,release}-v1.log` 及其 `-verify-v1.log`；Release 編譯有棄用警告。

上限限制應用程式累積的個別回應 Data，並非 URLSession／作業系統緩衝、多請求或整個程序的嚴格記憶體上限；16 MiB API 限制可能拒絕真正較大的合法回應，逐 byte 讀取接近附件上限時的效能亦未完成實測。測試使用隔離假 HTTP 與 ad-hoc 簽章，未完成真實平台驗收、Developer ID 簽署或公證，其他上線項目仍待完成。

## 通道積壓的有界快取與需求驅動串流（2026-11-06）

`channel-backlog-rescan-red-v1.log` 在 Slack／Discord 各 205 則訊息的隔離 HTTP fixture 重現重複掃描：處理每 100 則後重新取得剩餘分頁，原本各查詢六頁。現在在單次已驗證掃描後，將尚未交付的訊息以最多 10,000 筆、估計編碼大小加每筆開銷共 8 MiB 的全連線共用預算保留於記憶體，並在掃描開始後 60 秒過期；各頻道仍輪流處理最多 100 則。超額時保留最舊一批並從最後持久游標重新掃描，避免丟訊息；過期或程序中斷同樣依游標重掃。Slack 分頁 token 另有單項 4,096 bytes、累計 2 MiB 及循環檢查。這是快取資料的預算，不是整個程序、HTTP 回應或 fallback 最舊批次的嚴格記憶體上限。

`channel-demand-stream-red-v1.log` 另重現公開串流消費緩慢時的緩衝溢位。Slack／Discord 公開串流改為由下一次讀取需求推動，producer 最多等待一則訊息；消費者取消或釋放串流會取消 producer，錯誤仍傳回呼叫端。這取代下節「公開串流最多緩衝 256 則並報錯」的當時行為；ChannelService 的逐則持久接收與重試契約不變。

隔離測試確認 Slack／Discord 各 205 則只掃描三頁、2,000 則 Slack fixture 掃描 20 頁並依序交付、55 則後中止再依持久游標接收其餘訊息；另涵蓋兩個頻道的處理順序、筆數／大小上限退回、時效與預算釋放、循環／超大分頁 token、慢消費、取消與錯誤。`channel-backlog-cache-related-v2.log` 相關回歸通過；最後取消檢查另由 `channel-demand-stream-focused-v3.log` 與 `channel-backlog-cache-repeat-v3.log` 六輪驗證。中間 `channel-backlog-cache-repeat-v1.log` 顯示舊公開串流消費後仍可能發出下一次請求，已以需求驅動修正，保留該失敗紀錄。

完整串行 `channel-backlog-cache-full-v1.log` exit 0：2,875 tests／299 suites、7 項 live Codex 測試預設略過，另有 4 項 Core Data XPC 連線診斷。原生 Debug、全新獨立 Debug／Release 建置及各自驗證均通過，日誌為 `channel-backlog-cache-native-v1.log`、`channel-backlog-cache-package-{debug,release}-v1.log` 及其 `-verify-v1.log`。以上為隔離假 HTTP 測試和 ad-hoc 簽章驗證；超出快取預算或過期後仍可能重複掃描，極大 HTTP 回應、真實平台限流及長期效能未完成驗收，Developer ID 簽署、公證及其他上線項目仍待完成。

## 通道 listener 背壓與暫時失敗恢復（2026-11-06）

`channel-backpressure-red-v1.log` 以隔離 Slack HTTP 回應及受控 host gate 重現：第一則事件已保存、host 仍在處理時，原 connector 仍繼續抓取後續批次並累積非同步串流。Slack／Discord 的實際 ChannelService listener 現改用逐則等待的入口：每則須完成持久接收及 host callback 才交付下一則並繼續下一輪抓取；選取一批之前仍需掃描相關分頁。直接使用原公開串流的呼叫端改為最多緩衝 256 則，消費太慢時回報明確錯誤，不默默丟棄後繼事件；其他未實作背壓協定的 connector 保留原本串流行為。

`channel-listener-retry-red-v1.log` 另重現 channel store 已原子寫入但回報錯誤後，listener 停止且未處理下一則。Slack／Discord 現對佇列滿載、跨程序衝突、儲存錯誤、指定網路錯誤及 HTTP 429／5xx 使用有上限的指數退避，重新讀取持久連線與游標再啟動；已寫入但未 callback 的事件仍由待交接紀錄恢復。容量恢復後會重試原游標，Stop、設定／憑證替換或取消會阻止舊 listener 重啟。錯誤來源、無效事件、憑證失效及其他不屬於可恢復類別的錯誤仍停止並保留失敗提示，不無限重試。這不保證外部服務或第三方 connector 完整可用。

`channel-backpressure-related-v1.log` 的 147 tests／10 suites 及 `channel-backpressure-focused-v4.log` 通過，涵蓋兩平台實際 listener、串流滿載、已寫入但回報錯誤、HTTP 503、10,000 項佇列滿載後釋出、Stop／設定替換及原通道生命週期。`channel-backpressure-repeat-v1.log` 六輪通過。中間 `channel-listener-retry-focused-v2.log` 的舊測試因一般 connector 收到其他連線事件後未再處理下一則而超時；已保留一般 connector 的原過濾行為，將嚴格停止限制於具排序契約的入口，後續相關及完整回歸通過。

完整串行 `channel-backpressure-full-v1.log` exit 0：2,866 tests／299 suites，7 項 live Codex 測試預設略過；日誌含 6 項 Core Data XPC 連線診斷。原生 Debug、全新獨立 Debug／Release 建置及各自驗證皆通過，日誌為 `channel-backpressure-native-v1.log`、`channel-backpressure-package-{debug,release}-v1.log` 及其 `-verify-v1.log`。測試使用隔離資料與假 HTTP，產物為 ad-hoc 簽章，未使用真實平台帳號、未完成 Developer ID 簽署或公證。大量積壓反覆掃描分頁的效能、下游收據長期容量、跨版本混用及 live 平台驗收仍待解決。

## 多頻道游標與分頁順序（2026-11-06）

`channel-multicursor-red-v1.log` 重現兩種漏收風險：一個連線的多個頻道原先共用單一游標，先接受較新頻道後重啟可能跳過較舊頻道；Slack 第一頁的新訊息先於後續頁的舊訊息入場，中斷後游標可能越過舊訊息。[Slack 文件](https://docs.slack.dev/reference/methods/conversations.history/)說明歷史訊息由新到舊及分頁方式；[Discord 文件](https://docs.discord.com/developers/resources/message#get-channel-messages)同樣說明訊息順序及 `before`／`after` 互斥。

Slack／Discord 現按遠端頻道保存獨立游標，持久入場與對應游標仍在同一次 channel store 寫入。兩種 connector 掃描分頁後每輪選取最舊 100 則合格訊息，按順序交給 listener；再以每頻道的最後入場進度處理下一批。重複／循環分頁與不合法游標會回報失敗，不推進受影響的游標。Slack 的時間分頁 `has_more` 亦有 fallback；每次掃描最多 10,000 頁，超出時失敗而不冒充完成。相同 Slack 時間戳可能屬於不同頻道，新 listener envelope 使用含頻道的識別，原始時間戳仍保留給 Slack reaction API；工作流程／自動化也使用區分頻道的識別。已留存的舊 envelope 以其既有格式讀取，同頻道的舊識別重送仍會去重。

舊版單一游標在第一次使用新格式時作為原本已設定頻道的基準；修改設定增加頻道時，新頻道不繼承舊頻道游標。同一來源的設定編輯會保留目前游標，切換帳號／遠端工作區／憑證參照時重設；不合法或明確 null 的新游標格式拒絕保存或讀取。這些機制不能找回升級前已越過的事件，亦不能讓已被淘汰的舊格式接收紀錄與新格式識別永久去重。Discord 新增且沒有游標的頻道仍從最近一頁開始，不宣稱匯入全部歷史。掃描大積壓時可能重複查詢大量分頁，現有非同步串流也沒有完整的消費者背壓；長期效能、記憶體及現場平台限流仍需驗證。

`channel-multicursor-related-v2.log` 的 152 tests／11 suites 包含兩平台各 205 則跨頁排序、中途重開另一頻道、相同時間戳的兩個真實 App 工作流程入場、舊格式、設定變更及損壞資料；`channel-multicursor-repeat-v1.log` 六輪通過。完整串行 `channel-multicursor-full-v1.log` exit 0：2,860 tests／299 suites，7 項 live Codex 測試預設略過；日誌含 5 項 Core Data XPC 診斷。原生 Debug、全新獨立 Debug／Release 建置及各自驗證通過，日誌為 `channel-multicursor-native-v1.log`、`channel-multicursor-package-{debug,release}-v1.log` 及其 `-verify-v1.log`。此為離線假 HTTP 回應與 ad-hoc 簽章驗證，未使用真實 Slack／Discord 帳號，尚未完成 Developer ID 簽署、公證或 live 驗收。

## 通道事件的持久交接（2026-11-06）

`channel-automation-handoff-red-v1.log` 重現已驗證的通道 listener 先保存接收紀錄、再呼叫 host，但在 host 交接前沒有任何可恢復的工作流程／自動化待送紀錄。現在 listener 接收事件時，會在保存原始 envelope 與游標的同一次寫入中記錄待交接項目及原帳號、連線設定版本與憑證版本；一般匯入／直接 `ingest` 不會憑空取得 listener 認證。啟動後的通道更新及定期 worker 以原帳號重試，只有工作流程和自動化兩個持久入口都接受後才確認並移除待交接項目；重送利用兩個下游既有去重。交接過程切帳號會撤銷原 lease，不會將事件轉給新帳號。

兩個下游的最後入場各自持有通道儲存鎖，重新核對確切 envelope、原帳號、連線啟用狀態、設定及憑證版本，與跨程序設定修改有明確先後。已接受的兩個下游寫入仍不是單一交易；若兩者之間連線遭撤銷，先前已接受的效果不會回滾。每輪最多嘗試 50 項，尚未交接的 envelope 不會因保留上限被淘汰；滿載、過長事件識別、無效時間或超大事件資料會停止 listener 並保留原游標，不繼續處理後續輸入。

`channel-automation-handoff-related-v1.log` 相關 131 tests／8 suites 通過，包含實際 App 交接失敗後重試與跨帳號、重開、回報錯誤但實際已寫入、跨程序設定修改／憑證撤銷、持鎖先後、10,000 項容量與無效輸入；`channel-automation-handoff-repeat-v1.log` 六輪通過。`channel-automation-handoff-focused-v1.log` 曾重現 Swift 排他存取衝突，已將設定版本先取至局部值再修改 state，後續相關及完整回歸通過。完整串行 `channel-automation-handoff-full-v1.log` exit 0：2,852 tests／299 suites，7 項 live Codex 測試預設略過；另有 2 項 Core Data XPC 連線診斷。原生 Debug、全新獨立 Debug／Release 建置及各自驗證皆通過，日誌為 `channel-automation-handoff-native-v1.log`、`channel-automation-handoff-package-{debug,release}-v1.log` 及其 `-verify-v1.log`；仍使用 ad-hoc 簽章，未公證，未使用真實通道帳號。

仍有實際限制：待交接項目的工作流程與自動化目標是在下游成功接收時擷取，並非在通道事件首次落盤時擷取；失敗期間的定義改動可能影響後續目標。連線修改或憑證替換後的舊項目會保留但不能入場，尚缺明確管理介面；達 10,000 項時 listener 停止，沒有自動重新連線。舊版 ChannelService 不認識此新增欄位，混用舊版程序可能覆寫待交接資料，尚不能宣稱跨版本安全升級。原 connector 的多通道共用游標及完整 live 平台驗收、工作流程長期收據容量、外部效果恰好一次及正式簽署／公證亦未完成。

## 工作流程持久檔案讀寫上限一致（2026-11-06）

`workflow-storage-bound-red-v1.log` 以隔離資料重現兩種資料完整性問題：個別工作流程均符合欄位限制，但合併後定義 JSON 可能超過讀取上限而仍被寫入；事件收據也可能讓執行紀錄超出其讀取上限。兩者原本都會先覆寫原檔，然後連重新開啟都失敗。現在定義序列化及執行紀錄儲存皆在原子取代之前檢查實際編碼後 bytes，超限即回報錯誤並保留可讀原檔。工作流程定義測試使用實際上限與大型資料，確認失敗後重開、刪除部分定義及重試；執行紀錄測試以可注入的小上限核對同一生產寫入路徑，確認原有收據完整並於增加測試容量後可重試。

`workflow-storage-bound-related-v1.log` 的 81 項相關測試及 `workflow-storage-bound-focused-v2.log` 通過。完整串行 `workflow-storage-bound-full-v1.log` exit 0，2,843 tests／298 suites、7 項 live Codex 測試預設略過；日誌含 5 項 Core Data XPC 連線診斷，未構成測試失敗，也不視為實際 packaged XPC 驗收。原生 Debug、全新獨立 Debug／Release 建置及各自驗證均通過，日誌名稱為 `workflow-storage-bound-native-v1.log`、`workflow-storage-bound-package-{debug,release}-v1.log` 及其 `-verify-v1.log`；簽章仍為 ad-hoc，未進行公證。

此修正不會清除已接受的事件收據，也不解除 100,000 筆收據或檔案大小上限。收據沒有共同的最晚重送期限，單純按時間刪除可能使舊事件再執行，須先設計兩個接收端一致的長期儲存與保留契約；當記錄達容量上限，新的持久寫入仍會拒絕，已開始的工作之終態保存亦可能失敗並保留待重試。這批修正避免覆蓋可讀資料，並未解決容量規劃、無界重送、正式簽署／公證或其餘未完成驗收。

## 已驗證事件的工作流程入場（2026-11-06）

`workflow-event-duplicate-red-v1.log` 重現同一通道事件重送會再次執行工作流程。另核對實際接線發現簽章驗證後的 webhook 原先只進入自動化服務，不會觸發工作流程。現在兩條入口保留事件識別，先將已驗證事件的工作流程目標持久入場，再交給自動化服務；兩者分別持久去重，若第二次交接失敗，webhook 回報失敗並可用相同識別重送。兩份儲存並非單一交易，不宣稱外部效果恰好一次；通道呼叫端原有的交接失敗處理仍有待補強。

事件 receipt 僅保存識別及內容的摘要、原帳號、觸發條件與目標，不保存原始本文；相同識別但不同內容或帳號會拒絕。同一工作流程的事件按入場順序等候，不打斷執行中的工作；不同工作流程可獨立入場。跨程序使用同一鎖及執行歷史，待執行目標與 running 紀錄原子交接；原程序中斷後未開始的工作會留下失敗紀錄，不會自動重播。執行期間沿用入場時的帳號、代理人身分與對話授權；晚加的對話授權不會被先前入場的事件取得。兩個接收端使用同一原始帳號生命週期 fence，切帳號時舊事件不能改由新帳號接受。

執行歷史升為 schema 3，可讀舊版 v1／v2；舊版程式不能讀取升級後檔案。receipt 目前上限為 100,000 筆，沒有清除策略，達上限後會拒絕新事件；資料量增加也會增加讀寫成本，正式長期運行前須處理保留政策與效能。程式執行期間仍需合作式取消，不能回滾已發生的外部效果。

`workflow-event-unavailable-red-v2.log` 重現其中一個已啟用工作流程的代理人不存在時，整個事件交接被拒絕，其他工作流程無法執行。現在在原始目標快照標記不可用代理人，為其留下失敗紀錄，不執行該目標；其他工作流程及自動化入口仍可接收同一事件。`workflow-event-unavailable-related-v1.log` 相關回歸與 `workflow-event-unavailable-ingress-v1.log` 實際入口重送測試通過。代理人身分在擷取期間改變、儲存無法讀取或帳號切換等其他暫時性錯誤仍會安全地拒絕交接，不當成已成功。

隔離的實際 webhook 測試使用臨時 Keychain、假密鑰及簽章，核對無效簽章、有效事件與重送；另測事件排序、忙碌排隊、程序中斷、已寫入但回報錯誤、重複識別衝突、帳號切換及晚加對話授權。`workflow-event-related-v6.log` exit 0（115 tests／10 suites）；`workflow-event-fence-v1.log` 通過額外帳號 fence 測試；`workflow-event-repeat-v1.log` 六輪通過。未使用真實外部帳號或 webhook。

不可用目標修正之前，完整串行 `workflow-event-full-v1.log` exit 0：2,840 tests／298 suites，7 項 live Codex 測試預設略過；原生 Debug 與獨立 Debug／Release 的建置及驗證亦通過。由於此後有 source 變更，不以該輪作為最終 gate。產物使用 ad-hoc 簽章，尚非 Developer ID 簽署／公證的正式發行品；也未啟動使用者 App 或操作真實帳號。

最後 source 的 `workflow-event-unavailable-focused-v2.log` 與 `workflow-event-unavailable-repeat-v2.log` 六輪通過；完整串行 `workflow-event-unavailable-full-v1.log` exit 0，2,841 tests／298 suites、7 項 live Codex 測試預設略過。日誌含 Core Data 無法建立 XPC 連線的診斷，測試未失敗，不將診斷當成 packaged XPC live 驗收。原生 Debug 建置與獨立驗證（`workflow-event-unavailable-native-v1.log`、`workflow-event-unavailable-native-verify-v1.log`）以及全新獨立 Debug／Release 建置與各自驗證（`workflow-event-unavailable-package-{debug,release}-v1.log` 及對應 `-verify-v1.log`）皆 exit 0。最後唯讀查詢本機 code signing identity 為 0，尚無正式 Developer ID 發行簽章；未公證、未啟動使用者 App 或存取真實帳號。

## 等待中的工作流程不阻塞其他排程（2026-11-06）

`workflow-schedule-fairness-red-v1.log` 重現一個已到期工作流程等待時，同批另一個已到期工作流程無法開始。排程服務現在獨立處理同批到期工作，仍由原持久游標和入場交易阻止跨實例重複；同一代理人的模型推論仍由既有代理 lane 協調。排程時鐘不等待前一批全部完成，稍後到期的工作可以入場。停止排程會取消其結構化子工作，較晚結束的舊批次不會把畫面上的下次時間倒退。

為支援最多 100 個工作流程各有一項動作等待核准，工作流程動作審核及已核准佇列上限由 32 調整至工作流程數量上限；每項仍需獨立核准，超出上限仍拒絕，原有逾時及帳號／工作生命週期保護不變。排程時鐘同時最多保留 101 個尚未結束的批次，防止未合作工作無限累積；若達上限，時鐘會等待已有批次結束。`workflow-schedule-fairness-related-v5.log` 的 85 個 Swift Testing 方法涵蓋同批與稍後到期工作、取消、過期畫面結果、最多 100 個審核、跨實例去重及原 App 整合；`workflow-schedule-fairness-repeat-v2.log` 的相關案例連續六輪通過。

最後完整串行回歸 `workflow-schedule-fairness-full-v1.log` exit 0：2,829 個 Swift Testing 方法／296 suites，七項真實 Codex 測試預設略過，先前已另行通過。原生 Debug 建置與驗證（`workflow-schedule-fairness-native-v1.log`、`workflow-schedule-fairness-native-verify-v1.log`），以及獨立 Debug 與 Release 封裝和驗證（`workflow-schedule-fairness-package-debug-v1.log`、`workflow-schedule-fairness-package-debug-verify-v1.log`、`workflow-schedule-fairness-package-release-v1.log`、`workflow-schedule-fairness-package-release-verify-v1.log`）均通過。產物為臨時簽章，尚未正式簽署或公證。

## 工作流程排程的持久入場（2026-11-06）

`workflow-schedule-coordination-red-v1.log` 以兩個隔離 AppModel 重現：各自從不同時刻開始計算 `@every`，同一週期會執行兩次。排程游標現在按工作流程保存在執行紀錄，首次計算後由各實例共用；到期時游標推進與 running 紀錄在同一跨程序鎖及同一次原子寫入中完成。只有取得入場紀錄的執行器開始工作；寫入已完成但回報失敗時重新核對該筆入場。程序不在時錯過的週期於下次啟動後合併為一次，進行中的工作會等待，而不將同一到期工作入場兩次。

工作流程定義新增各排程版本，停用／重新啟用、修改觸發條件、代理人或重建流程會更新版本；單純編輯文字不重設原排程。入場與清除舊游標時持有已驗證定義版本，過期實例不能覆蓋新定義。時區變更會重新計算下次時間。原執行紀錄 v1 與工作流程定義 v1／v2 可讀並於後續保存升級至 v2／v3；舊版程式不能開啟新版本的檔案。舊版沒有持久排程時間，升級後第一次讀取才建立新的時間基準。

`workflow-schedule-coordination-related-v5.log` 的 97 個 Swift Testing 方法涵蓋同時及先後開啟的實例、同一排程的多個工作流程、重開、錯過週期、停用重啟、定義過期、舊格式與損壞資料、已提交但回報錯誤、原 App 取消及對話流程；`workflow-schedule-coordination-repeat-v1.log` 另連續六輪通過競爭與持久排程案例。owner 已退出的排程入場以核心鎖釋放模擬，復原後標記失敗而不自動重複，不能保證外部效果恰好一次；使用者可依執行紀錄判斷是否重播。App 必須執行中才會派送；非本排程協定的舊版程式或直接呼叫手動派送入口不受此去重保護。相關回歸 v1 的舊測試直接修改畫面快取而未修改持久游標、v3 的未來 schema 常數隨升版成為現行版本，均失敗並已依新契約修正，不列為通過。

當時完整串行回歸 `workflow-schedule-coordination-full-v1.log` exit 0：2,823 個 Swift Testing 方法／296 suites，七項真實 Codex 測試預設略過，先前已另行通過。原生 Debug 建置與驗證（`workflow-schedule-coordination-native-v1.log`、`workflow-schedule-coordination-native-verify-v1.log`），以及獨立 Debug 與 Release 封裝和驗證（`workflow-schedule-coordination-package-debug-v1.log`、`workflow-schedule-coordination-package-debug-verify-v1.log`、`workflow-schedule-coordination-package-release-v1.log`、`workflow-schedule-coordination-package-release-verify-v1.log`）均通過。最新結果見上節。

## 工作流程動作表單（2026-11-06）

編輯器現可直接選擇建立草稿、加入對話註記或傳送本機通知，並填寫對話、文字、標題及內容；新增空白動作時不必先編輯 JSON。對話選單只列目前帳號及所選代理人的可見對話，原有目標若不在選單中會保留識別並提示不可用。表單依執行時相同的嚴格解析與長度規則驗證，內容無效不能儲存；每次實際執行仍須個別核准。

開啟可辨識且有效的既有動作時，未修改前保留原始 payload；不支援或不合法的既有資料保留在進階編輯器，不會自動改寫。進階內容只有完整通過嚴格解析才能切回表單，重複 JSON 欄位不會被靜默丟棄；明確選擇另一種動作會取代該步驟內容並於畫面提示。`workflow-action-form-related-v2.log` 涵蓋精確欄位與跳脫、長度、舊資料、進階切換、三類動作的 App 審核，以及七語明暗表單渲染；本地化七語各 1,896 keys、零缺漏。首輪完整回歸在修正空白動作預設畫面前由本次測試程序主動中止（`workflow-action-form-full-v1.log` exit 130），不列為通過。

當時完整串行回歸 `workflow-action-form-full-v2.log` exit 0：2,815 個 Swift Testing 方法／294 suites，七項真實 Codex 測試預設略過，先前已另行通過。原生 Debug 建置與驗證（`workflow-action-form-native-v1.log`、`workflow-action-form-native-verify-v1.log`），以及獨立 Debug 與 Release 封裝和驗證（`workflow-action-form-package-debug-v1.log`、`workflow-action-form-package-debug-verify-v1.log`、`workflow-action-form-package-release-v1.log`、`workflow-action-form-package-release-verify-v1.log`）均通過。最新結果見上節。

## 已移除保留草稿的重試（2026-11-06）

`workflow-draft-dismissal-red-v1.log` 重現使用者移除工作流程保留草稿後，同一動作重試會重新建立草稿。現在移除保留草稿時，在同一把跨程序鎖及同一次持久寫入中保存已消耗識別；相同帳號和對話的後續重試不再建立草稿，其他目標不能借用同一識別。為相容修正前已建立的草稿，所有保留草稿的明確移除都會記錄識別；紀錄不保存被移除的文字，且一般草稿保存與清空仍會保留識別。識別已移除後不比較原文字，同一目標重用該識別一律視為已消耗。

`workflow-draft-dismissal-related-v2.log` 的 43 個 Swift Testing 方法通過，包含重開、同時移除及重試、帳號和目標隔離、一般儲存與清空、已刪文字不留在檔案、損壞與重複識別拒絕，以及實際 App 工作流程草稿核准案例。已消耗識別會持續累積；舊版程式不遵守此紀錄時無法提供相同保護。

當時完整串行回歸 `workflow-draft-dismissal-full-v1.log` exit 0：2,812 個 Swift Testing 方法／294 suites，七項真實 Codex 測試預設略過，先前已另行通過。原生 Debug 建置與驗證（`workflow-draft-dismissal-native-v1.log`、`workflow-draft-dismissal-native-verify-v1.log`），以及獨立 Debug 和 Release 封裝與驗證（`workflow-draft-dismissal-package-debug-v1.log`、`workflow-draft-dismissal-package-debug-verify-v1.log`、`workflow-draft-dismissal-package-release-v1.log`、`workflow-draft-dismissal-package-release-verify-v1.log`）均通過；產物使用臨時簽章。最新結果見上節。

## 首次併發開啟的儲存協調（2026-11-06）

兩個實例首次同時建立鎖檔時，macOS 的 `openat` 可能暫時回報 `ENOENT`。草稿、工作流程、通道、排程、入口 nonce、配額及附件協調鎖現在只對該暫時錯誤及中斷做有期限的重試，保留 `O_NOFOLLOW`、檔案型別、連結數及原有鎖定檢查；持續錯誤仍會回報失敗。`workflow-first-lock-red-v2.log`、`channel-automation-first-lock-red-v1.log`、`all-first-lock-related-v1.log` 與 v2 分別重現工作流程、通道、排程、配額及附件的首次開啟失敗。

`conversation-first-open-v1.log` 另重現兩個實例首次開啟對話資料庫時的 WAL 競爭。復原檢查、SQLite 建立、升級與完整性檢查現在維持在同一把跨程序復原鎖內；SQLite busy timeout 也在啟用 WAL 前設定，避免另一個實例把尚在建立或升級的資料庫當成損壞資料。`conversation-hardlink-red.log` 另重現復原鎖若是硬連結，會錯誤修改其目標的權限；現在先以檔案描述符檢查一般檔案及連結數，並拒絕符號連結及 FIFO。`conversation-first-open-related-v3.log` 的 146 項測試方法涵蓋上述路徑、已有聊天紀錄的並行重開、復原、對話交易、附件、配額、排程及工作流程動作。`all-first-open-repeat-v2.log` 的競爭與不安全鎖檔案例連續六輪通過。

當時完整串行回歸 `first-open-full-v2.log` exit 0：2,809 個 Swift Testing 方法／294 suites，七項真實 Codex 測試預設略過，已於先前另行通過，見下方紀錄。測試前直接驗證受保護暫存檔可讀取；雖然系統仍顯示鎖屏，這次完整回歸沒有發生先前的檔案權限失敗。最新結果見上節。

當時原生 Debug 建置及驗證（`first-open-native-v2.log`、`first-open-native-verify-v2.log`）、獨立 Debug（`first-open-package-debug-v2.log`、`first-open-package-debug-verify-v2.log`）與 Release（`first-open-package-release-v1.log`、`first-open-package-release-verify-v1.log`）均通過，使用臨時簽章。較早 `workflow-actions-package-release-v1.log` 在編譯期間來源被更新，因模組不一致而失敗，不列為通過。最新結果見上節。

## 工作流程動作核准的進行中基礎（2026-11-06）

動作請求現在保留執行時的原始工作流程、步驟、世代與生命週期，並以嚴格、無重複鍵的 JSON 解析三種允許的動作內容。新增的一次性核准協調器綁定完整請求，拒絕、逾時、取消、帳號切換及過期核准均不能產生可重用的執行權限。

手動、事件、排程及重播派送時會攜帶持久工作流程版本；最終同步寫入可同時持有生命週期與資料版本鎖。工作流程由合作的程式修改後即使恢復原內容，舊版本仍會失效。目前使用整份工作流程資料的版本，因此其他工作流程的修改也會使舊版本失效。

`workflow-action-definition-v2.log` 的 23 項測試方法及 `workflow-action-definition-dispatch-v1.log` 的派送案例通過，涵蓋四種派送、版本修改及恢復、拒絕、取消、逾時、帳號切換和重複使用。`workflow-action-plan-v3.log` 的持久紀錄測試因系統再次鎖屏而無法讀取受保護的暫存檔，未通過；後續完整回歸及封裝結果見上節。

共用核准元件另修正取消先於登記時的競爭；同 ID 的另一請求被取消時，不會取消或污染已登記的原請求。每個工作流程動作使用獨立的暫時核准管理器，避免每次執行都在長期存活的管理器中累積狀態。`workflow-approval-cancellation-v2.log` 的 21 項 XCTest 與 24 項 Swift Testing 方法通過；v1 編譯器無法推斷 continuation 型別而失敗，已明確標註型別並重跑。

對話動作可在審核前綁定指定帳號與代理人的持久聊天身分，核准及同步寫入時再次核對；跨實例隱藏、改綁、重建或出現重複擁有者後，原核准會失效。草稿基礎寫入會另存到既有的保留草稿，不覆蓋編輯中的內容、待傳送資料或舊草稿；相同動作識別與內容可安全重試。

`workflow-action-destination-v1.log` 和 v3 在兩個實例首次開啟草稿鎖檔時重現 `ENOENT`，未通過。macOS 的安全開檔在此情況加入有限重試，保持拒絕符號連結；`workflow-action-destination-v4.log` 的 21 項 XCTest 與 42 項 Swift Testing 方法通過，包含各八輪已存在及首次建立目錄的併發寫入。`workflow-draft-lock-repeat.log` 又連續通過六輪相同的競爭測試。

草稿動作現已接入 App 的人工審核、精確核准、目標聊天保護及保留草稿寫入；未核准、內容變更、帳號失效、目標變更或工作流程版本變更都不能寫入。單次工作流程現在另有獨立生命週期，取消該工作流程、取消執行或呼叫端取消均會撤銷已交出的步驟租約；執行結束後租約也會失效。`workflow-draft-run-scope-v1.log` 的 21 項 XCTest 與 64 項 Swift Testing 方法通過，包含上述個別取消路徑。`workflow-draft-app-integration-v3.log` 在隔離 App 模型以記憶體執行紀錄測試核准、拒絕、取消、改綁、帳號切換及工作流程修改，並呈現七種語言的亮色與深色審核卡片。v2 的卡片影像測試因透明背景使辨識不到文字而失敗；設定測試背景後 v3 通過。該輪不涵蓋鎖屏時無法讀取的持久執行紀錄。

本機通知已接入獨立審核，顯示完整標題及內容，送交 macOS 前後核對帳號與工作流程；未授權、系統失敗、取消或已失效的帳號與版本不會回報成功。送交後的顯示仍由 macOS 設定控制，已開始顯示的通知不能撤回。`workflow-notification-integration-v1.log` 在隔離 App 模型及替身系統通知中心測試核准、拒絕、取消、帳號切換、配方修改、無權限與系統錯誤，並呈現七種語言的亮色與深色審核卡片；沒有傳送真實系統通知。v1 建置曾遇到通知中心非 Sendable 的編譯錯誤，改為主執行緒隔離的介面後重測通過。

通知權限查詢的等待也可取消；`workflow-notification-cancellation-v1.log` 驗證取消後才收到權限回覆，以及等待期間切換帳號時都不會送出通知。

對話註記已接入獨立審核及持久對話交易。註記以本機卡片保存，不會作為訊息傳送或加入模型指令；同一動作重試不會重複新增，使用者刪除後也不會被重試復原。提交時核對帳號、代理人、對話擁有者世代、重建身分及工作流程版本，並透過既有配額機制保存。`workflow-note-core-v1.log` 涵蓋跨實例改綁、隱藏、重建、競爭、重試與刪除，`workflow-note-app-v1.log` 在隔離 App 模型測試核准、拒絕、取消、帳號切換及過期目標，並呈現七種語言的亮色與深色審核卡片。

`workflow-all-actions-related-v1.log` 以帶小數秒的真實時間戳測試時，重現 SQLite 轉換造成微小精度差而拒絕相同註記重試；首次寫入不會重複。相等比較已保留完整身分及內容核對，並容許小於一毫秒的時間戳往返誤差；`workflow-all-actions-related-v2.log` 的 21 項 XCTest 與 39 項 Swift Testing 方法通過，也驗證不同文字或時間不能冒用同一註記 ID。

三種工作流程動作已接入，最新完整回歸與臨時簽章封裝結果見上節；正式簽章與公證仍未完成。

## 通道建立的中斷復原與帳號範圍（2026-11-06）

手動 Token 與 OAuth 建立連線時，先在通道資料中保存建立意圖並取得核心程序鎖，再寫入 Keychain；發布連線與移除建立意圖在同一次持久交易中完成。其他實例不會回收仍存活的建立作業或借用其連線 ID／憑證參照；擁有者退出後，後續重載會退役並清理未發布的憑證。OAuth 的主要與更新權杖分別清理，取消或保存結果不確定時依持久資料保守處理。

建立作業捕捉開始時的帳號生命週期，寫入憑證前後及最終發布時重新檢查；最終保存期間持有帳號保護。帳號切換或取消使未發布作業失效，已提交的連線不會因後續清理而丟失憑證。建立紀錄只含連線設定及憑證參照，不含 Token。

`channel-create-crash-red.log` 重現程序中斷留下憑證，`channel-create-account-red.log` 重現帳號切換後仍發布；`channel-create-crash-related-v4.log` 的 218 個測試方法涵蓋存活及獨立程序退出、OAuth 兩項憑證、取消、損壞紀錄、帳號切換、最終保存鎖與既有通道 App 流程。較早 `channel-create-crash-related-v2.log` 有一個畫面文字辨識斷言失敗；`channel-create-crash-ocr-retry.log` 的單獨重跑及後續 v4 通過，該輪不計為通過。

完整串行回歸 `channel-create-crash-full-v1.log` exit 0：2,772 個 Swift Testing 方法／276 suites，七項真實 Codex 測試預設略過。`channel-create-crash-native.log`、`channel-create-crash-native-verify.log` 的原生 Debug 建置及驗證通過，使用臨時簽章。

完整回歸開始後新增的兩項競爭案例另由 `channel-create-crash-concurrency.log` 通過：同一憑證的同步建立只能有一個成功，且等待資料鎖時取消不會發布連線。

最新獨立 Debug 與 Release 封裝及驗證（`channel-create-crash-package.log`、`channel-create-crash-package-verify.log`、`channel-create-crash-release.log`、`channel-create-crash-release-verify.log`）均通過，使用臨時簽章。`channel-create-crash-repeat.log` 在 Release 編譯期間的最後一輪有四個獨立程序五秒內未回應，該輪未通過；封裝完成後 `channel-create-crash-repeat-v2.log` 六輪均通過。

協調僅涵蓋遵守相同鎖及建立紀錄的程序。儲存或 Keychain 持續故障時，清理會保留於待辦並在後續重新載入時重試；無法持久化紀錄時會保守保留憑證。OAuth 認證網頁可能已在切換帳號前開啟，已發生的外部互動無法撤回。

## 已安裝 Codex 的實際整合重測（2026-11-06）

完整回歸預設略過的七項真實 Codex 測試均已另行通過：`codex-catalog-live-20261106.log` 的模型目錄、`codex-core-live-20261106.log` 的動態工具、原生工具隔離、純文字隔離及純文字回覆、`codex-resume-live-20261106.log` 的隔離檔案恢復與雙重核准，以及 `codex-max-live-20261106.log` 對 CLI 目錄中 `gpt-6.1-sol` 最大推理強度的測試。測試使用合成提示及暫存檔，會消耗實際模型用量；結果不代表其他模型或所有原生工具均已驗證。

[OpenAI 官方文件](https://learn.chatgpt.com/docs/mcp-server) 仍將本專案依賴的 `codex app-server` 列為實驗性，且明確表示不支援正式工作負載；這項上游限制不能由個別整合測試消除。

## 工作流程執行紀錄的跨程序協調（2026-11-05 至 2026-11-06）

多個執行器在同一把跨程序鎖下登記執行、分配持久世代及合併結果；不同工作流程不會再互相覆蓋。同一工作流程若已由另一個存活實例執行，新執行會失敗並要求稍後重試。同一來源的重播在鎖內核對及登記，兩個實例不能同時重播；同一實例的既有取消與世代規則維持不變。

每個執行器以核心鎖持有擁有權，其他實例只復原真正已退出程序的執行；舊格式沒有擁有權的執行仍依原規則標記中斷。已知完成結果暫時無法保存時先保留於記憶體，之後重新讀取或開始工作前重試。寫入回報錯誤但實際已提交時，先以執行 ID 重新核對；若暫時無法確認，恢復後會把未執行的登記標記失敗，而不執行外部動作。

`workflow-run-coordination-red.log` 重現覆蓋、存活工作誤判及重複重播；`workflow-run-coordination-related-v8.log` 的 91 項測試方法及 `workflow-run-coordination-repeat.log` 八輪測試涵蓋跨實例競爭、獨立程序退出與持鎖、損壞或不安全鎖檔、舊格式、故障注入、重播、取消及實際 App 整合。

`workflow-run-coordination-full-v1.log` 在後續取消修正前已完整通過：2,762 個 Swift Testing 方法／276 suites，七項真實 Codex 測試預設略過。`workflow-parent-cancellation-red.log` 另重現呼叫端取消後仍開始下一步；執行器已將取消傳遞給步驟工作，並在持久登記後、開始步驟前再次檢查。

最新完整回歸 `workflow-parent-cancellation-full-v2.log` exit 0：2,764 個 Swift Testing 方法／276 suites，七項真實 Codex 測試預設略過。`workflow-parent-cancellation-related-v2.log` 驗證呼叫端取消、登記期間取消與相關 App 整合；`workflow-parent-cancellation-native.log` 及 `workflow-parent-cancellation-native-verify.log` 的原生 Debug 建置及驗證均通過，使用臨時簽章。

取消競爭案例 `workflow-parent-cancellation-repeat.log` 連續八輪通過。最新獨立 Debug 和 Release 封裝及驗證（`workflow-parent-cancellation-package.log`、`workflow-parent-cancellation-package-verify.log`、`workflow-parent-cancellation-release.log`、`workflow-parent-cancellation-release-verify.log`）均通過，使用臨時簽章。先前 `workflow-run-coordination-release.log` 因優先驗證取消問題而中止，不列為通過。

協調限於遵守此持久協定的程序；跨程序變更在下一次讀取或提交時才會看到。已開始的外部動作不能撤回，程序在外部動作完成但結果尚未保存時退出，仍不能保證遠端恰好執行一次。等待保存的完成結果只在擁有程序存活期間保留於記憶體；持續儲存故障或程序退出後，後續只能保守標記中斷。

## 通道資料與存活工作的跨程序協調（2026-11-05）

通道設定、接收資料、傳送佇列及回條在跨程序鎖內比較持久快照，保存時更新世代；舊實例遇到其他寫入會載入新狀態並回報衝突，避免覆蓋。接收事件的無關競爭可在重新核對原始連線後重試；核准中的通道中斷遇衝突不會執行，App 會重新載入最新畫面。憑證寫入在宿主身分鎖及通道資料鎖內重新核對連線，過期設定不能寫入；通道已保存後若監聽器啟動失敗，保留其憑證並顯示已保存的設定。

正在傳送、接收及處理失敗回條的工作以程序持有的核心鎖標示擁有者。另一實例不會把仍存活工作當作崩潰；程序退出後，新實例或既有實例下次排程掃描可復原未完成工作。傳送完成後若有無關寫入，會在最新狀態中合併已知結果；結果暫時無法保存時保留於記憶體，供下一次掃描重試，而不在同次掃描重新傳送。外部設定變更在接收驗證及相關讀取時重新檢查；被拒絕的設定寫入不會先取消原本仍有效的接收工作。憑證世代獨立於接收來源世代：憑證變更撤銷舊傳送核准及在途接收工作，但已完成的接收來源仍可用於原對話的卡片回覆。

`channel-cas-red-v1.log` 重現資料覆蓋與存活工作誤判；`channel-cas-boundary-red.log`、`channel-cas-invalidation-red.log` 及 `channel-create-recovery-red.log` 分別重現過期接收／憑證寫入、失敗寫入錯誤取消及已保存設定的憑證被移除。`channel-cas-related-v5.log` 因 Swift 同時存取狀態而中止，`channel-cas-related-v6.log` 有三項失敗；首次完整回歸 `channel-cas-full-v1.log` 因憑證變更使已完成的來源卡片失效而中止，均不算通過。`channel-credential-epoch-red.log` 及 `channel-inbound-credential-red.log` 重現來源失效及在途工作錯誤完成；修正後 `channel-cas-related-v14.log` 涵蓋 184 個相關測試方法，包括獨立程序退出、跨程序鎖、同時寫入與傳送、憑證、復原、實際 App 衝突及先前失敗的卡片案例。第二輪完整回歸 `channel-cas-full-v2.log` 因兩組卡片測試仍預期舊的空憑證世代而中止；測試改為獨立讀取已保存的世代後，`channel-cas-related-v15.log` 的 80 個測試方法通過。

`channel-cas-repeat-v2.log` 的跨程序協調測試連續六次通過。原生 Xcode Debug 與獨立 Debug 封裝及驗證通過（`channel-cas-native-v2.log`、`channel-cas-native-verify-v2.log`、`channel-cas-package-v2.log`、`channel-cas-package-verify-v2.log`），均為臨時簽章。

第三輪完整回歸 `channel-cas-full-v3.log` 跑到結束，信箱及排程卡片的四組案例有 34 個斷言仍預期空憑證世代，其餘執行結果見日誌；測試已改為從保存資料核對世代，待重新驗證。`channel-shared-credential-red.log` 另以獨立 Keychain 和跨實例測試重現共用憑證寫入未撤銷其他通道舊授權及刪除共用憑證的問題。

共用憑證更新會在寫入前一併推進所有使用同一 Keychain 項目的通道世代，包括 OAuth 更新權杖與另一通道主要權杖名稱重疊的情形；無關通道不受影響。人工刪除通道時，同一次通道資料交易會為不再被使用的項目保存待清理紀錄與永久退役標記。App 清除 Keychain 後才確認紀錄；若中斷或清理失敗，後續重新載入會重試。已退役的參照不能重新使用，避免另一程序的延遲清理刪到新連線。代理自行中斷通道仍維持既有保留憑證行為。

`channel-shared-credential-red.log` 重現跨實例共用憑證更新及刪除的失敗；`channel-shared-related-v2.log` 的 89 項測試方法與 `channel-shared-focused-v3.log` 驗證共用／無關通道、OAuth 別名、存活接收、過期發布、真實隔離 Keychain、重啟後恢復、過期程序及損壞清理紀錄。

完整串行回歸 `channel-shared-full-v4.log` exit 0：2,745 個 Swift Testing 方法／275 suites，七項真實 Codex 測試預設略過。原生 Debug 建置及驗證（`channel-shared-native.log`、`channel-shared-native-verify.log`）與獨立 Debug 封裝及驗證（`channel-shared-package.log`、`channel-shared-package-verify.log`）均通過，使用臨時簽章。

新增通道時，`channel-create-ambiguous-red.log` 以寫入完成後回報失敗的故障注入，重現已保存連線的憑證被刪及畫面未更新。修正後，失敗路徑重新核對持久資料，只有未被任何連線使用的參照才在跨程序鎖下退役及排程清理；無法確認或持久化清理紀錄時保留憑證。`channel-create-ambiguous-related-v1.log` 的 91 個測試方法驗證了不確定結果、共用及其他既有通道流程。

最終串行回歸 `channel-create-ambiguous-full-v5.log` exit 0：2,748 個 Swift Testing 方法／275 suites，七項真實 Codex 測試預設略過。最新原生 Debug 建置與驗證為 `channel-create-ambiguous-native.log`、`channel-create-ambiguous-native-verify.log`，均使用臨時簽章。

最新獨立 Debug 及 Release 封裝均完成並通過驗證：`channel-create-ambiguous-package.log`、`channel-create-ambiguous-package-verify.log`、`channel-create-ambiguous-release.log`、`channel-create-ambiguous-release-verify.log`。兩者均為臨時簽章的本機產物，尚未正式簽章或公證。

協調限於遵守同一鎖與世代的程序；外部變更在下一次檢查時才會被偵測，已開始的外部動作無法撤回。程序在遠端已接收、但本機尚未保存結果時退出，重試會沿用同一個冪等鍵，不能保證所有遠端服務恰好執行一次。退役參照持續保存在通道資料中；舊版程式或外部工具若不遵守此協定，不能得到相同保護。無法確認或保存清理紀錄時，可能保留未使用的憑證供後續人工處理。工作流程執行紀錄的後續協調見上節；正式簽章及公證仍待處理。

## 工作流程資料檔的跨程序寫入（2026-11-05）

工作流程資料檔讀寫使用獨立的跨程序鎖；保存時在同一把鎖內比對讀取快照及持久世代，再原子寫入新的世代。其他實例已提交時，舊寫入失敗並載入目前資料，不覆蓋其他工作流程；即使內容被修改後還原，新的持久世代仍使舊快照失效。舊格式在下一次保存時加入世代。代理的工作流程核准在衝突後失效，手動編輯器及畫面上的啟用、刪除操作也使用看到資料時的版本，衝突時更新畫面並要求重新檢視。

執行、排程觸發、重播、教學工作流程及直接對話授權使用可失敗的最新資料讀取；若檔案或世代損壞，不執行快取中的舊內容。畫面重新載入遇到錯誤會顯示錯誤並停用需要版本的編輯操作。

`workflow-cas-red-v1.log` 重現舊實例覆蓋、內容還原後的過期提交、同時寫入及跨程序鎖缺失。`workflow-cas-related-v2.log` 因電腦鎖定導致受保護檔案無法讀取而失敗，不列為通過；解鎖後 `workflow-cas-related-v6.log` 驗證跨程序鎖、衝突重試、世代、舊格式、損壞及不安全鎖檔、代理核准、手動過期編輯／啟用／刪除與執行拒絕；`workflow-cas-learning-red.log` 另重現教學工作流程使用損壞資料時的舊快取，修正後包含在相關測試。`workflow-cas-repeat-v1.log` 的跨程序協調測試連續六次通過。完整串行回歸 `workflow-cas-full-v1.log` exit 0：2,714 Swift Testing methods／274 suites，七項真實 Codex 測試預設 skipped。原生 Xcode Debug 與獨立 Debug 封裝及驗證通過（`workflow-cas-native-v2.log`、`workflow-cas-native-verify-v2.log`、`workflow-cas-package-v2.log`、`workflow-cas-package-verify-v2.log`），均為臨時簽章。

協調限於遵守同一鎖及世代協定的程序；舊版程式或直接還原原始檔案的外部工具不受約束。跨程序更新不會主動推送至另一實例，既有已開始執行的工作仍保留其快照；執行紀錄與通道資料檔的跨程序協調仍需另行處理。正式簽章及公證亦待可用憑證與設定。

## 工作流程、排程與通道變更的原回合身分（2026-11-05）

代理新增或刪除工作流程、修改排程，以及中斷自己的通道時，沿用原回合身分票據；核准前後檢查，並在各自資料檔的同步保存期間持有票據。其他程序修改回合相關代理的身分再還原，舊核准不能提交；無關代理變更仍可完成。排程與通道模組透過共用同步票據介面接收宿主保護，不相容的票據組合拒絕執行。

通道刪除的持久保存完成並釋放票據後，才撤銷其接收工作；否則通道接收回合中斷自己時會嘗試在持鎖期間撤銷同一回合，造成死鎖。`channel-persona-deadlock-red.log` 重現該鎖定順序，後續測試驗證同一接收範圍可正確撤銷且已有成功回條。

`management-commit-persona-red-v2.log` 重現工作流程新增與刪除、排程暫停及通道中斷在身分失效後仍提交。`management-commit-persona-related-v2.log` 的相關測試涵蓋核准期間與提交前變更、無關變更、嵌套票據、接收回合撤銷，以及直接對話、群組和信箱實際核准。完整串行回歸 `management-commit-persona-full-v1.log` exit 0：2,702 Swift Testing methods／273 suites，七項真實 Codex 測試預設 skipped。原生 Xcode Debug 與獨立 Debug 封裝及驗證通過（`management-commit-persona-native.log`、`management-commit-persona-native-verify.log`、`management-commit-persona-package.log`、`management-commit-persona-package-verify.log`），均為臨時簽章。

此保護只處理遵守票據協定的回合身分；工作流程和通道資料檔的跨程序寫入協調仍須另行處理。已開始的外部動作無法撤回，正式簽章及公證亦待可用的發行憑證與設定。

## 代理頭像、設定及專案的原回合身分（2026-11-05）

代理更新自己的頭像、通知設定及專案成員資格時，繼承原回合身分票據，在核准前後檢查，並在代理資料最終保存時持有票據和資料檔鎖。圖片頭像在開始讀取來源前檢查票據，安裝核准的圖片 bytes 則移入同一個已驗證身分及資料檔版本的保存範圍；側欄設定同時維持原本的對話綁定檢查。其他程序修改身分再還原，即使本程序重新載入最新資料，也不能將過期變更保存；無關代理變更仍可完成。

`agent-state-persona-red-v1.log` 重現頭像、通知設定及專案操作的過期保存，`agent-image-persona-red-v1.log` 重現過期回合讀取並安裝圖片。`agent-state-persona-related-v1.log` 和 `agent-state-persona-focused-v2.log` 涵蓋這些情境、圖片儲存、無關變更及側欄雙重綁定；`agent-state-persona-app-v1.log` 涵蓋直接對話、群組及信箱的實際核准路徑。原生 Xcode Debug 建置與獨立 Debug 封裝及驗證通過（`agent-state-persona-native.log`、`agent-state-persona-native-verify.log`、`agent-state-persona-package.log`、`agent-state-persona-package-verify.log`），均為臨時簽章。

完整回歸 `agent-state-persona-full-v1.log` 因跨程序測試等待已退出的子程序而中止，未列為通過；`agent-state-persona-hang-sample.txt` 記錄等待位置。相關測試改用有期限的程序訊號，子代理復原另確認程序實際退出；`agent-lock-process-focused-v2.log` 與 `agent-lock-process-repeat-v1.log` 驗證三項測試及八次連續重跑。重新執行的完整回歸 `agent-state-persona-full-v2.log` exit 0：2,698 Swift Testing methods／272 suites，七項真實 Codex 測試預設 skipped。

票據失效不能撤回已開始的來源讀取；若圖片安裝後資料檔寫入失敗，仍可能留下無主的圖片 blob。此保護不涵蓋尚未接入票據的其他代理管理操作；正式簽章及公證仍待可用的發行憑證與設定。

## 代理公開資料變更的原回合身分（2026-11-05）

建立代理、修改其他代理公開資料及修改自己的公開資料，沿用原本執行回合的身分票據。核准前後檢查票據，最終保存時同時持有票據與代理資料檔鎖；其他程序修改身分再還原，即使本程序重新載入最新快照，也不能讓舊核准寫入。公開名稱或簡介更新不撤銷已開始的回合，無關代理變更亦可正常完成。

`profile-persona-red-v2.log` 重現三種操作在核准期間或核准後、最終提交前發生跨實例身分修改再還原時，過期變更仍被保存。`profile-persona-related-v1.log` 涵蓋 72 個相關測試方法，`profile-persona-app-live-v1.log` 另驗證直接對話、群組與信箱核准流程及無關變更。完整串行回歸 `profile-persona-full-v1.log` exit 0：2,694 Swift Testing methods／271 suites，七項真實 Codex 測試預設 skipped。原生 Xcode Debug 建置和獨立 Debug 封裝及驗證通過（`profile-persona-native.log`、`profile-persona-native-verify.log`、`profile-persona-package.log`、`profile-persona-package-verify.log`），均為臨時簽章。

真實 Codex 測試中，`codex-live-20261105-v1.log` 的模型目錄、受控工具呼叫、一般回覆及兩項禁止原生工具存取隔離檔案的測試通過；群組測試因模型使用絕對路徑遭隔離測試拒絕而失敗。明確要求工具使用相對路徑後，`profile-persona-app-live-v1.log` 的真實群組恢復及兩道核准測試通過。`codex-live-max-20261105-v1.log` 使用目錄中支援最高推理強度的 `gpt-6.1-sol` 通過。這些結果只涵蓋所測模型、提示與環境，並不保證其他模型輸出穩定。

此保護僅適用上述資料變更；其他代理管理工具仍須個別驗證。此電腦目前沒有可用的正式簽章身分，因此尚未產生已簽章、公證的正式發行版本。

## 群組與信箱圖片草稿（2026-11-05）

群組及代理信箱介面選取圖片時，只把驗證過的原始 bytes 保存於有總容量上限的程序記憶體；預覽及放大使用相同快照，移除或替換草稿釋放該選取，不觸碰可能已被其他草稿或歷史訊息共用的持久 blob。送出時核對帳號、身分及精確選取內容，完成群組模型相容性檢查後才預留整批配額並安裝 bytes。進行中的送出會固定持有草稿，畫面退場或移除不會讓工作遺失來源；帳號切換撤銷草稿。離開的 composer 不再持有草稿時，記憶體副本也會釋放。

信箱在圖片安裝前捕捉原始傳送者及接收者身分，入列時沿用原始票據；群組圖片則捕捉原始完整名單，包括封存或缺席的成員，在訊息落盤時持有票據，並在每次把圖片送進模型前重驗。身分在這些等待期間變更再還原，不會將舊選取交給新的執行身分；無關代理變更仍可正常完成。

`agent-image-drafts-persona-red.log` 重現信箱圖片安裝期間及群組模型預檢期間身分變更再還原後仍送出的問題；`agent-image-drafts-persona-focused-v3.log` 驗證傳送者、接收者、封存成員恢復、公開資料及無關變更，並驗證群組訊息的最終保存與模型入場。`agent-image-drafts-related-v4.log` 的 263 項測試與 `agent-image-drafts-focused-v3.log` 另涵蓋草稿移除、共用內容、送出後重開、配額錯誤重試、擁有者釋放和無效草稿識別。`agent-image-drafts-related-v5.log` 在 336 項相關案例通過後，因既有跨程序測試等待已退出的子程序而中止；該案例及相關鎖測試在 `agent-image-drafts-process-retry.log` 單獨重跑通過。

`agent-image-drafts-full-v1.log` 與 `agent-image-drafts-full-v2.log` 因工作期間新增草稿容量與身分競爭修正而主動中止，不算通過。最終完整回歸 `agent-image-drafts-full-v3.log` exit 0：2,692 Swift Testing methods／270 suites，七項真實 Codex 測試預設 skipped。原生 Xcode Debug 與獨立 Debug 封裝及驗證通過（`agent-image-drafts-native-v3.log`、`agent-image-drafts-native-verify-v3.log`、`agent-image-drafts-package-v3.log`、`agent-image-drafts-package-verify-v3.log`），均為臨時簽章。

既有 `agent-message-images` 歷史圖片不因移除草稿而刪除。送出安裝已開始後若發生儲存或訊息提交失敗，仍可能留下已計費的孤立 blob；早期版本留下的孤立內容也不自動清理。群組及信箱草稿原本即不保證重啟後恢復，這項改動不新增重啟持久化。

## 群組與代理信箱圖片批次匯入（2026-11-05）

使用者多選圖片時，先擷取並驗證整批不可變資料、依內容去重並檢查總大小，再為所有不同圖片預留配額；任一檔案無效、遺失、是符號連結或整批配額不足時，不安裝前面已驗證的圖片。相同內容保留第一個選取的檔名並只預留一次配額。重疊批次依固定順序取得本程序內寫入鎖，配額帳本處理跨程序競爭；預留釋放若暫時失敗會重試。

`agent-image-preflight-red.log` 重現後續檔案無效時前一張圖片仍被保存並計入配額；`agent-image-batch-red.log` 重現配額不足時的部分匯入。`agent-image-batch-related-v2.log` 的 214 項測試及 `agent-image-batch-focused-v2.log` 涵蓋批次格式與總額、配額失敗、重複內容、重疊批次、釋放重試及部分儲存故障的保守記帳。完整回歸 `agent-image-batch-full-v1.log` exit 0：2,677 Swift Testing methods／270 suites，七項真實 Codex 測試預設 skipped。原生 Xcode Debug 及獨立 Debug 封裝與驗證通過（`agent-image-batch-native.log`、`agent-image-batch-native-verify.log`、`agent-image-batch-package.log`、`agent-image-batch-package-verify.log`），均為臨時簽章。

儲存開始後若發生取消、磁碟或配額提交故障，已安裝的部分內容仍可能留存；配額會保守記帳並可由後續掃描重新核對。新選取草稿改用記憶體的後續整合見上一節；圖片 blob 可由其他草稿、已保存訊息或其他程序共用，因此未刪除無法確認為無主的內容。

## 代理記憶工具的原回合身分（2026-11-05）

直接對話、群組成員與信箱喚醒的記憶寫入及刪除，沿用實際執行回合的身分票據；審核前後檢查票據，並在代理資料的最終持久寫入時，同時持有票據與資料檔鎖。其他程序修改身分再還原，即使本程序其後重新載入最新快照，也不能讓舊核准寫入記憶。記憶搜尋與自動注入在取得內容前後檢查回合票據。公開資料改動不撤銷已開始的回合；無關代理變更不撤銷票據。

`memory-persona-red.log` 重現舊回合在跨實例身分修改與本程序重新載入後仍能寫入。`memory-persona-related-v3.log` 的 134 項測試及 `memory-persona-focused-v3.log` 覆蓋提交前才變更、無關變更、搜尋、直接對話／群組／信箱實際核准及獨立程序的資料鎖。首次完整回歸 `memory-persona-full-v1.log` 有一項離線 Mermaid WebView 載入逾時，其餘同套件的 WebView 測試通過；該案例於 `memory-persona-mermaid-retry.log` 單獨重跑通過，但首次回歸仍為失敗。第二輪完整回歸 `memory-persona-full-v2.log` exit 0：2,669 Swift Testing methods／270 suites，七項真實 Codex 測試預設 skipped。原生 Xcode Debug 及獨立 Debug 封裝與驗證通過（`memory-persona-native.log`、`memory-persona-native-verify.log`、`memory-persona-package.log`、`memory-persona-package-verify.log`），均為臨時簽章。

此保護適用已傳入原回合票據的記憶工具，不等於所有代理管理工具及所有背景記憶整理皆已涵蓋；已送交外部 provider 的內容不能撤回。其他儲存交接、正式簽章及真實 Codex 測試仍待驗證。

## 人類啟動的代理信箱身分世代（2026-11-05）

手動信箱訊息及問題、憑證回覆在保存前捕捉兩位代理的排隊與回合身分票據，並在同一次提交時持有排隊票據；開始執行時再次檢查排隊票據，後續回覆及委派沿用回合票據。私人執行身分被其他程序修改再還原後，舊工作不能執行；已保存的問題答案或憑證結果保留，不會自動重新執行。公開名稱或簡介變更會撤銷待執行工作，但不撤銷已開始的回合。

`human-mailbox-persona-red.log` 重現手動訊息及問題答案在身分變更後仍喚醒代理。首次完整回歸 `human-mailbox-persona-full-v1.log` 發現公開簡介更新使已執行的信箱回合取消，因而中止；改用分開的排隊與回合票據後，`human-mailbox-persona-focused-v3.log` 驗證手動訊息、問題答案、提供或取消憑證、執行期間拒絕遲到發布、公開資料變更的時點，以及實際 App 自我更新。無關代理變更仍可正常完成。完整回歸 `human-mailbox-persona-full-v2.log` exit 0：2,665 Swift Testing methods／270 suites，七項真實 Codex 測試預設 skipped。原生 Xcode Debug 與獨立 Debug 封裝及驗證通過（`human-mailbox-persona-native-v2.log`、`human-mailbox-persona-native-verify-v2.log`、`human-mailbox-persona-package-v2.log`、`human-mailbox-persona-package-verify-v2.log`），均為臨時簽章。

憑證實際寫入與後續信箱回條是獨立操作：回條提交失敗或工作取消不會撤回已寫入的憑證。跨程序記憶工具、其他尚未接入票據的入口，以及正式簽章和真實 Codex 測試仍待驗證。

## 代理委派的身分世代（2026-11-05）

代理間委派在核准前捕捉傳送者與接收者的持久身分票據，群組委派則捕捉原始完整成員票據；最終佇列或群組貼文寫入時持有這些票據。已排隊的工作在喚醒時重驗，代理回覆、私人歷史、通道及反應提交繼續帶入原票據；後續委派也沿用上游票據。群組貼文已成功保存後若票據失效，保留貼文並停止排隊的回覆工作。無關代理變更不撤銷工作；這些委派採較保守的排隊身分票據，執行期間公開名稱或簡介變更也會撤銷。

`delegation-persona-focused-v2.log` 驗證核准期間及排隊後跨實例修改再還原；`delegation-persona-related-v1.log` 的 98 項測試涵蓋群組喚醒與既有委派、直接對話及背景工作。首次完整回歸 `delegation-persona-full-v1.log` 因四個 HTTPS 附件案例仍預期身分變更後排程成功而失敗；測試改為核對新的取消結果後，`delegation-persona-routine-v2.log` 的 96 個附件案例通過。第二輪完整回歸 `delegation-persona-full-v2.log` exit 0：2,661 Swift Testing methods／270 suites，七項真實 Codex 測試預設 skipped。原生 Xcode Debug 和獨立 Debug 封裝及驗證通過（`delegation-persona-native.log`、`delegation-persona-native-verify.log`、`delegation-persona-package.log`、`delegation-persona-package-verify.log`），均為臨時簽章。

本次保護限於有繼承票據的委派路徑；人類手動啟動的信箱及回覆後續整合見上一節，既有投影與其他入口仍須個別驗證。保護在下一次檢查或提交偵測變更，不能主動撤回已送交外部服務的動作。其他儲存檔、草稿與附件交接、正式簽章及真實 Codex 測試仍待處理。

## 直接對話的代理身分世代（2026-11-05）

有代理綁定的直接回合在排隊前捕捉原始排隊及回合身分票據。真正取得執行通道時重驗排隊票據；執行後的串流畫面更新、對話保存、文字／圖片／檔案／遠端及圖集訊息保存，以及直接外部通道佇列提交使用原回合票據。其他操作若同時保存含該回合的對話，也會帶上票據，避免把失效的串流快照一併寫入。私人身分世代失效後，只針對原對話及原工作識別退休已保存的占位與審核狀態，不保存失效的串流文字。已開始回合的公開名稱與簡介變更仍不撤銷原提示；排隊期間的同類變更會撤銷入場。

`direct-persona-red.log` 重現另一實例修改私人指示再還原後，舊串流及工具訊息仍被保存。`direct-persona-related-v2.log` 的 117 項測試涵蓋直接對話、通道、附件、問題、憑證、排程與入站工作；`direct-persona-focused-v5.log` 另涵蓋排隊與已開始回合、無關變更、配額保留後才變更身分的最終寫入競爭，以及外部通道核准期間的跨實例變更。完整回歸 `direct-persona-full-v1.log` exit 0：2,655 Swift Testing methods／270 suites，七項真實 Codex 測試預設 skipped。原生 Xcode Debug 與獨立 Debug 封裝及驗證通過（`direct-persona-native.log`、`direct-persona-native-verify.log`、`direct-persona-package.log`、`direct-persona-package-verify.log`），均為臨時簽章。

保護在下一個檢查或提交時偵測跨程序變更，不會主動通知正等待中的外部 provider；先前已合法交付的外部效果不能撤回。代理間委派、記憶工具、部分排程／事件入場及其他尚未繼承原票據的操作仍須各自驗證，不能視為所有入口均已完成。舊版程式、其他儲存檔、草稿與附件交接、正式簽章及真實 Codex 測試仍待處理。

## 代理身分票據的持久世代（2026-11-05）

代理資料分別保存排隊與已開始回合的身分世代。私人指示、角色、模型或封存狀態等執行身分改變會產生新世代；即使另一程序隨後還原原值，先前取得的票據仍不能通過。公開名稱與簡介改變會更新排隊世代，但保留已開始回合的世代；無關代理、在線狀態與未讀等變更不撤銷該票據。舊資料缺少世代時可讀取，第一次相關身分變更會建立世代；損壞紀錄不接受為有效票據。

已接入的群組成員與直接反應身分票據在檢查及最終同步提交時讀取持久世代，並在提交期間持有代理資料鎖；合併多個同檔案票據只取得一次鎖。`persona-durable-red.log` 重現跨實例變更後還原仍可使用舊票據；`persona-durable-related-v2.log` 的 104 項測試涵蓋私人與公開欄位、無關變更、舊格式、損壞資料、群組真實回覆及獨立程序的最終提交鎖。完整回歸 `persona-durable-full-v1.log` exit 0：2,650 Swift Testing methods／270 suites，七項真實 Codex 測試預設 skipped。原生 Xcode Debug 與獨立 Debug 封裝及驗證通過（`persona-durable-native.log`、`persona-durable-native-verify.log`、`persona-durable-package.log`、`persona-durable-package-verify.log`），均為臨時簽章。

這只保護實際繼承上述票據的入口；一般直接回合的後續整合見上一節，部分排程／事件與其他尚未接入的路徑仍須逐一整合，不能視為全部代理執行已具跨程序身分保護。已交給外部服務的非同步效果不能撤回；舊版或直接修改資料的程序不受此協定約束。其他儲存檔、草稿與附件交接、正式簽章及真實 Codex 測試仍待處理。

## 提醒對話投影的原始擁有者版本（2026-11-05）

新建提醒 outbox 記錄原始對話資料庫身分與擁有者版本；同一提醒週期的不同階段必須沿用該版本。發出記錄時以原始活動觀察或新取得的唯一擁有者觀察保護寫入；投影、重播及無變更的重播均在對話資料庫的最終交易檢查原始版本，並持有復原協調鎖。聊天中的回覆也在應用排程選擇前重驗並持有相同擁有者觀察，避免跨實例綁定、隱藏或重複擁有者變更後還原，仍採用舊卡片。版本不符時不改寫對話或把舊紀錄移到新擁有者。

歷史 outbox 若缺少原始版本，無法安全推定當時的擁有者：不自動投影或啟用其聊天卡片；使用者仍可在工作區明確選擇，不會把該選擇冒認成舊聊天的回條。

`nudge-projection-red.log` 重現跨實例隱藏、重新綁定及重複擁有者改變後還原，仍接受舊投影。`nudge-projection-related-v2.log` 的 158 項測試涵蓋最終交易前變更、無變更重播、版本持久化、實際 App 回覆、重開後回條重播、舊紀錄及既有提醒功能。完整回歸 `nudge-projection-full-v1.log` exit 0：2,643 Swift Testing methods／270 suites，七項真實 Codex 測試預設 skipped。原生 Xcode Debug 與獨立 Debug 封裝及驗證通過（`nudge-projection-native.log`、`nudge-projection-native-verify.log`、`nudge-projection-package.log`、`nudge-projection-package-verify.log`），均為臨時簽章。

outbox 與聊天仍是兩個獨立提交，故障後可重試，但並非跨儲存系統原子交易；已交付外部 provider 的確認工作也不能回撤。舊版程式或直接修改資料的程序不受此協定約束。跨程序代理身分票據、其他儲存檔、草稿與附件交接、正式簽章及真實 Codex 測試仍待處理。

## 子代理啟動與引導競爭（2026-11-05）

子代理啟動在跨 actor 等待前預留名額，並在代理資料的持久提交處重新檢查全部活躍工作及同一父工作上限；資料衝突會重新載入後有限次重試，避免同時啟動及多個服務實例繞過上限。父工作取消也會撤銷尚在登記的啟動。排隊工作開始、等待輸入及重新排隊時，無關資料寫入造成的衝突會有限次重試。

引導須先保存狀態才成為待送內容；保存失敗不會在之後被工作執行。執行及結束會等正在保存的引導完成，再判斷要繼續或結束；工作已進入結束程序時拒絕新的引導。

`subagent-admission-red.log` 重現無關寫入造成排隊工作與引導失敗、被拒引導後來仍執行、同時啟動超出上限。`subagent-admission-related-v1.log` 的 59 項測試涵蓋以上情境、多個服務實例共享上限、停止與既有子代理流程。完整回歸 `subagent-admission-full-v1.log` exit 0：2,636 Swift Testing methods／270 suites，七項真實 Codex 測試預設 skipped。原生 Xcode Debug 與獨立 Debug 封裝及驗證通過（`subagent-admission-native.log`、`subagent-admission-native-verify.log`、`subagent-admission-package.log`、`subagent-admission-package-verify.log`），均為臨時簽章。

協調限於使用同一代理資料檔與鎖協定的程序；衝突持續超過重試次數時會回報失敗。不同程序的執行排程仍不共用同一條 agent lane；跨程序代理身分票據、其他儲存檔、提醒投影、草稿與附件交接及正式簽章仍待處理。

## 子代理執行存活與重開復原（2026-11-05）

每筆排隊、執行或等待輸入的子代理工作，現在在登記時持有獨立程序鎖，並將擁有者識別寫入代理資料；新實例只在鎖已釋放或舊資料沒有擁有者時，才將工作標記中斷並建立喚醒。只有持鎖實例能更新或結束該工作。正常結束在狀態與喚醒保存後釋放鎖；若完成時碰到無關資料衝突，會重新載入並有限次重試，持續儲存失敗則釋放鎖，供後續重開復原。損壞或矛盾的擁有者紀錄拒絕復原，不覆寫資料。

`subagent-lease-red.log` 重現第二實例將存活工作誤判為中斷；`subagent-lease-focused-v2.log` 另重現完成時的並行寫入衝突。修正後 `subagent-lease-related-v2.log` 的 54 項測試涵蓋三種活躍狀態、真正獨立程序退出、非擁有者更新拒絕、舊格式、損壞擁有者資訊、衝突重試及儲存故障後復原。完整回歸 `subagent-lease-full-v1.log` exit 0：2,631 Swift Testing methods／270 suites，七項真實 Codex 測試預設 skipped。原生 Xcode Debug 與獨立 Debug 封裝及驗證通過（`subagent-lease-native.log`、`subagent-lease-native-verify.log`、`subagent-lease-package.log`、`subagent-lease-package-verify.log`），均為臨時簽章。

此機制只協調遵守該鎖的程序及子代理紀錄；舊版或直接修改資料的外部程序不受約束。儲存持續失敗的工作須等待後續重開復原，程序異常退出留下的空鎖檔不自動回收。跨程序代理身分票據、其他儲存檔、提醒投影、草稿與附件交接及正式簽章仍待處理。

## 記憶片段清理的跨實例協調（2026-11-05）

清理要求在代理資料鎖內合併至既有旁檔，先持久保存要求，再比對並更新主要資料；舊快照衝突時要求保留，供後續清理或啟動復原。一般代理資料寫入遇到待處理要求，會先依最新資料復原清理、拒絕原寫入並載入新快照；記憶片段讀取也檢查旁檔及資料版本。損壞的旁檔不被覆寫。另一實例完成清理後，本實例刷新資料會撤銷暫停中的記憶整理工作，避免舊結果落盤。旁檔僅含帳號及來源識別，不含對話文字。

`episode-journal-red.log` 重現清理要求被覆寫及待清理資料仍可讀寫；`episode-journal-related-v1.log` 的 47 項測試涵蓋要求合併、舊快照衝突、損壞旁檔、啟動復原、實際 App 清理及外部清理後的暫停整理。完整回歸 `episode-journal-full-v1.log` exit 0：2,625 Swift Testing methods／270 suites，七項真實 Codex 測試預設 skipped。原生 Xcode Debug 與獨立 Debug 封裝及驗證通過（`episode-journal-native.log`、`episode-journal-native-verify.log`、`episode-journal-package.log`、`episode-journal-package-verify.log`），均為臨時簽章。

協調僅涵蓋遵守同一鎖的程序；若要求無法寫入旁檔，其他程序無法得知該要求。已送至外部 provider 的資料無法撤回。子代理存活復原見上一節；跨程序代理身分票據、其他儲存檔、提醒投影、草稿與附件交接及正式簽章仍待處理。

## 代理資料的跨實例寫入（2026-11-05）

`AgentService` 現在以固定鎖檔協調啟動復原與完整資料檔提交，寫入前比對上次讀取的檔案內容，每次成功提交產生新的持久版本。另一個遵守協定的實例先提交時，舊寫入會拒絕並載入最新資料，發布新的快照，也會撤銷舊的本機代理身分票據；呼叫端需重新檢視後重試。舊格式在首次提交時取得版本；外部檔案損壞時不會覆寫。鎖檔不含代理資料。

`agent-cas-red.log` 重現另一實例新增代理被舊編輯覆蓋；`agent-cas-related-v3.log` 的 72 項測試涵蓋衝突與重試、同時建立、修改後還原、獨立程序持鎖、舊格式及損壞檔案。`agent-cas-full-v1.log` 因繁中窄版深色圖片審核的 OCR 遺漏字元而失敗；測試新增對同一畫面像素的放大辨識，仍精確比對完整文字，`agent-cas-ocr-v1.log` 的 56 個畫面組合通過。完整回歸 `agent-cas-full-v2.log` exit 0：2,620 Swift Testing methods／270 suites，七項真實 Codex 測試預設 skipped。原生 Xcode Debug 與獨立 Debug 封裝及驗證通過（`agent-cas-native.log`、`agent-cas-native-verify.log`、`agent-cas-package.log`、`agent-cas-package-verify.log`），均為臨時簽章。

這不是完整的跨程序代理身分撤銷：其他程序修改後，既有票據在本實例偵測到寫入衝突前仍可能有效；尚須將持久身分世代納入最終提交。記憶清理旁檔的後續協調見上一節；其他儲存檔與舊版程式也未由此協定完整協調，代理啟動時對其他存活程序的執行復原、提醒投影、草稿與附件交接及正式簽章仍待處理。

## Webhook 憑證建立中斷復原（2026-11-05）

設定畫面建立路由時，先在持久狀態記錄路由與憑證參照，並以程序鎖保護本次建立，再寫入 Keychain。發布路由時會在同一筆狀態寫入中移除建立紀錄；取消或確認建立程序已結束後，未完成的參照會轉為退役及待清理。其他實例不會清理仍持鎖的建立作業，也無法在其間借用相同路由 ID 或憑證參照。建立紀錄不保存憑證內容；重複或矛盾的紀錄會停止清理。

`ingress-create-red.log` 重現憑證已寫入但路由尚未發布時無法復原；`ingress-create-related-v3.log` 的 103 項測試驗證隔離 Keychain、正常發布、取消後重試、跨實例保留活躍作業、獨立程序退出後恢復及損壞紀錄的防護。原生 Xcode Debug 與獨立 Debug 封裝及驗證通過（`ingress-create-native.log`、`ingress-create-native-verify.log`、`ingress-create-package.log`、`ingress-create-package-verify.log`），均為臨時簽章。完整回歸 `ingress-create-full-v1.log` exit 1：圖片審核文字辨識在繁中窄版深色的一個案例辨識錯誤；同一方法的 28 個案例在 `ingress-create-ocr-retry.log` 單獨重跑通過。重新執行完整回歸 `ingress-create-full-v2.log` exit 0：2,614 Swift Testing methods／270 suites，七項真實 Codex 測試預設 skipped，原失敗的 28 個案例全部通過。

復原由設定資料重載觸發，清理失敗時仍保留待清理紀錄；舊版程式或直接修改 Keychain 的外部程序不受此協定約束。代理設定世代、提醒投影、草稿與附件交接及正式簽章仍未完成。

## Webhook 路由憑證退役與重試（2026-11-05）

設定畫面刪除路由時，若沒有其他路由共用該憑證參照，會在同一筆路由狀態寫入中將參照永久標記為退役並加入待清理清單。新路由與路由修改均拒絕退役參照，因而 Keychain 清理期間與中斷後重試不會刪除重建路由的憑證；仍被其他路由使用的參照會保留至最後一條路由刪除。Keychain 刪除失敗或完成前中斷會保留待清理紀錄，設定資料重載時可重試。建立路由時若 Keychain 寫入成功但路由保存失敗，也會先安全退役未使用參照，再清理憑證。

`ingress-secret-retire-red.log` 重現刪除與憑證清理之間的參照重用；`ingress-secret-related-v4.log` 的 96 項測試驗證共用參照、清理期間的跨實例競爭、失敗後重開重試、損壞的清理紀錄及隔離 Keychain；亦驗證實際 App 設定的建立及刪除。完整串行回歸 `ingress-secret-full-v1.log` exit 0：2,607 Swift Testing methods／270 suites，七項真實 Codex 測試預設 skipped。原生 Xcode Debug 與獨立 Debug 封裝及驗證通過（`ingress-secret-native.log`、`ingress-secret-native-verify.log`、`ingress-secret-package.log`、`ingress-secret-package-verify.log`），均為臨時簽章。

此協定適用遵循退役紀錄的程序；舊版或直接修改 Keychain 的外部程序不受約束。憑證建立的中斷復原見上一節；代理設定世代、提醒投影、草稿與附件交接及正式簽章亦未完成。

## Webhook 路由編輯與刪除世代（2026-11-05）

路由建立及刪除在提交時核對路由自己的持久世代；舊實例不能覆蓋另一實例的修改、復活已刪除路由，或刪除重建後的路由。既有路由修改必須提供原始快照，避免重新載入後的舊編輯取得新版本。設定畫面取得並保留顯示時的快照，刪除動作傳遞該快照，即使畫面已重新載入也不會刪除另一世代。

`ingress-edit-red.log` 重現過期修改與刪除；`ingress-edit-related-v3.log` 的 89 項測試驗證多實例修改、刪除重建、重新載入後的舊快照，以及實際 App 刪除動作。完整串行回歸 `ingress-edit-full-v1.log` exit 0：2,599 Swift Testing methods／270 suites，七項真實 Codex 測試預設 skipped。原生 Xcode Debug 與獨立 Debug 封裝及驗證通過（`ingress-edit-native.log`、`ingress-edit-native-verify.log`、`ingress-edit-package.log`、`ingress-edit-package-verify.log`），均為臨時簽章。

此協定只涵蓋遵守版本協定的程序。路由刪除與 Keychain 憑證交接的後續補強見上一節；代理設定世代、提醒投影、草稿與附件交接及正式簽章也尚未完成。

## Webhook 接收狀態跨實例協調（2026-11-05）

Webhook 路由、nonce 與稽核紀錄使用共用檔案鎖，在鎖內重新讀取並合併變更；路由每次修改或刪除均更新持久版本，等待憑證的舊請求不能跟隨另一實例刪除後重建的路由。同一 nonce 的非同步交接另持有限量分區的程序鎖，避免多實例同時交接；分區碰撞會回覆忙碌，程序結束則由系統釋放鎖。一般接收器保留先記錄 nonce 的防重播行為，明確標示為持久且冪等的接收器仍可在交接前中斷後重試。

`ingress-peer-red.log` 重現另一實例接受已使用 nonce 與路由刪除重建後舊請求仍通過；`ingress-peer-related-v3.log` 的 84 項接收器與平台事件測試通過，包含真正子程序持鎖及退出後重試、稽核紀錄合併。完整串行回歸 `ingress-peer-full-v1.log` exit 0：2,594 Swift Testing methods／270 suites，七項真實 Codex 測試預設 skipped。原生 Xcode Debug 與獨立 Debug 封裝及驗證通過（`ingress-peer-native.log`、`ingress-peer-native-verify.log`、`ingress-peer-package.log`、`ingress-peer-package-verify.log`），均為臨時簽章。

此協調只涵蓋遵守同一鎖協定的程序；路由版本在交接前檢查，交接進入非同步接收器後無法撤銷已接受的外部效果。路由編輯的後續補強見上一節；代理設定世代、提醒投影、草稿與附件交接及正式簽章亦未完成。

## 排程資料的跨實例協調（2026-11-05）

排程資料升至版本 5。新實例以同一個檔案鎖、內容摘要及每次寫入更新的世代識別核對狀態；過期快照不會覆蓋另一實例的提交，事件接收會重新讀取並重試。各次執行持有獨立系統鎖，新實例不會把仍持鎖的工作標記為中斷；鎖持有者消失後才會復原為 interrupted。執行完成時只在鎖內更新該執行及其通知，保留期間由其他實例新增的事件與設定。過期定義編輯以及暫停後再恢復的舊編輯會遭拒；未改變的定義編輯保留其他實例更新的執行時間。

`automation-peer-red-v1.log` 重現兩個實例互相覆蓋事件及誤判活躍工作；`automation-peer-completion-red.log` 重現執行完成與另一實例新增事件的衝突；`automation-peer-edit-red.log` 和 `automation-peer-pause-aba-red.log` 重現過期編輯。`automation-peer-process-v1.log` 以獨立子程序驗證鎖及程序結束後復原；`automation-peer-related-v8.log` 的 232 項相關測試通過。第一輪完整回歸發現測試以同一舊版定義反覆建立獨立情境，遭新的版本檢查拒絕；測試改為使用獨立定義。第二輪發現執行鎖識別留在已完成紀錄中，影響既有紀錄比對；完成及復原時已改為移除識別，`automation-peer-related-v10.log` 的受影響測試通過。這兩輪回歸及等待中的封裝均主動中止，不視為通過。

最後完整串行回歸 `automation-peer-full-v3.log` exit 0：2,589 Swift Testing methods／270 suites，七項真實 Codex 測試預設 skipped。原生 Xcode Debug 與獨立 Debug 封裝及驗證通過（`automation-peer-native-v2.log`、`automation-peer-native-verify-v2.log`、`automation-peer-package-v3.log`、`automation-peer-package-verify-v3.log`），均為臨時簽章。

此協調適用遵守新鎖及版本協定的程序；已在執行的舊程式與未遵守協定的外部修改不能納入保證。Webhook nonce 的獨立儲存仍未建立跨程序協調；代理設定變更後還原的世代、提醒對話投影、草稿／附件交接及正式簽章仍待處理。升級後舊版程式無法開啟版本 5 資料。

## 事件的持久交接與逐目標入場（2026-11-05）

排程資料升至版本 4：接收事件時保存事件內容、帳號與符合條件的各目標版本；實際入場時在同一次儲存中保存執行紀錄並移除該目標。排程器會重試仍待入場的事件，重開及不同批次順序不會重複執行已入場目標。對話擁有者世代、直接／群組綁定識別、代理設定、定義或使用者暫停世代改變時，舊目標不會取得新權限；不同帳號不會取走原帳號的待辦。事件及其他排程資料以私有權限建立暫存檔並原子替換。App 的 webhook 接收使用明確標示的持久且冪等接收端，先完成事件交接再保存 nonce；一般接收端維持先保留 nonce 的既有安全行為。

`event-partial-retry-red-v3.log` 重現部分目標成功後，重開仍無法重試其餘目標；`event-ingress-handoff-red.log` 重現接收端在交接前中斷後，先前 nonce 阻擋重送；`event-journal-private-red.log` 重現事件檔案權限過寬。`event-journal-focused-v1.log`、`event-journal-focused-v2.log`、`event-journal-pause-v1.log`、`event-journal-scope-v1.log`、`event-journal-identity-v1.log` 及 `event-journal-private-focused.log` 驗證重啟、帳號切換、暫停恢復、擁有者及代理設定變更、分批重排、儲存失敗、接收中斷與檔案權限。`event-journal-related-v5.log` 的 221 項相關測試通過。第一輪完整回歸及封裝因新增代理身分檢查而主動中止，不視為通過。

最後完整串行回歸 `event-journal-full-v2.log` exit 0：2,578 Swift Testing methods／270 suites，七項真實 Codex 測試預設 skipped。原生 Xcode Debug 與獨立 Debug 封裝及驗證通過（`event-journal-native-v2.log`、`event-journal-native-verify-v2.log`、`event-journal-package-v2.log`、`event-journal-package-verify-v2.log`），均為臨時簽章。

事件入場後若程序在實際執行前中斷，現有執行紀錄標為 interrupted，不會自動重複可能已造成外部效果的工作。代理設定以欄位摘要比對，尚無持久世代識別來偵測設定變更後再還原；事件 JSON 的後續協調見上一節，ingress nonce 儲存仍待處理。舊版程式無法開啟版本 4 資料。提醒對話投影與重播、草稿及附件交接與正式簽章仍待處理。

## 排程與事件的最終入場（2026-11-05）

直接對話的背景排程與事件執行在持久化入場識別時，持有原始活動觀察並重新核對最新狀態；擁有者變更後還原、變更到需提醒／暫停的狀態，或已發布提醒變成過期狀態時，拒絕過期入場。排程在重新取得有效觀察後可重試。群組與手動執行保留其既有生命週期處理。

`admission-owner-red-v1.log` 使用第二個 SQLite 連線重現兩種入口在擁有者變更循環後仍入場；`admission-owner-focused-v2.log`、`admission-owner-retry-v1.log` 驗證拒絕與排程重試，也驗證入場前新增未讀狀態會重新評估。`admission-owner-related-v1.log` 的 123 項相關測試通過。完整串行回歸 `admission-owner-full-v1.log` exit 0：2,567 Swift Testing methods／270 suites，七項真實 Codex 測試預設 skipped。原生 Xcode Debug 與獨立 Debug 封裝及驗證通過（`admission-owner-native.log`、`admission-owner-native-verify.log`、`admission-owner-package.log`、`admission-owner-package-verify.log`），均為臨時簽章。

事件接收與入場重試的後續補強見上一節；入場之後的非同步執行與其他資料庫／外部動作不是一個原子交易。提醒後續對話投影與重播、草稿及附件交接仍待處理。

## 跨程序未讀狀態與排程保護（2026-11-05）

資料庫升至版本 21，依帳號與代理保存擁有者版本；對話建立、刪除、綁定或隱藏狀態改變時在同一交易更新，包含變更後又還原的情況。排程保護實際使用未讀狀態時，在獨立資料庫連線內核對擁有者唯一性、版本及資料庫檔案身分，讀取最新狀態，並在同步決策期間持有 SQLite 寫入鎖；資料庫搶救時亦保留版本。與其他擁有者無關的變更不會撤銷觀察。

`cross-process-unread-red.log` 重現另一實例的已讀變更未反映及擁有者變更後還原仍可使用舊觀察；`cross-process-unread-related-v2.log` 驗證跨實例更新、綁定／隱藏／重建／重複擁有者的變更循環、同一帳號的排程保護、並行升級及搶救。測試另啟動獨立 `sqlite3` 子程序，確認決策期間其他程序的寫入被鎖住，結束後可寫入。

完整串行回歸 `cross-process-unread-full-v1.log` exit 0：2,563 Swift Testing methods／270 suites，七項真實 Codex 測試預設 skipped。原生 Xcode Debug 與獨立 Debug 封裝及驗證通過（`cross-process-unread-native.log`、`cross-process-unread-native-verify.log`、`cross-process-unread-package.log`、`cross-process-unread-package-verify.log`），均為臨時簽章。

排程提醒的 outbox 寫入現持有原始活動觀察的同步授權；另一實例若在先前檢查後改變並還原擁有者，寫入會遭拒絕。`nudge-publication-authority-red-v2.log` 重現授權撤銷後仍寫入，`nudge-publication-authority-focused.log` 及 `nudge-publication-authority-app-v1.log` 驗證拒絕撤銷的授權及實際 App 活動來源的跨實例擁有者循環。

第一輪完整回歸 `nudge-publication-authority-full.log` 在實際排程測試發生鎖重入，取樣 `nudge-publication-authority-sample.txt` 確認原因後主動中止，不視為通過。提交檢查改讀同一 actor 內的持久保護欄位，避免重入活動觀察；`nudge-publication-authority-related-v2.log` 的 121 項相關測試通過。最後完整串行回歸 `nudge-publication-authority-full-v2.log` exit 0：2,565 Swift Testing methods／270 suites，七項真實 Codex 測試預設 skipped。原生 Xcode Debug 與獨立 Debug 封裝及驗證通過（`nudge-publication-authority-native-v2.log`、`nudge-publication-authority-native-verify-v2.log`、`nudge-publication-authority-package-v2.log`、`nudge-publication-authority-package-verify-v2.log`），均為臨時簽章。

此機制保護遵循資料庫鎖與復原協調的程序；它不使其他儲存系統的所有操作成為同一筆交易，也不處理所有草稿與附件交接。提醒 outbox 與對話資料庫仍是獨立提交；後續投影及重播的原始擁有者版本保護見本文件最上方。排程執行入場的後續補強見上一節。升級版本 21 後，舊版程式無法開啟新版資料庫。

## 背景對話寫入與重建世代（2026-11-05，驗證進行中）

頻道首次建立對話時在寫入交易內重新檢查唯一擁有者；頻道接收、排程活動、外送紀錄及取消收尾改為核對準備時的目標對話並只寫入該對話，避免覆蓋其他實例的變更。若同一對話在提交前改變，操作拒絕過期寫入；這不自動合併所有並行修改。

綁定授權在同一資料庫交易中取得對話世代識別；頻道接收、外送重播、排程活動、取消收尾、代理反應及已讀操作核對該識別。一般 App 已讀操作則使用畫面載入時擷取的識別。`targeted-activity-write-red.log` 和 `incoming-owner-targeted-red.log` 重現無關重建對話阻擋背景寫入、目標更新被覆蓋與重複擁有者；`recreated-inbound-lease-red.log` 和 `recreated-read-state-red.log` 重現重建後新授權無法接收及舊授權仍能修改已讀。`background-incarnation-related-v1.log` 與 `background-incarnation-read-related-v1.log` 驗證相關修正及 App 已讀操作。

完整串行回歸 `background-incarnation-full-v1.log` exit 0：2,556 Swift Testing methods／270 suites，七項真實 Codex 測試預設 skipped。原生 Xcode Debug 與獨立 Debug 封裝及驗證通過（`background-incarnation-native.log`、`background-incarnation-native-verify.log`、`background-incarnation-package.log`、`background-incarnation-package-verify.log`），均為臨時簽章。

這些變更仍未解決所有整批快照保存、跨程序即時撤銷、草稿與附件交接或各背景入口的世代問題。

## 重建對話的畫面與刪除識別（2026-11-05，驗證進行中）

刪除重建後的對話時，資料庫會在同一交易內核對重建識別；舊視窗和先前重建世代無法刪除新世代。主要對話清單在取得中繼資料時一併取得識別；訊息分頁與識別在同一資料庫快照讀取，若與畫面持有的世代不同則拒絕混合。App 的一般保存、卡片保存及刪除傳遞畫面持有的識別；搜尋結果及通知進入對話也使用成對讀取。

`recreated-conversation-delete-red.log` 重現舊世代仍能刪除新對話；`recreated-conversation-app-focused-v1.log` 以實際 AppModel 驗證重建後載入、改名、刪除及舊 AppModel 無法改名或刪除新對話，儲存層另驗證前一世代識別遭拒絕。`recreated-conversation-app-related-v1.log` 啟動復原、搜尋及儲存相關測試通過。完整串行回歸 `recreated-conversation-app-full-v1.log` exit 0：2,547 Swift Testing methods／270 suites，七項真實 Codex 測試預設 skipped；原生 Xcode Debug 與獨立 Debug 封裝及驗證通過（`recreated-conversation-app-native.log`、`recreated-conversation-app-native-verify.log`、`recreated-conversation-app-package.log`、`recreated-conversation-app-package-verify.log`），均為臨時簽章。

此增量尚未涵蓋所有代理／背景入口和整批保存；刪除前的草稿與其他儲存狀態仍可能與不同世代競爭，不能據此宣稱跨資料庫刪除已完成。

## 已刪除對話的跨實例寫入（2026-11-05，驗證進行中）

資料庫升至版本 20。明確刪除對話時，將該 ID 的刪除識別與對話、索引刪除放在同一交易；對話尚未首次落盤時也記錄 ID。一般單筆及整批對話保存會在寫入交易中核對識別，拒絕以過期資料重建已刪除對話。明確重建相同 ID 時，資料庫建立新的版本識別，後續單筆寫入須提供該識別；舊版識別不能覆寫重建的對話。當可信的目前版本資料庫進行損壞資料搶救時，復原流程保留刪除與重建識別，無法讀取可信識別時停止復原。

`deleted-conversation-fence-red.log` 重現刪除後舊實例及重開後儲存重新建立對話；`deleted-conversation-fence-focused-v3.log` 驗證阻止重建、未首次保存的刪除、交易回滾、可信資料庫搶救及並行升級。完整回歸 `deleted-conversation-fence-full-v1.log` 與原生及獨立封裝 v1 在修正測試期間主動中止；`deleted-conversation-fence-full-v2.log` 發現既有同 ID 重建流程被阻擋，主動中止，均不視為通過。新增明確重建及版本識別後，`deleted-conversation-fence-recreate-v1.log` 的儲存與訂閱案例通過。

最後來源的 `deleted-conversation-fence-full-v3.log` exit 0：2,545 Swift Testing methods／270 suites，七項真實 Codex 測試預設 skipped；包含重建版本識別跨資料庫搶救的測試。原生 Xcode Debug 與獨立 Debug 封裝及驗證通過（`deleted-conversation-fence-native-v3.log`、`deleted-conversation-fence-native-verify-v3.log`、`deleted-conversation-fence-package-v3.log`、`deleted-conversation-fence-package-verify-v3.log`），均為臨時簽章。

此識別適用新版本使用這些資料庫保存入口的寫入；已在執行、未遵守新協定的舊版本及無法辨識架構的嚴重損壞資料庫不在此保證範圍。重建識別目前只接入儲存 API，尚未接入 App 的所有後續寫入及整批保存路徑；不能宣稱同 ID 重建已完整支援。自版本 20 升級後，舊版本程式無法開啟新版資料庫；其他快照式更新的跨實例衝突和附件刪除交接仍待處理。

## 單一對話儲存的跨實例交錯（2026-11-05，驗證進行中）

一般 `upsert` 在受保護的 SQLite 寫入交易內讀取當前資料、重新檢查綁定，並只更新目標對話；不再以交易前的全庫快照重寫其他對話。完整及分頁視圖均根據呼叫端已載入的訊息 ID，在同一交易保留未見過的持久訊息及其地址保留資訊，同時仍可刪除明確載入過的訊息。單一對話更新不會將原本未就緒的全域搜尋索引標成就緒。

`targeted-upsert-red-v2.log` 重現另一個實例的更新、新增及刪除被過期儲存撤銷，並以觸發器重現不相關訊息遭重寫；`paged-upsert-red.log` 重現合併之後、提交之前到達的訊息被遺失。此修正不涵蓋同一訊息被多實例同時編輯的衝突、已刪除的目標對話被過期呼叫重建、其他快照式資料庫操作，或附件與對話資料庫之間的交接；相關許可在不同程序間也未形成即時撤銷機制。

`targeted-upsert-focused-v4.log` 驗證多實例交錯、完整／分頁視圖、刪除已載入訊息、索引狀態及提交前綁定變更。第一輪完整回歸 `targeted-upsert-full-v1.log` 發現回滾時部分本地新訊息識別未保留，主動中止；修正本地訊息與回滾識別追蹤後，`targeted-upsert-rollback-v1.log` 的受影響案例通過。第二輪 `targeted-upsert-full-v2.log` 發現代理復原測試以空已載入清單要求刪除訊息，主動中止；測試資料建立流程改為提供確實移除的 ID，保留原有衝突與復原斷言，`targeted-upsert-peer-related-v1.log` 的相關案例通過。兩輪中止的完整回歸均不能視為通過。

第三輪 `targeted-upsert-full-v3.log` exit 1：繁體中文窄視窗深色模式中，期望辨識的文字含 `EXACT`，Vision 的結果為 `EXAT`，其餘測試未報失敗。這輪不能視為完整回歸通過；`targeted-upsert-ocr-retry-v1.log` 單獨重跑相同介面案例的 28 種組合通過。原生 Xcode Debug 建置及驗證（`targeted-upsert-native-v2.log`、`targeted-upsert-native-verify-v2.log`）和獨立 Debug 封裝及驗證（`targeted-upsert-package-v3.log`、`targeted-upsert-package-verify-v3.log`）通過，均為臨時簽章。

後續 `targeted-upsert-full-v4.log` 已到完整測試輸出末尾，所有測試批次顯示通過，合計 2,539 Swift Testing methods／270 suites；七項需明確啟用的真實 Codex 測試 skipped。先前 OCR 案例在此輪 28 種組合亦通過。回讀時程序控制代碼已失效，無法確認退出碼，因此不記為已驗證 exit 0。

## 對話刪除的資料庫寫入範圍（2026-11-04，驗證進行中）

刪除單一對話改為在 SQLite 交易中只刪除該對話及其搜尋索引，保留其他對話與索引；未讀觀察和綁定許可仍在刪除前撤銷。索引原本未就緒時，刪除不會將其標成就緒；索引清理失敗會回滾對話刪除。`targeted-conversation-delete-red.log` 以保護其他對話的資料庫觸發器重現舊實作重寫其他訊息；`targeted-conversation-delete-focused-v1.log` 的 30 methods 通過，涵蓋其他對話不重寫、搜尋、故障回滾及未讀觀察。

`targeted-conversation-delete-full-v1.log` 完整串行回歸 exit 0：2,534 Swift Testing methods／270 suites，七項真實 CLI／服務測試預設 skipped。原生 Xcode Debug 與獨立 Debug 封裝及驗證通過（`targeted-conversation-delete-native.log`、`targeted-conversation-delete-native-verify.log`、`targeted-conversation-delete-package.log`、`targeted-conversation-delete-package-verify.log`），均為臨時簽章。

此修正只涵蓋刪除的資料庫寫入範圍：其他快照式寫入與刪除的跨實例競爭、附件索引與對話資料庫間的刪除交接仍需處理，不能據此宣稱所有並行資料遺失風險已排除。

## Codex 純文字入口隔離（2026-11-04，驗證進行中）

摘要、工作流程及背景任務等直接呼叫 Codex 純文字 provider 的路徑，改用與工具回合相同的暫時目錄、唯讀設定及受限 app-server 橋接，不再直接以預設工具設定執行 `codex exec`。純文字入口不提供 Filicon 動態工具，拒絕傳入工具清單與非預期原生工具／核准請求；模型、推理強度及 system 指令仍會傳遞。

`codex-text-isolation-focused-v1.log` 驗證空工具清單、既有 MCP 伺服器停用、臨時目錄清理、最大推理及非預期工具拒絕；`codex-text-isolation-live-v2.log` 以已安裝 CLI 驗證一般文字回答與要求直接讀寫隔離檔案時的限制，`codex-text-isolation-live-v1.log` 另驗證動態工具仍可運作。這些測試不證明所有模型或所有原生工具類型的安全行為。

`codex-text-isolation-full-v1.log` 完整串行回歸 exit 0：2,532 Swift Testing methods／270 suites；七項真實 CLI／服務測試預設 skipped，其中新增純文字案例已另行執行。原生 Xcode Debug 和獨立 Debug 封裝及驗證通過（`codex-text-isolation-native.log`、`codex-text-isolation-native-verify.log`、`codex-text-isolation-package.log`、`codex-text-isolation-package-verify.log`），均為臨時簽章。Codex app-server 正式環境限制仍見下方相容性紀錄。

## 最大推理強度與資料庫升級（2026-11-04，驗證進行中）

支援的 Codex 模型目錄及明確驗證的 OpenAI 模型現可選擇 `max`，並沿直接送出、重送、Codex CLI 與 OpenAI Responses 傳遞；預設選項標示為「模型預設」，不聲稱關閉推理。七語選項文字已補齊。`ultra` 涉及主動委派，目前橋接禁用原生子代理，尚未接入，不能視為已完成。

資料庫升至版本 19，以交易方式重建對話表並在提交前檢查外鍵；測試涵蓋舊資料、訊息、搜尋、未讀狀態、同時升級與失敗回滾。不同資料庫版本之間仍應以備份與相容版本處理，舊版程式不能讀取較新版本。配額寫入按同一紀錄排隊，不同紀錄可並行；取消等待不執行寫入。`reasoning-max-related-v1.log`、`reasoning-max-upgrade-related-v1.log`、`reasoning-max-race-repeat-v2.log` 驗證相關流程；`reasoning-max-live-v1.log` 以已安裝 CLI 和目錄中的模型完成真實 `max` 推論。

`reasoning-max-full-v1.log` 在前一工作階段中止且已有兩項測試仍固定期待舊 schema 版本，不能視為通過；更新斷言並重跑後，`reasoning-max-full-v2.log` exit 0，2,529 Swift Testing methods／270 suites，五項真實 CLI／服務測試預設 skipped。原生 Xcode Debug 與獨立 Debug 封裝及驗證通過（`reasoning-max-native.log`、`reasoning-max-native-verify.log`、`reasoning-max-package.log`、`reasoning-max-package-verify.log`），均為臨時簽章。

## Codex CLI 動態模型目錄（2026-11-04，驗證進行中）

Codex 模型選單改由安裝中的 CLI `model/list` 取得，保留「Codex CLI default」作為使用者設定的明確選項；依回傳分頁、可見狀態、模型識別與推理強度建構清單，不能由清單推定帳號權限。CLI 目前的傳送路徑只接受文字，因此不因目錄中有圖片能力而宣稱支援附件。當時 `max`／`ultra` 尚未接入；後續 `max` 進度以上節為準。

目錄查詢使用暫時工作目錄、唯讀設定和受限功能，完成、逾時或取消時收尾程序；異常、循環分頁、重複模型與損壞資料不以硬編碼模型掩蓋。`codex-model-catalog-related-v1.log` 的 Provider／橋接／目錄 31 methods 及 App 目錄整合 6 methods 通過；`codex-model-catalog-live-v2.log` 以已安裝 CLI 驗證直接查詢與登錄表顯示。OpenAI 的 [app-server 模型目錄文件](https://learn.chatgpt.com/docs/app-server)與[帳號權限說明](https://developers.openai.com/siwc/token-sharing-open-source/codex-app-server)亦區分目錄與實際推論權限；該介面的正式環境限制仍見下節。

`codex-model-catalog-bridge-live-v1.log` 另驗證共用啟動設定重構後的真實動態工具及隔離讀寫防護。`codex-model-catalog-full-v1.log` 完整串行回歸 exit 0：2,517 Swift Testing methods／270 suites；四項真實服務測試在整輪預設 skipped，相關真實測試另行執行。原生 Xcode Debug 建置及獨立 Debug 封裝與各自驗證通過（`codex-model-catalog-native.log`、`codex-model-catalog-native-verify.log`、`codex-model-catalog-package.log`、`codex-model-catalog-package-verify.log`），為臨時簽章。

## Codex CLI 近期相容性與真實工具測試（2026-11-04，驗證進行中）

已安裝的 Codex CLI `0.166.0-alpha.5.1` 拒絕舊的 `approval_policy=untrusted`。橋接改用 `on-request`，保留唯讀沙箱、停用原生 shell／瀏覽器／code-mode 工具及已繼承 MCP 伺服器，並拒絕非 Filicon 動態工具的原生核准要求。新版 CLI 的動態工具轉送需要本機 code-mode 宿主；保留宿主並繼續停用模型可直接呼叫的 code-mode 功能。另攔截新版 `collabToolCall` 與 `imageView` 事件，並向使用者顯示有界的上游錯誤訊息。

`composer-loaded-codex-live-v1.log` 記錄舊核准設定導致 CLI 無法啟動；`codex-approval-policy-live-v3.log` 與 `-v4.log` 顯示硬編碼及使用者預設模型不被目前帳號支援。真實測試現在可用 `FILICON_CODEX_LIVE_MODEL` 指定測試模型，不更改使用者設定。`codex-security-live-v1.log` 使用 CLI 模型清單中的 `gpt-6-luna`，隔離工具呼叫及請求模型直接讀寫隔離檔案的測試均通過；該案例不證明所有原生工具或模型組合均安全。`codex-code-host-live-v6.log` 以 `gpt-5.6-terra` 成功完成真實群組寫入前的兩道核准及隔離檔案寫入，但同次模型雖執行了工具，未正確轉述結果；`codex-code-host-live-v3.log`、`-v4.log` 和 `-v5.log` 也保留了模型輸出或測試參數不符的失敗，不將個別成功視為穩定性已驗收。

OpenAI 官方將 [Codex app-server](https://learn.chatgpt.com/docs/mcp-server) 列為實驗功能，且指出不支援正式環境；因此即使上述個別真實測試通過，依賴該介面的 Codex 整合仍不可視為正式上線已驗收。CLI 模型清單亦不保證帳號有權使用每個模型。

`codex-bridge-final-full-v1.log` 完整回歸 exit 1：繁中深色 320 點圖片審核畫面的 Vision 將 `EXACT` 識為 `EXAT`。`codex-bridge-ocr-recheck-v1.log` 的同組 28 畫面單獨重跑通過；已檢視 `codex-ocr-check-images/incoming-image-review-zh-Hant-dark-320.png`，文字完整顯示。單獨重跑不改變該輪完整回歸的失敗結果。

第二輪完整串行回歸 `codex-bridge-final-full-v2.log` exit 0：2,511 Swift Testing methods／269 suites，三項真實服務測試預設 skipped，另行執行結果見上。最新原生 Xcode Debug 與獨立 Debug 封裝及各自驗證通過（`codex-bridge-final-native.log`、`codex-bridge-final-native-verify.log`、`codex-bridge-final-package.log`、`codex-bridge-final-package-verify.log`），均為臨時簽章；解鎖後仍無有效程式碼簽署憑證。

## 已載入草稿的跨實例編輯（2026-11-04，驗證進行中）

各 AppModel 記錄自己最後觀察或保存的帳號／對話草稿；保存時在跨程序鎖內比對該版本，若另一實例已更新，先保留其完整文字與回覆目標，再寫入新的輸入。未修改的舊視窗在導航時不以過期快取覆蓋較新的磁碟值。送出交接與手動恢復副本也更新同一實例的已知版本，後續輸入沿既有保存序列執行。

`composer-loaded-concurrent-red.log` 重現兩個已載入實例交錯輸入時第一份內容遭覆蓋；`composer-loaded-concurrent-focused-v1.log` 與 `composer-loaded-concurrent-related-v1.log` 驗證修正，後者草稿儲存 32 methods、啟動復原／頻道 164 methods 通過，含競爭寫入、回覆目標、未修改快取、連續輸入、實際程序終止與既有送出復原。此驗證不涵蓋所有圖形 App 視窗與任意第三方舊版寫入情境。

最新完整串行回歸 `composer-loaded-concurrent-full-v1.log` exit 0：2,509 Swift Testing methods／269 suites；兩項需明確啟用的真實 Codex 整合測試 skipped。原生 Xcode Debug 與獨立 Debug 封裝及各自驗證通過（`composer-loaded-concurrent-native.log`、`composer-loaded-concurrent-native-verify.log`、`composer-loaded-concurrent-package.log`、`composer-loaded-concurrent-package-verify.log`），使用臨時簽章。

## 文字送出交接與中斷復原（2026-11-04，驗證進行中）

一般送出及頻道插隊在清除輸入前，先將帳號、對話、完整原稿、回覆目標、預定訊息 ID 與程序身分寫入待送紀錄；同一帳號與對話後續輸入不會被舊送出清除。程序結束後以最新持久對話核對相同訊息：已保存則移除待送紀錄，未保存則保留獨立草稿副本，現有新稿不受覆寫。程序仍存活、儲存讀取失敗或訊息內容不一致時保留待送紀錄；同一程序的工作結束後及視窗取得焦點時可再次核對。

`composer-send-recovery-focused-v1.log` 驗證程序存活、未送出及已保存訊息的復原；`composer-send-handoff-focused-v1.log` 驗證停止、帳號切換、刪除及送出準備時文字仍在磁碟，原本 disabled 的測試已啟用。`composer-send-concurrency-focused-v1.log` 驗證同程序另一 AppModel、取消後的新舊稿、頻道插隊及附件部分提交回滾。`composer-real-kill-related-v1.log` 另以獨立程序執行真正的 AppModel 送出，在訊息寫入前或後以 SIGKILL 強制終止，再由新 AppModel 重開；四種案例包含另一個 AppModel 在原程序仍存活時輸入新草稿，核對待送程序身分、回覆目標、持久訊息及新舊草稿。這是使用測試宿主而非完整圖形 App 的程序終止測試；圖形 App 端到端強制結束及已載入同一對話後跨實例同時編輯的所有衝突仍未完成驗收。

`composer-send-fence-focused-v1.log` 驗證晚到草稿／附件載入、取消時新回覆目標及頻道插隊。完整回歸 `composer-send-handoff-full-v3.log` exit 0，2,505 Swift Testing methods／269 suites；兩項需明確啟用的真實 Codex 整合測試 skipped。`composer-send-handoff-full-v1.log` 與 `-v2.log` 在補強期間主動中止，不算通過。原生 Xcode Debug 建置及獨立 Debug 封裝與各自驗證通過（`composer-send-handoff-native.log`、`composer-send-handoff-native-verify.log`、`composer-send-handoff-package.log`、`composer-send-handoff-package-verify.log`），使用臨時簽章；本機仍無有效程式碼簽署憑證。

## 載入期間輸入的草稿衝突（2026-11-04，驗證進行中）

尚未顯示原草稿便開始輸入時，首次保存會在同一把跨程序鎖及同一筆原子寫入中保留磁碟草稿、可能尚未保存的記憶體版本及新輸入；後續連續輸入不會逐字產生副本。保存失敗時保留待保護的記憶體版本，修復儲存並切回原帳號後重試。副本依帳號及對話分開，保留回覆目標；舊版草稿檔損壞不阻止查看新版副本。使用者可在聊天中查看、恢復或確認移除副本；恢復前會先把目前輸入另存，因此可在版本間切換。多個區塊在窄視窗中可捲動，副本有獨立識別，舊的移除操作無法刪除新的副本。

`composer-unloaded-conflict-red.log` 重現舊稿被覆寫；該測試已啟用並通過。`composer-unloaded-preservation-related-v7.log` 的儲存 28 methods、App／頻道 113 methods 通過，涵蓋連續輸入、回覆目標、兩個實例競爭、舊檔損壞、保存失敗後重試及恢復時保留未存輸入。`composer-preserved-ui-v5.log` 產生七語與短視窗畫面，已檢視法文及繁中多副本情境；其後僅更新捲動提示與增加測試。七語各 1,839 keys、零缺漏。無 filter `composer-unloaded-final-full-v1.log` exit 0：2,489 Swift Testing methods／268 suites；送出中強制結束重現及兩項 opt-in live Codex tests skipped。

當時一般送出與頻道插隊尚未接入待送文字交接；後續進度以上節為準。不同實例在已載入同一對話後同時編輯的所有衝突亦未完成驗收，不能據此宣稱可正式上線。

原生 Xcode Debug 與獨立 Debug 封裝及各自驗證通過（`composer-unloaded-final-native.log`、`composer-unloaded-final-native-verify.log`、`composer-unloaded-final-package.log`、`composer-unloaded-final-package-verify.log`）；均為臨時簽章，非正式 Release。

## 帳號分層與舊版草稿恢復（2026-11-04，驗證進行中）

App 現以帳號與對話保存文字及回覆草稿；切換帳號時立即清空舊畫面，隔離各帳號記憶體快取，等待先前保存後再恢復新帳號。儲存暫時失敗時保留該帳號未存內容，切回後重試。尚未顯示的空白狀態不會因導航而覆蓋已存草稿。新版儲存在 `composer-drafts-v2.json`，與舊版原檔分開；兩者均列入啟動安全檢查及額度掃描。未標記帳號的舊稿僅在使用者選擇後複製到目前帳號的獨立副本；編輯新稿不會覆蓋副本，恢復後仍保留至使用者確認移除。原舊檔不刪除，以免與仍在執行的舊版寫入競爭；若舊版更新內容，視窗重新取得焦點時會再次提示。副本移除後新檔只保留用於辨識的 SHA-256 摘要；介面提醒使用者舊版可能仍保有原稿。

`composer-account-isolation-red.log` 重現跨帳號顯示與覆蓋，相關測試已啟用並通過；`composer-account-fingerprint-related-v2.log` 的儲存 25 methods、啟動 106 methods 通過，含舊版並行寫入、兩帳號競爭認領、舊格式相容、儲存失敗與重試、額度及回覆目標。`composer-legacy-dismiss-red.log` 重現去重紀錄保留全文，已改存摘要並於相關測試通過。七語各 1,835 keys、零缺漏；`composer-legacy-ui-final-v2.log` 產生七語窄版及英語／繁中較寬版畫面，法文按鈕截斷已調整並檢視。`composer-account-separate-full-v1.log` 為修正摘要前主動中止，exit 130，不算通過；無 filter `composer-account-final-full-v1.log` exit 0，2,479 Swift Testing methods／268 suites，強制結束重現與兩項 opt-in live Codex tests skipped。該輪啟動後才加入下一段的載入競爭測試，因此未涵蓋它。

`composer-unloaded-conflict-red.log` 重現切換對話後、舊稿尚未載入時立即輸入會覆寫舊稿；後續修正與驗證以上節為準。當時一般送出與頻道插隊仍未接入待送交接；後續進度以上節為準，不得據此宣稱可正式上線。

加入上述待修測試後，`composer-account-final-related-v1.log` 的儲存 25 methods、啟動 107 methods 通過，兩項草稿遺失重現測試 skipped。原生 Xcode Debug 與獨立 Debug 封裝及各自驗證通過（`composer-account-final-native.log`、`composer-account-final-native-verify.log`、`composer-account-final-package.log`、`composer-account-final-package-verify.log`）；均使用臨時簽章，非正式 Release。

## 文字送出交接儲存層（2026-11-04，歷史進度）

草稿儲存層新增待送紀錄：在既有跨程序鎖內，比對目前草稿後原子保留文字、回覆目標、帳號、訊息及程序身分；一般保存保留待送紀錄。復原協調器先透過呼叫端判斷程序是否仍活著，再讀取最新持久訊息；訊息已存則移除紀錄，未存且草稿為空才恢復，已有新稿則保留衝突紀錄。未知或失敗的讀取不應被當成未送出；損壞或不一致的紀錄使讀寫失敗而非覆蓋。多個待送項彼此保留，紀錄依帳號篩選。

當時此儲存層尚未接入 App；目前帳號分層及舊稿介面已有後續進度，送出交接及衝突顯示仍未接入。`composer-send-journal-store-v3.log` 的 18 methods 通過，含跨實例競爭、讀取錯誤、新草稿競爭及持有鎖；`composer-send-journal-related-v1.log` 為較早儲存層版本，草稿 14 methods、App／頻道 144 methods 通過，含上述已知 skipped 測試。該版無 filter `composer-send-journal-full-v1.log` exit 0，強制結束重現及兩項 opt-in live Codex tests skipped；後續又增加帳號隔離儲存層，不能將此結果當成最後來源的完整驗證。

早期 `composer-account-isolation-red.log` 重現切換帳號後仍顯示舊帳號文字，且切回時顯示新帳號文字；後續修正與實際 App 整合以上節為準。`composer-account-scoped-store-v3.log` 的 21 methods 通過，`composer-account-scoped-startup-v2.log` 的 99 methods 通過（當時兩項待修案例跳過）。該版原生 Xcode Debug 和獨立 Debug 封裝及各自驗證通過（`composer-account-scoped-native.log`、`composer-account-scoped-native-verify.log`、`composer-account-scoped-package.log`、`composer-account-scoped-package-verify.log`）；均非正式 Release。

## 直接送出準備期間的停止（2026-11-04，驗證進行中）

一般直接送出在準備與初次保存期間納入可取消工作；按停止、刪除對話或切換帳號會取消準備，非附件送出同樣核對帳號與生命週期。停止發生在尚未持久化訊息之前、且輸入框仍空白時會恢復原稿；若使用者已輸入新草稿，原稿衝突的持久恢復尚待處理。`direct-preparation-stop-red.log` 重現停止後仍寫入訊息及呼叫模型；`direct-preparation-stop-green.log` 與 `direct-preparation-startup-suite.log` 驗證修正及停止／帳號切換／刪除案例，後者 97 methods 通過。這不解決送出過程中強制結束造成的文字草稿遺失。

無 filter `direct-preparation-full.log` exit 1：其他測試組通過，App 958 methods／105 suites 中一項 OCR 斷言失敗；繁體中文、320 點寬的畫面辨識將 EXACT 讀成 EXAT。不得將這一輪記為完整通過。

`direct-preparation-ocr-recheck.log` 相同 28 組畫面單獨重跑通過；這不改變完整回歸的失敗結果。`direct-preparation-startup-suite-v2.log` 包含帳號設定直接切換的額外案例，98 methods／1 suite 通過，其中強制結束重現測試跳過。

`direct-preparation-crash-red.log` 以暫停點確認初次持久訊息仍不存在時，原始文字已從草稿檔移除；強制結束可能遺失。重現測試保留為 disabled，待完成可跨程序復原的文字交接及新舊草稿衝突處理後啟用。

原生 Xcode Debug 與獨立 Debug 封裝及各自驗證通過（`direct-preparation-native.log`、`direct-preparation-native-verify-v2.log`、`direct-preparation-package.log`、`direct-preparation-package-verify.log`）；第一次原生驗證未加 `--xcode-debug`，因 Xcode Debug 的 sandbox 權限例外而失敗，補上正確模式後通過。這些產物均非正式 Release。解鎖後 `security find-identity -v -p codesigning` 仍顯示 0 valid identities。

## 附件草稿跨重啟恢復（2026-11-04，驗證進行中）

待傳附件以帳號、對話及暫存 token 在 SQLite 持久認領；清理過期暫存會保留已認領項。重開或切換回對話時重新驗證檔案內容，並以分段讀取限制驗證記憶體；損壞或無法恢復時保留認領，阻止使用者漏帶附件送出；無法讀取的附件會在草稿中標示並可移除，其餘有效附件保留。移除草稿附件須先完成持有關係的持久移除；刪除對話也查詢未載入的認領。其他對話的草稿查詢不等待正在進行的匯入；等待自身恢復及模型目錄期間若文字、附件、模型、帳號或對話已改變，不送出舊輸入。先前傳送仍待交接時允許新草稿持有相同檔案的獨立 token。

傳送前為附件記錄對話、訊息與程序身分；程序已退出時查詢最新持久對話，依訊息是否存在決定恢復待傳附件或接到已存訊息。程序啟動時間可取得時亦核對以區分 PID 重用，無法核對時採保守等待；同一程序的傳送工作結束後，可在 App 不重啟的情況下重新核對。頻道插隊的部分附件提交失敗，在回滾訊息前先原子保留已提交附件；中斷時仍依持久訊息決定去向。不同實例同時編輯同一對話、刪除對話與傳送交錯後的孤兒認領，以及送出時文字草稿在強制結束下的完整交接仍待處理，不能視為正式上線驗收完成。

`attachment-draft-restart-red.log` 重現重開附件遺失；`attachment-draft-process-identity-focused-v1.log`、`attachment-draft-partial-rollback-focused-v1.log`、`attachment-draft-independent-load-focused-v1.log` 與 `attachment-draft-concurrent-focused-v5.log` 分別驗證程序身分、部分提交回滾、跨對話等待及恢復期間重複匯入。中間版本 `attachment-draft-final-related-v1.log` 的跨對話匯入等待失敗已改用獨立讀取；`attachment-draft-concurrent-related-v1.log` 在繁體中文窄版畫面 OCR 將 EXACT 誤讀為 EXAT 而 exit 1，其他案例通過，截圖及 `attachment-draft-review-ocr-focused-v1.log` 的 28 組獨立重跑確認當次原文可見。`attachment-draft-invalid-removal-related-v1.log` 語音 12 methods／2 suites、附件／額度 63 methods／2 suites、管理／頻道／App 182 methods／3 suites 通過；其後僅為移除按鈕加入七語無障礙標籤。無 filter `attachment-draft-final-full-v1.log` 發現同步送出未等待恢復而主動中止，exit 130，不算通過；共同入口已修正並以 32 個管理組合及等待／取消測試驗證。`attachment-draft-final-full-v2.log` 的模型目錄競爭及 v3 的恢復期間新附件遭覆蓋均已重現與修正；兩次均主動中止 exit 130，不算通過。`attachment-draft-handoff-concurrent-related-v1.log` 通過附件／額度 65 methods／2 suites 及 App／頻道／代理人 217 methods／5 suites。無 filter `attachment-draft-final-full-v4.log` exit 0：2,451 Swift Testing methods／268 suites、135 XCTest／0 failures；兩項 opt-in live Codex tests skipped。原生與全新獨立 Debug 封裝及各自獨立驗證均通過（`attachment-draft-final-native-v1.log`、`attachment-draft-final-native-verify-v1.log`、`attachment-draft-final-package-v1.log`、`attachment-draft-final-package-verify-v1.log`）；均為 ad-hoc 簽章，非正式 Release。七語各 1,828 keys、零缺漏。

## 回覆草稿跨重啟恢復（2026-11-04，驗證進行中）

文字與回覆目標以同一草稿快照依序保存；舊文字草稿格式可讀取並於保存時遷移。切換對話時回覆目標依對話隔離；恢復時核對目標仍屬於該對話，已刪除的目標被清除，草稿文字保留。目標位於目前載入頁之前時保留預覽。附件草稿仍只存在執行中的記憶體；帳號切換、強制結束和不同實例同時編輯同一對話的所有情境未完成驗收。

`composer-reply-restart-red.log` 重現重開時回覆目標遺失；`composer-reply-restart-focused-v4.log` 草稿儲存 8 methods／1 suite、App 9 methods／1 suite 通過，涵蓋舊格式、空文字回覆、已刪除目標、較早訊息、未保存的可見訊息及保存失敗；兩個切換案例連續五輪通過。`composer-reply-unsaved-red.log` 與後續 v1／v2 的失敗在歷史頁載入尚未穩定時觸發，測試先等待載入完成後再驗證可見訊息，產品恢復流程也優先採用目前可見訊息。`composer-reply-restart-full-v1.log` 為加入上述修正而主動中止；v2 原有頻道測試仍按舊的純文字字典格式解碼而失敗，主動中止，兩者均 exit 130，不算通過。測試已改為核對完整新快照並保留原隔離斷言，`composer-reply-restart-focused-v5.log` 的儲存 8 methods／1 suite 與 App 10 methods／2 suites 通過。無 filter `composer-reply-restart-full-v3.log` exit 0：2,425 Swift Testing methods／268 suites、135 XCTest／0 failures；兩項 opt-in live Codex tests skipped。原生及全新獨立 Debug 封裝與各自獨立 verify 通過（`composer-reply-restart-native-v1.log`、`composer-reply-restart-native-verify-v1.log`、`composer-reply-restart-package-v1.log`、`composer-reply-restart-package-verify-v1.log`）；均為 ad-hoc 簽章，並非正式 Release。

## 文字草稿保存與錯誤提示（2026-11-04，驗證進行中）

草稿儲存每次在持久的協作式跨程序鎖內重新讀取，避免不同實例使用過時快取覆寫彼此；解碼、鎖定或寫入失敗不會被當作成功。鎖檔不得在實例持有時移除，這只協調遵守相同鎖定協定的實例。App 在保存失敗時顯示錯誤，修復後可透過繼續編輯重試；刪除對話的草稿清除與先前保存依序執行，避免較早保存復活已刪草稿。

`composer-draft-recovery-red.log` 重現跨實例覆寫、讀取錯誤後覆寫及寫入失敗後快取錯誤；`composer-draft-report-red.log` 重現保存失敗無提示。`composer-draft-report-focused-v1.log` 草稿／語音 19 methods／3 suites 與 App 3 methods／1 suite 通過，包含損壞後修復、真正的子程序持鎖及拒絕不安全檔案。其後僅新增測試的 `composer-draft-delete-queue-focused-v1.log` 驗證鎖住草稿檔時，刪除與後續另一對話保存依序完成。七語各 1,824 keys、零缺漏。無 filter `composer-draft-report-full-v1.log` exit 0：2,417 Swift Testing methods／268 suites、135 XCTest／0 failures；兩項 opt-in live Codex tests skipped。原生與全新獨立 Debug 封裝及各自獨立驗證通過（`composer-draft-report-native-v1.log`、`composer-draft-report-native-verify-v1.log`、`composer-draft-report-package-v1.log`、`composer-draft-report-package-verify-v1.log`），均為 ad-hoc 簽章；當時附件與回覆草稿僅存在記憶體中，回覆草稿的後續增量見上節；實際麥克風與系統語音辨識未驗收，不能據此宣稱正式上線就緒。

## 原生錄音路徑與辨識器作業隔離（2026-11-04，驗證進行中）

原生錄音每次使用不同暫存檔名。系統語音辨識的回呼、取消與 continuation 綁定個別作業；過期回呼或已取消的舊請求不能完成或取消新作業。`voice-recording-path-red.log` 重現 32 次產生同一路徑；`voice-speech-pre-cancelled-red.log` 重現已取消的請求中止正在執行的辨識。`voice-speech-session-focused-v3.log` 語音控制器／辨識器 12 methods／2 suites 與 App 2 methods／1 suite 通過，包含新舊回呼、取消、同步啟動失敗與草稿隔離；使用替身，不代表系統語音服務或麥克風實測。

原生與全新獨立 Debug 封裝及各自獨立 verify 通過（`voice-speech-session-native-v1.log`、`voice-speech-session-native-verify-v1.log`、`voice-speech-session-package-v1.log`、`voice-speech-session-package-verify-v1.log`），均為 ad-hoc 簽章。Mac 鎖屏時受保護附件無法可靠讀取，最後來源的完整相關回歸及無 filter 全套仍待解鎖後執行。

## 語音轉寫的過期回呼（2026-11-04，驗證進行中）

每次麥克風授權及轉寫作業以身分隔離；取消舊錄音後開始新轉寫時，舊作業晚到的取消、錯誤或結果不能改變新作業狀態或清除新錄音的追蹤。`voice-transcription-stale-red.log` 重現舊取消／錯誤使新轉寫退出並遺留新檔；`voice-transcription-stale-focused-v2.log` 語音控制器 7 methods／1 suite 與 App 2 methods／1 suite 通過，包含舊取消、錯誤及成功結果。原生及全新獨立 Debug 封裝與各自獨立 verify 通過（`voice-transcription-stale-native-v1.log`、`voice-transcription-stale-native-verify-v1.log`、`voice-transcription-stale-package-v1.log`、`voice-transcription-stale-package-verify-v1.log`）；均為 ad-hoc 簽章。Mac 仍鎖屏，最後來源的完整相關回歸及無 filter 全套尚待；語音測試使用 fixture，並非實際設備或真人驗收。

## 語音匯入的結果身分（2026-11-04，驗證進行中）

語音結果有獨立識別，匯入完成時只認領最初選取的結果；若使用者重新錄製、丟棄或切換帳號，舊匯入不會取走新結果、加入附件或文字，並嘗試清理自己的暫存。正常匯入在導航後仍回到原對話。錄音設備與轉寫器使用 fixture，這不是麥克風、語音辨識或真人驗收。

`voice-import-identity-focused-v1.log` 因閉包需明確 self 而編譯失敗，已修正；`voice-import-identity-focused-v4.log` 語音控制器 6 methods／1 suite、App 3 methods／1 suite 通過，含重新錄製、丟棄、帳號切換與導航。最後來源的原生及全新獨立 Debug 封裝與各自獨立 verify 通過（`voice-import-identity-native-v1.log`、`voice-import-identity-native-verify-v1.log`、`voice-import-identity-package-v1.log`、`voice-import-identity-package-verify-v1.log`），均為 ad-hoc 簽章。Mac 鎖屏時受保護附件無法可靠讀取，最後來源的完整相關回歸與無 filter 全套仍待解鎖後執行；未借用前批結果。

## 匯入附件期間的傳送與並行狀態（2026-11-04，驗證進行中）

匯入作業依對話計數；同一對話的匯入尚未完成時，送出按鈕、鍵盤送出及頻道插隊均等待，避免文字先送而漏掉附件。其他對話不被等待中的匯入阻擋；整體忙碌狀態直到所有匯入結束才解除。教學錄影匯入也納入計數，完成後才啟動其傳送。

`attachment-overlap-import-red.log` 重現重疊匯入提前解除忙碌，`attachment-import-send-red.log` 重現附件尚未完成時文字先被送出；`attachment-import-send-focused-v1.log` 八項匯入、帳號、導覽與獨立對話案例通過。`attachment-import-send-related-v1.log` 附件／額度 52 methods／2 suites、啟動復原／頻道／導覽 123 methods／4 suites 通過；七語各 1,823 keys、零缺漏。無 filter `attachment-import-send-full-v1.log` 執行期間鎖屏，受保護暫存檔發生 `EPERM`，主動中止 exit 130，不算通過；最後來源完整回歸待解鎖後重跑。原生與全新獨立 Debug 封裝及各自獨立 verify 通過（`attachment-import-send-native-v1.log`、`attachment-import-send-native-verify-v1.log`、`attachment-import-send-package-v1.log`、`attachment-import-send-package-verify-v1.log`）；均為 ad-hoc 簽章，非正式 Release。

## 帳號切換期間的附件匯入（2026-11-04，驗證進行中）

選檔、剪貼簿、語音與教學錄影在匯入開始時擷取帳號及版本；帳號切換後完成的舊匯入不加入目前草稿，並嘗試取消自己的暫存憑證。語音結果在此情況保留供使用者處理。此變更只涵蓋進行中的匯入，不宣稱已存草稿跨帳號或重啟的所有權已完成。

`attachment-import-account-red.log` 重現舊匯入跨帳號加入草稿；`attachment-import-account-focused-v1.log` 含帳號切換及五個既有導覽案例通過。`attachment-import-account-related-v1.log` 因繁體中文窄版畫面將 EXACT 辨識為 EXAT 而失敗；畫面測試在同一影像增加明確英文辨識備選，仍要求完整原文與其他原斷言，`attachment-import-account-ocr-focused-v1.log` 28 個畫面組合通過。`attachment-import-account-related-v2.log` 附件／額度 52 methods／2 suites、啟動復原／頻道／導覽 120 methods／4 suites 通過。無 filter `attachment-import-account-full-v1.log` exit 0：2,409 Swift Testing methods／268 suites、135 XCTest／0 failures；兩項 opt-in live Codex tests skipped。原生與全新獨立 Debug 封裝及各自獨立 verify 均通過（`attachment-import-account-native-v1.log`、`attachment-import-account-native-verify-v1.log`、`attachment-import-account-package-v1.log`、`attachment-import-account-package-verify-v1.log`）；為 ad-hoc 簽章，非正式 Release。

## 對話草稿的附件與回覆隔離（2026-11-04，驗證進行中）

切換對話時分別保存待傳附件、暫存憑證與回覆目標；選檔或其他匯入在切換後完成時仍回到原對話。刪除對話只清除該對話的待傳附件；直接傳送或頻道插隊在確認未保存後失敗時，將未送出的草稿還原至原對話。附件與回覆草稿目前僅存在執行中的記憶體，不宣稱跨重啟恢復；跨重啟 queued 狀態另待處理。

`attachment-conversation-draft-red.log` 重現跨對話共用附件與回覆，`attachment-conversation-navigation-red.log` 重現切換後失敗未還原草稿；`attachment-conversation-draft-focused-v3.log` 六項切換、匯入、刪除與恢復案例通過，`attachment-conversation-priority-focused-v1.log` 頻道插隊新增案例與既有 24 cases 通過。`attachment-conversation-draft-related-v1.log` 附件／額度 52 methods／2 suites，啟動復原／頻道／導覽 119 methods／4 suites 通過。

無 filter `attachment-conversation-draft-full-v1.log` 執行程序消失且缺少完成結果，不算通過。`attachment-conversation-draft-full-v2.log` exit 1：信箱連續卡片一個參數組合兩個斷言失敗，測試依陣列最後項選回覆，但同秒訊息以 UUID 決定順序；單獨重跑 48 cases 通過。測試改用卡片與回覆的入站 ID／publication ID 唯一關聯，保留其他斷言；`attachment-conversation-draft-mailbox-focused-v2.log` 兩個 methods／72 cases 及連續五輪 repeat 通過。無 filter `attachment-conversation-draft-full-v3.log` exit 1：繁體中文窄版深色審核畫面的 OCR 將 EXACT 誤辨為 EXAT，一項斷言失敗；原本 28 cases 在 `attachment-conversation-draft-image-recheck-v1.log` 單獨重跑通過，原斷言未放寬。無 filter `attachment-conversation-draft-full-v4.log` exit 0：2,408 Swift Testing methods／268 suites、135 XCTest／0 failures；兩項 opt-in live Codex tests skipped。原生及全新獨立 Debug 封裝與各自獨立 verify 通過（`attachment-conversation-draft-native-v1.log`、`attachment-conversation-draft-native-verify-v1.log`、`attachment-conversation-draft-package-v1.log`、`attachment-conversation-draft-package-verify-v1.log`），均為 ad-hoc 簽章，非正式 Release。

## 存活草稿的附件逾期保護（2026-11-03，驗證進行中）

附件暫存索引新增程序 PID；維護掃描遇到已逾期但所有者仍存活的 upload 時保留，所有者已結束後仍按原期限清理。無 PID 的舊索引沿用原期限；升級以 SQLite 寫入交易檢查並新增欄位。PID 重用或無權查詢會保守保留，可能延後清理；不保證未採此版本的舊程序或直接修改索引的程序遵循此保護，也不解決重啟後 queued 狀態的所有權。

`attachment-live-draft-expiry-red.log` 重現另一實例刪除仍由存活程序使用的草稿附件；`attachment-live-draft-expiry-focused-v2.log` 共 22 methods 通過，涵蓋舊索引升級、實際子程序存活與結束、舊記錄期限及既有跨程序鎖。`quota-send-partial-attachments-focused-v2.log` 涵蓋第二份附件在資料庫寫入前／後失敗時，兩份原始 bytes 與單一使用者訊息的恢復。`attachment-live-draft-expiry-related-v1.log` 附件／額度 52 methods／2 suites、啟動復原／頻道 107 methods／2 suites 通過。無 filter `attachment-live-draft-expiry-full-v1.log` 長時間無輸出，取樣 `attachment-live-draft-expiry-full-sample-v1.txt` 顯示既有測試卡在 Foundation `Process.waitUntilExit`，子程序已不在程序清單；主動中止 exit 130，不算通過。相關測試改為最多五秒輪詢 PID 確認消失，保留所有者存活／結束斷言；`attachment-live-draft-owner-exit-v1.log` 及連續五輪 repeat 通過。無 filter `attachment-live-draft-expiry-full-v2.log` exit 0：2,401 Swift Testing methods／268 suites、135 XCTest／0 failures；兩項 opt-in live Codex tests skipped。原生與全新獨立 Debug 封裝及各自獨立 verify 通過（`attachment-live-draft-expiry-native-v1.log`、`attachment-live-draft-expiry-native-verify-v1.log`、`attachment-live-draft-expiry-package-v1.log`、`attachment-live-draft-expiry-package-verify-v1.log`），均為 ad-hoc 簽章，非正式 Release。

## 額度預留與掃描的計費空窗（2026-11-03，驗證進行中）

失效預留在掃描期間持續計費，只有權威掃描結果與帳本一起提交時才清除；未提供掃描結果的 reconcile 不清除失效預留。重建已掃描記錄時保留已提交及失效預留兩者的最高版本。縮小既有記錄時，在提交前仍計入舊大小；內容識別不同時，兩份內容在提交前分別計費。這些限制適用遵守此帳本鎖的新呼叫端，不保證其他 store 或未採鎖程序的全域一致性。

`quota-scan-reservation-gap-red.log` 重現掃描前清除預留造成另一實例超額預留；`quota-scan-reservation-generation-red.log` 重現重建後版本倒退；`quota-shrinking-reservation-red.log` 重現縮小預留提前釋放容量。`quota-scan-reservation-gap-focused-v4.log` 額度 30 methods／1 suite 通過，含跨實例交錯、過期掃描拒絕、寫入前故障、兩種內容身分及原隔離轉移。`quota-scan-reservation-gap-app-v2.log` 不需讀取受保護附件的應用層相關 9 methods／1 suite 通過。最後來源的原生與全新獨立 Debug 封裝及各自獨立 verify 通過（`quota-scan-reservation-gap-native-v1.log`、`quota-scan-reservation-gap-native-verify-v1.log`、`quota-scan-reservation-gap-package-v1.log`、`quota-scan-reservation-gap-package-verify-v1.log`），均為 ad-hoc 簽章；解鎖後 `quota-scan-reservation-gap-related-v1.log` 附件／額度 49 methods／2 suites、啟動復原／頻道 106 methods／2 suites 通過；無 filter `quota-scan-reservation-gap-full-v1.log` exit 0：2,397 Swift Testing methods／268 suites、135 XCTest／0 failures，兩項 opt-in live Codex tests skipped。

## 傳送期間相同附件的新草稿（2026-11-03，驗證進行中）

已重現先前傳送因額度及附件引用失敗而等待恢復時，再把相同內容加入新草稿，恢復任務會誤消耗新草稿的暫存 token。傳送輸入現在擷取自己的暫存 token；正常提交、失敗回滾及延後復原均使用該快照，只有 token 一致時才移除目前草稿的索引。頻道插隊的人工傳送也在擷取輸入時固定 token。一般直接傳送在對話已存、附件索引單獨失敗時，也改走保留原訊息與重試引用的流程；該增量尚未執行測試。

`quota-send-shared-draft-red.log` 重現 token 被錯誤消耗；`quota-send-shared-draft-focused-v1.log` 新情境通過，但其他附件讀取案例因鎖屏取得 `EPERM` 而失敗，不能當成通過。`quota-send-shared-draft-investigate-v1.log` 再次確認受保護 blob 讀取的權限錯誤；`quota-send-shared-draft-build-v3.log` 最後來源的測試 target 編譯成功；索引寫入前及寫入後回條失敗的測試已加入；`quota-send-shared-draft-locked-v1.log` 中保存、引用與憑證的前置斷言未報錯，但模型重送與直接讀取 blob 失敗，後者明確為鎖屏 `EPERM`，此輪不算通過。`quota-send-shared-draft-locksafe-v1.log` 三個不需讀取受保護附件的案例通過，`quota-send-shared-draft-quota-v1.log` 額度 27 methods／1 suite 通過；原生及全新獨立 Debug 封裝與各自獨立 verify 均通過（`quota-send-shared-draft-native-v1.log`、`quota-send-shared-draft-native-verify-v1.log`、`quota-send-shared-draft-package-v1.log`、`quota-send-shared-draft-package-verify-v1.log`），均為 ad-hoc 簽章。其後額度增量已變更來源：解鎖後 `quota-scan-reservation-gap-attachment-v1.log` 的 7 methods 通過，含索引寫入前後及刪除舊訊息後讀取新草稿附件；最後來源的相關回歸、完整測試與 build 以上節為準。

## 額度回復期間的附件引用失敗（2026-11-03，驗證進行中）

對話已存、quota 回條持續失敗且附件引用也無法寫入時，背景恢復會持續嘗試建立引用；直到引用及失敗狀態均保存完成才允許使用者重試。若暫存提交失敗但補建引用成功，會嘗試清理未消耗的暫存憑證，已消耗則清理為無操作。這不解決跨程序／重啟期間 queued 的所有權判定，也不保證儲存長期不可用或暫存逾期時檔案永久保留。

`quota-send-attachment-recovery-red.log` 重現引用尚未建立卻開放重試；`quota-send-attachment-recovery-focused-v1.log` 新測試在狀態保存完成與背景任務退場之間立刻重試而失敗，調整測試等待可重試後，`quota-send-attachment-recovery-focused-v3.log` 的 5 methods 通過，包含故障解除後原始 bytes 和單次模型呼叫，以及暫存憑證清理。`quota-send-attachment-recovery-related-v1.log` 附件／額度 46 methods／2 suites、啟動復原／頻道 104 methods／2 suites 通過；無 filter `quota-send-attachment-recovery-full-v1.log` exit 0：2,392 Swift Testing methods／268 suites、135 XCTest／0 failures，兩項 opt-in live Codex tests skipped。原生及全新獨立 Debug 封裝與各自獨立 verify 通過（`quota-send-attachment-recovery-native-v1.log`、`quota-send-attachment-recovery-native-verify-v1.log`、`quota-send-attachment-recovery-package-v1.log`、`quota-send-attachment-recovery-package-verify-v1.log`）；均為 ad-hoc 簽章，非正式 Release。

## 持續額度提交失敗後的直接傳送（2026-11-03，驗證進行中）

直接傳送的對話已落盤，但額度回條及重播均失敗時，保留預留與已存訊息，將畫面中的回覆標為失敗；附件引用也會接到已存的使用者訊息。背景等待額度恢復後再保存失敗狀態，使用者可自行重試，並不自動呼叫模型。恢復期間暫緩新傳送、重試及刪除訊息；其他對話變更會更新待保存內容。刪除對話或切換帳號會撤銷舊保存任務，避免覆寫後續操作。帳號切換或程式結束發生在失敗狀態保存之前時，磁碟仍可能保留 queued，跨切換／重啟復原尚未完成；附件引用寫入失敗的後續增量與限制以上節為準。

`quota-send-pending-red.log` 重現已存回覆停在 queued 且無法重試；`quota-send-pending-focused-v3.log` 因測試編譯期間再次修改來源而使用舊刪除程式碼，保留其失敗紀錄。重新建置後 `quota-send-pending-focused-v4.log` 的三項文字、附件與帳號切換案例通過，含新草稿、提早重試、訊息刪除及重新命名交錯。七語各 1,822 keys、零缺漏；`quota-send-pending-related-v1.log` 額度 27 methods／1 suite 及啟動復原、頻道 102 methods／2 suites 通過。無 filter `quota-send-pending-full-v1.log` 執行期間鎖屏，受保護暫存檔發生 `EPERM`，主動中止 exit 130，不算通過；解鎖後無 filter `quota-send-pending-full-v2.log` exit 0：2,390 Swift Testing methods／268 suites、135 XCTest／0 failures；兩項 opt-in live Codex tests skipped。原生及全新獨立 Debug 封裝與各自獨立驗證均通過（`quota-send-pending-native-v1.log`、`quota-send-pending-native-verify-v1.log`、`quota-send-pending-package-v1.log`、`quota-send-pending-package-verify-v1.log`）；均為 ad-hoc 簽章，並非正式 Release。

## 直接傳送的額度回條重播（2026-11-03，驗證進行中）

直接傳送在對話確實寫入後，若第一次額度提交回條失敗，但使用原 token 的冪等重播已成功，現在繼續建立附件引用與執行模型，而不是留下永遠排隊的空白回覆。只有儲存操作已正常返回且提交重播確認成功才採用這個結果；儲存操作自身失敗或重播仍失敗仍拋錯，後者保留預留。這項恢復只套用一般直接傳送的初次保存，頻道接收及其他寫入維持既有契約。

`quota-send-replay-red.log` 真正重現模型未執行與空白 queued 回覆。`quota-send-replay-focused-v2.log`／v3 的附件測試 fixture 錯把可呼叫工具的 provider 當一般文字 provider，已修正 descriptor 並保留原紀錄；v4 的文字、附件、持續失敗及 rename 前重播 4 項通過。`quota-send-replay-related-v1.log` 的 quota 27 methods／1 suite 與 App／頻道 99 methods／2 suites 通過；另確認操作自身失敗不會誤報成功。

無 filter `quota-send-replay-full-v1.log` exit 1，群組優先權測試兩個 review cases 共四 issues；相同 source 單獨重跑通過，但連續重跑第三次再次失敗。其等待工具在 predicate 曾成立後立即重做一次非原子的 predicate，瞬間狀態可能改變；測試工具改為在首次觀察成立時返回，保留原八秒時限、產品流程及後續斷言。`quota-send-group-recheck-v2.log` 及連續八輪 `quota-send-group-stable-*.log` 均通過，不能僅靠這些推定已消除所有原因。重新編譯後無 filter `quota-send-replay-full-v2.log` exit 0：2,387 Swift Testing methods／268 suites、135 XCTest／0 failures，兩項 opt-in live Codex tests skipped，原群組案例四種組合在全套通過。原生與獨立 Debug build 及各自獨立 verify 通過（`quota-send-replay-native-v1.log`、`quota-send-replay-native-verify-v1.log`、`quota-send-replay-package-v1.log`、`quota-send-replay-package-verify-v1.log`），為 ad-hoc 簽章，非正式發行。

## 額度滿載時重用隔離附件（2026-11-03，驗證進行中）

當附件 lifecycle 會驗證並重用相同 digest 的隔離副本，額度帳本可預留從隔離記錄轉到活躍記錄；預留落盤期間保留原記錄，並阻止其他實例修改兩端，提交時原子轉移，釋放則保留原記錄。附件內部容量檢查也不再把已索引的隔離副本重複計算；實際重用前仍須驗證檔案。這只適用已記帳、相同 SHA-256 與大小的附件轉移，其他 store 和生命週期轉換的限制不變。

`quota-full-restage-red.log` 重現 256 MiB 滿載時原有附件遭拒；`quota-local-restage-red.log` 重現 lifecycle 容量檢查重複計費。`quota-full-restage-focused-v1.log` 有一個先前測試預期隔離帳目直到掃描才移除而失敗，已改為檢查新原子轉移後的實際狀態；`quota-full-restage-focused-v3.log` 的 53 methods／3 suites 通過，含雙實例衝突、釋放、預留／提交前後故障、重開重播與實際 lifecycle 容量。產品來源的無 filter `quota-transfer-full-v1.log` exit 0：2,381 Swift Testing methods／268 suites、135 XCTest／0 failures，兩項 opt-in live Codex tests skipped。其後只新增的滿載隔離檔損壞測試與轉移回歸在 `quota-transfer-corruption-focused-v1.log` 通過，確認拒絕重用時保留原檔並繼續計額；`quota-transfer-dead-owner-focused-v1.log` 以真實子程序 PID 模擬持有者結束，驗證檔案移動前後掃描都保留正確計額。原生與獨立 Debug build 及各自獨立 verify 通過（`quota-transfer-native-v1.log`、`quota-transfer-native-verify-v1.log`、`quota-transfer-package-v1.log`、`quota-transfer-package-verify-v1.log`），使用 ad-hoc 簽章，非正式發行。

## 附件重用、大小上限與頻道額度（2026-11-03，驗證進行中）

同一 digest 的隔離附件重新暫存時，lifecycle 在目錄鎖內核對檔案內容與身分，再重用單一副本；兩份歷史副本均符合時可合併，損壞、符號連結、硬連結、FIFO 及目錄均拒絕且保留原資料。寫入成功後排程重掃，修正可能殘留的舊隔離記帳。`quota-restage-duplicate-red.log` 與 `quota-restage-existing-red.log` 重現重複副本，`quota-restage-corruption-red.log` 重現未驗證隔離檔；`quota-restage-reuse-focused-v3.log` 涵蓋這些情境與額度回歸並通過。當時額度接近上限時仍可能雙倍預留而被拒，後續轉移增量以上節為準。

live 帳本將狀態記錄維持 8 MiB，附件 blob 使用至多 200 MiB，所有記錄仍受 256 MiB 總額限制；實際選檔另外維持一般附件 25 MiB／影片 200 MiB 的格式限制。`quota-attachment-size-red.log` 重現 9 MiB 文件和 26 MiB 影片錯誤拒絕，`quota-attachment-size-focused-v2.log` 驗證較大檔案、200 MiB 帳本邊界、總額、重開及 MIME 偽裝防護。較大選檔目前以有界記憶體快照擷取，尚未完成串流擷取及高併發資源驗收。

頻道下載與手動選檔改在安裝前預留 `channel-attachment-blob`，採用相同的 captured bytes，仍維持頻道 25 MiB 限制。`quota-channel-attachment-red.log` 重現兩條路徑可繞過損壞帳本；`quota-channel-attachment-focused-v1.log` 共 36 methods／2 suites 通過，包含兩條路徑、來源替換與頻道上限。`quota-channel-connectors-focused-v1.log` 另有 3 個模擬 Slack／Discord connector 測試通過，不代表真實外部服務驗收。

解鎖後以本批來源重跑無 filter `quota-channel-full-v1.log` exit 0：2,376 Swift Testing methods／268 suites、135 XCTest／0 failures，兩項 opt-in live Codex tests skipped；前次鎖屏的 UI 斷言及受保護檔案 `EPERM` 歷史保留。原生與獨立 Debug build 及各自獨立 verify 通過（`quota-channel-native-v1.log`、`quota-channel-native-verify-v1.log`、`quota-channel-package-v1.log`、`quota-channel-package-verify-v1.log`），為 ad-hoc 簽章。附件 lifecycle 與其他 store 的剩餘跨程序／跨 store 限制，以及正式 Release、公證、真人及外部服務驗收仍未完成。

## 附件掃描協調（2026-11-03，驗證進行中）

配額掃描取得附件 lifecycle 的跨實例目錄鎖，持有至完整 inventory 與帳本提交結束；取消或失敗時釋放，鎖逾時會排程重試。寫入預留與掃描 fence 仍各自生效。`quota-attachment-scan-lock-red.log` 重現掃描暫停時另一 lifecycle 已完成隔離；`quota-attachment-scan-lock-focused-v2.log` 共 37 methods／3 suites 通過，包含正常及取消掃描時另一實例等待與恢復、既有新寫入 fence，以及本批附件額度案例。

當時掃描結束後的附件隔離／還原／刪除仍不會原子更新帳本；後續同 digest 重用增量與剩餘限制以上節為準。其他 store 和未遵守鎖的程序也不受這把鎖保護。這只修掃描執行期間的交錯，不能稱全域 quota 競態已完成。當時來源的原生與獨立 Debug build 及各自 verify 均通過（`quota-scan-lock-native*.log`、`quota-scan-lock-package*.log`），為 ad-hoc 簽章；後續增量不能借用此 build 驗收。

## 選檔附件額度（2026-11-03，驗證進行中）

使用者選取的附件改以 no-follow／nonblocking descriptor 擷取有界 bytes，前後核對身分、大小及修改時間，在預留對應 digest 與大小之後才安裝同一份 bytes；保留原檔名及既有 MIME 推定。`quota-selected-attachment-red.log` 重現損壞帳本仍可寫入且無額度記錄；`quota-selected-attachment-focused-v3.log` 共 34 methods／3 suites 通過，包含預留後替換來源、符號連結／FIFO／超限拒絕、當時的 8 MiB 邊界，以及 blob 落盤而上傳索引失敗時仍記帳。當時 AppModel 附件單筆上限是 8 MiB，低於 `AttachmentLimits` 的 25／200 MiB 類型上限；後續調整以上節為準。

當時來源的原生與獨立 Debug build 及各自 verify 均通過（`quota-source-snapshot-native*.log`、`quota-source-snapshot-package*.log`），為 ad-hoc 簽章；後續掃描鎖增量以上節為準。鎖屏狀態下，最後來源的無 filter 全套尚待。附件 lifecycle 轉換與額度的剩餘限制以上節為準。真實服務、真人／最低 macOS、Release／公證與全功能上線驗收亦未完成。

## 剪貼簿與 peer 圖片額度（2026-11-03，驗證進行中）

peer 圖片複製至聊天附件 store 前，以原 bytes 與 digest 預留 `attachment-blob`；剪貼簿附件亦先以擷取 bytes 預留額度，不再先寫一份多餘暫存檔。這些已接入的 blob 寫入若操作開始後拋錯，保守提交或保留預留並排程掃描核實，避免檔案已寫入但額度被釋放；掃描可移除實際沒有寫入的暫時記帳。此策略亦套用其他已經以 `attachment-blob`／`agent-image-blob` 預留的寫入；當時 file URL 附件與 lifecycle 移動仍是缺口，選檔增量以上節為準。

`quota-peer-projection-red.log` 在真實 peer 圖集重現兩個實體檔無額度記錄，另有鎖屏期間的 `EPERM`；單獨驗證預掃描邊界的 `quota-peer-projection-v2.log` 通過，既有完整 persistence cases 未移除。`quota-partial-blob-red.log` 重現操作拋錯失去記帳；`quota-partial-projection-focused-v4.log` 的實際 lifecycle 在索引寫入後故障、額度 commit 故障重試、預留失敗不執行，以及 peer 投影共 5 methods 通過。`quota-clipboard-stage-red.log` 是新測試編譯失敗，`quota-clipboard-stage-red-v2.log` 重現損壞帳本仍可暫存；`quota-blob-final-focused-v1.log` 共 29 methods／3 suites 通過，早於移除剪貼簿暫存檔。系統仍回報鎖屏；`quota-partial-projection-focused-v1.log` 在代理圖片受保護 blob 讀取 `EPERM`，其餘相關新案例通過。最後來源的完整回歸、build 及獨立 verify 尚待；鎖屏造成的失敗不可當成通過。

## 配額跨實例協調與傳送失敗復原（2026-11-03）

新版帳本透過持久目錄鎖協調合作的不同實例，每次變更先讀取最新狀態；掃描前取得包含目錄身分與帳本版本的 fence，拒絕仍有預留或掃描期間已變動的結果。仍存活程序持有的預留不因逾時而被其他實例刪除；帳本與鎖檔拒絕不安全的符號連結、硬連結及非一般檔案。應用層在帳本不可用時拒絕受額度管理的寫入，修復後可重新開啟；已完成操作的 quota commit 失敗會保留預留並排程重試。直接傳送的初始儲存若失敗，重新讀取持久內容，僅在確認訊息未儲存時撤回畫面並還原草稿，避免將已儲存但回條失敗的訊息重複傳送。

掃描的 conversation UUID 已統一與寫入相同的大小寫，正常與隔離目錄中的附件／代理圖片實體副本分別計額。真實紅燈與回歸紀錄在 `.build/validation/quota-cross-instance-red.log`、`quota-scan-fence-red.log`、`quota-scan-generation-red.log`、`quota-live-owner-red.log`、`quota-ledger-path-red.log`、`quota-authority-red.log`、`quota-direct-draft-red.log`、`quota-conversation-identity-red.log`、`quota-quarantine-copies-red.log`。`quota-identity-focused-v1.log` 有一個測試直接比較 SQLite 往返後不同精度時間戳的失敗，已改為比較 ID、內容與送達狀態；最終 focused v2 的 53 methods／3 suites 通過。`quota-coordination-full-v1.log` 因發現 conversation UUID 錯誤而主動中止 exit 130；修正後無 filter full v2 exit 0：2,348 Swift Testing methods／268 suites、135 XCTest／0 failures，兩項 opt-in live Codex tests skipped。原生與 standalone Debug 建置及各自獨立 verify 通過，為 ad-hoc 簽章，不是正式發行。

其後使用者選取的代理圖片改為先透過 no-follow descriptor 擷取與驗證一份有界 bytes，依該份內容的 digest 和大小預留額度，再安裝同一份 bytes；重複內容沿用同一記錄。`quota-selected-image-red.log` 重現損壞帳本仍可寫入且無帳本記錄，`quota-selected-image-focused-v1.log` 32 methods／2 suites 通過；`quota-selected-image-limit-v1.log`／v2 因 fixture 產生相同圖片而失敗，改用不同尺寸後 `quota-selected-image-limit-v3.log` 證實滿額拒絕、原 blob 不變。圖片增量的原生與獨立 Debug 建置及各自 verify 通過，仍是 ad-hoc 簽章。圖片增量的無 filter `quota-selected-image-full-v1.log` 有群組側欄 UI 斷言失敗，並在大量暫存檔 `EPERM` 後主動中止 exit 130；同時系統回報 `CGSSessionScreenIsLocked=Yes`，原因尚待解鎖重跑確認，未關閉檔案保護或變更原測試。此輪不算通過；前述 full v2 早於圖片增量，不能作為本次全套證明。

此協調僅適用遵守鎖的新帳本呼叫端；其他 app stores 尚未全面跨程序協調。當時一般附件暫存及部分圖片跨儲存投影仍未納入全域額度預留，後續增量與尚存限制以上方各節為準；外部服務、真人／最低 macOS 與 Release／公證仍待，不宣稱正式上線完成。

## 配額帳本失敗復原（2026-11-03）

寫入 atomic rename 前失敗時，reserve／commit／release／remove／reconcile 回復同一執行中帳本的完整狀態與版本；rename 後的失敗保留已落盤狀態。應用層在重整成功後才更新版本快取，並在寫入前讀取帳本最新版本；版本耗盡明確拒絕。底層操作已正常返回但 quota commit 失敗時，先冪等重試一次，仍失敗則保留預留額度供重整，不把已寫入內容當成免費空間。操作自身在拋錯前的部分副作用仍依各呼叫端復原；當時帳本尚未使用跨程序共同鎖，其後增量與邊界以上節為準。

五種 rename 前失敗與重試有 18 個原始紅燈；另重現失敗重整污染版本、已持久重整的回條錯誤，以及已寫入資料在 quota commit 失敗後失去預留。相關回歸最後通過 78 methods／6 suites；先前 12 個頻道測試因原斷言依賴未提交的兩次虛假版本遞增而失敗，保留紀錄並按實際持久化次數修正後原範圍重跑通過。無 filter 串行 full v2 exit 0：2,328 Swift Testing methods／268 suites、135 XCTest／0 failures，兩項 opt-in live Codex tests skipped。原生與 standalone Debug 建置及各自獨立 verify 通過，使用 ad-hoc 簽章，不是正式發行。記錄在 `.build/validation/quota-*.log`，未稱整體 parity 或正式上線完成。

## 附件跨程序協調（2026-11-03）

共用同一附件目錄與索引的新版 lifecycle，以持久的目錄鎖協調所有檔案／索引操作；本實例佇列先序列化，鎖等待在背景執行並預設 30 秒逾時。符號連結、硬連結、目錄與 FIFO 鎖檔拒絕，正常釋放、程序被終止及逾時後恢復已有測試。鎖為 advisory：不支援鎖檔被移除／替換、未採鎖的舊版或直接修改儲存。跨實例紅燈重現登記前清理造成資料遺失；最後 focused v3 與 related 通過 74 methods／7 suites。無 filter 串行全套 exit 0：2,322 Swift Testing methods／268 suites、135 XCTest／0 failures，兩項 opt-in live Codex tests skipped。原生與 standalone Debug 建置及各自獨立 verify 通過；使用 ad-hoc 簽章，不是正式發行。記錄在 `.build/validation/attachment-cross-instance-*.log`。外部服務、真人／最低 macOS 與 Release／公證仍待驗證，整體 parity 維持 partial。

## 附件復原與共用草稿（2026-11-03）

未過期的 staged upload 現在參與 reachability，避免復原或垃圾收集把草稿檔案當成無主檔案。取消／過期其中一筆時也檢查其他 upload 與訊息引用；同一 lifecycle 的檔案／索引操作序列化，代理圖片投影改走同一協調器。當時跨程序或獨立 lifecycle 實例仍無共同鎖；其後的增量與邊界以上節為準。

兩個真實紅燈分別重現草稿被清除及中斷後取消一筆使另一筆暫時無法讀取；最後相關測試 39 methods／6 suites 通過。無 filter 串行 full v4 exit 0：2,319 Swift Testing methods／268 suites、135 XCTest／0 failures，兩個 opt-in live Codex tests skipped。full v3 exit 1 的 AVIF 畫面像素差異與 HST／HAST 測試失敗保留；AVIF 原案例單獨及 full v4 通過，日期測試調整為接受兩個系統時區縮寫，仍檢查確切日期與時間。隔離原生 Debug 建置與全新 standalone Debug 封裝及各自獨立 verify 通過（含四個 executable、資源、entitlements、deep strict codesign）；ad-hoc 建置不是正式簽章。日誌在 `.build/validation/filicon-attachment-*.log`、`filicon-full-failures-recheck.log`、`attachment-native-*.log` 和 `attachment-package*.log`。live 服務、真人／最低 macOS 及 Release／公證未驗證，整體 parity 仍 partial。

## 靜態 WebP 輸入（2026-10-12，本批必要 gates 通過）

基線 `e1707b7`，擴充手動 mailbox／群組、foreground direct publication／單一 peer 與當次 admitted channel 的有界圖片；WebP 在 provider wire／CAS／核准／外部首張回覆保留原始 bytes，拒絕動畫、損壞與超限 container／frame。真正 Slack／Discord 下載分類漏點亦已紅燈重現並修正，不信副檔名或遠端 MIME。最後 focused v2 的 57 methods／10 suites／425 cases、七語各 1,821 keys／0 missing、同一產品 source 的兩種隔離 Debug build／獨立 verify 通過；fresh 無 filter full v1 terminal exit 0：2,311 Swift Testing methods／268 suites＋135 XCTest／0 failures（各 17 runners；App 867／105、1,012.309 秒）。兩項 opt-in live skipped，原完整測試範圍與真正紅燈歷史保留；七語 peer 說明及兩張明暗／寬窄核准畫面已目視。最後 source hashes／diff check 通過，隨本批本機提交，未 push；完整證據見 [靜態 WebP 輸入驗收](Static-WebP-input-validation.md)。不借本批成功稱其他格式／host／真人／外部服務／Release／公證完成，48 分類及整體 partial 保留；未 launch／重啟使用者 App 或 Xcode／改真實資料。

## 單幀 GIF 輸入（2026-10-11，本批必要 gates 通過）

基線 `3c69fd6` 後補當次 admitted GIF 的 owner own-DM、單一 peer 委派與 fresh human review 外部回覆，並補 foreground direct 的 publication／委派 allowlist、選檔器及七語提示。只接受單幀，Gemini 推論暫時轉 PNG，原圖／CAS／核准／外部送件不轉換。focused v2 抓到 ImageIO 對超寬／超高 logical screen 的較小 frame 回報，已補原始 header 邊界；最後 focused v4 共 33 methods／296 cases、七語各 1,819 keys／0 missing、兩種同一產品 source Debug build／獨立 verify 通過。最後 v4 source 的 fresh 無 filter full v3 terminal exit 0：2,303 Swift Testing methods／268 suites＋135 XCTest／0 failures（各 17 runners；App 864／105、1,077.679 秒），兩項 opt-in live skipped。原 Mailbox suite、28 個長全文核准畫面 cases 與先前失敗 suites 保留並通過，最後 source hashes／diff check 通過，隨本批本機提交，未 push。保留 full v1 exit 1 及 full v2 明確鎖定／protected EPERM 後主動中止 exit 130 的歷史，不降低保護／斷言、不重啟使用者 App／Xcode、不改真實資料。詳細原版依據、供應商差異、scope 與全部 logs 見 [單幀 GIF 輸入驗收](Static-GIF-input-validation.md)。48 分類與整體 partial 不變；其他格式／host／真人／外部服務／Release／公證仍保留。

## 當次頻道圖片的外部回覆（2026-10-11，本批必要 gates 通過）

接續 `a7d9378`，只補當次 native admitted PNG／JPEG 取得 fresh 圖片／目的地／全文人類核准後的外部 channel queue。首張才傳送，其餘明示不送；typed image ID 歷史不取得讀取／轉寄能力。最後 focused v5 重編譯、11 methods／95 cases（新十 methods／67 cases及既有 peer UI 28 cases）通過；最後 source 的無 filter full v3 terminal exit 0：2,298 Swift Testing methods／268 suites＋135 XCTest／0 failures（各 17 runners；App 861／105、1,256.634 秒），包含原完整 related 範圍；兩項 opt-in live skipped。相關 112 張七語 native 核准 PNG、同一產品 source 的隔離 arm64 native／全新 standalone Debug build 及各自獨立 verify、七語各 1,817 keys／0 missing、最後 source hashes／diff check 已通過，隨本批本機提交，未 push。full v1 exit 1 的 16 issues 與 full v2 四個 UI deadline issues 後主動中止 exit 130 的歷史保留；只修送件 fixture 時鐘及 UI case 邊界，不放寬原斷言／時限／畫面覆蓋。詳細證據見 [頻道圖片對外回覆驗收](Channel-image-publication-validation.md)。其他 host／格式、private context sharing、真人／外部帳號／Release／公證仍待，整體 partial 不變；不 launch／重啟 App 或 Xcode／改真實資料。

## 頻道圖片委派單一成員（2026-10-10，本批必要 gates 通過）

接續 `5edeee9`，補當次 native capture 的 peer image directory 與獨立人類預覽核准，並修 direct transcript 漏圖片預覽及窄版標題省略；沒有從保存歷史或 remote locator 建立新許可。解鎖後最後 focused v8 六 methods／30 cases、七語 × 明暗 × 兩寬度的 28 張真正聊天畫面、related v2 共 149 methods／8 suites，以及重新建置無 filter full v2 的 2,288 Swift Testing methods／268 suites＋135 XCTest／0 failures 全數通過；兩項 opt-in live skipped。同一產品 source 的隔離 native Debug v3／全新 standalone Debug v2 與各自獨立 verify、七語各 1,817 keys／0 missing、最後 source hashes／diff check 亦通過，隨本批提交，未 push。鎖定 store 拒讀、色彩管理、transient layout 與 full v1 中止後修正低解析 OCR 的歷史均保留，沒有削弱保護或斷言。精確日誌見 [頻道圖片委派驗收](Channel-image-peer-validation.md)。整體 partial 不變，不啟動或重啟 App／Xcode、不改真實資料；下節為前一批已提交證據。

## Incoming 頻道圖片（2026-10-10，本批必要 gates 通過）

基線 `f3a050b` 後補當次 PNG／JPEG 的原生 admission／bounded capture／model capability check、原 owner own-DM 推論、正常 CAS／quota／reference 保存與預覽。後續文字或 question／secret callback 不重播舊圖片，也不取得圖片轉寄／對外送件權限。真實 listener 紅燈與 JSON 重建順序問題已重現、修正；先前完整 v1 的 peer image fixture 就緒競爭及原失敗日誌亦保留。最後相關 v5 共 90 methods／9 suites 通過；重新建置、無 filter 串行 full v2 terminal exit 0：2,282 Swift Testing methods／268 suites＋135 XCTest／0 failures（各 17 bundles；App 848／105、553.534 秒）。兩項 opt-in live skipped，不算外部服務成功。同一最後產品 source 的隔離 arm64 native Debug build／獨立 verify、全新 standalone Debug package／獨立 verify、七語各 1,817 keys／0 missing 與 diff check 均通過，精確日誌／失敗歷史／邊界見 [Channel-inbound-image-validation.md](Channel-inbound-image-validation.md)。僅關閉本批有界 incoming 圖片入口缺口；48 分類與整體 partial 不變，不借前批成功稱全部 parity。未 push／launch／重啟 App／Xcode／改真實資料，隨本批提交；下列為先前已提交增量紀錄。

## Mailbox 模型反應 App 接線（2026-10-10，本批必要 gates 通過）

本批原生 destination／canonical commit／admitted history 隔離與回歸過程見 [Mailbox-reaction-validation.md](Mailbox-reaction-validation.md)。最後相關回歸為核心 52 methods／3 suites、App／routine 56 methods／2 suites 通過，保留先前真正隱私與投影紅燈及其修正紀錄。解鎖後完整無 filter 串行回歸 exit 0：2,271 Swift Testing methods／267 suites、135 XCTest、零失敗，兩項 opt-in live skipped；原生與獨立封裝 Debug build／verify、七語言每語 1,817 keys 零缺漏、diff check 通過。使用者本次明確要求 commit 後 push，僅本次取代原不 push 限制。全產品 parity 仍未完成，外部帳號、其他 host 與 runtime 差異不因本批關閉；未 launch／重啟使用者 App 或 Xcode、未改真實資料。

## Routine own-DM manual 模型反應驗收（2026-10-09，隨本批提交）

010d092 後補 routine manual／scheduled × Stop、binding edit-and-restore、private persona edit-and-restore、reasoning edit-and-restore 共八 cases。provider gate 允許測試刻意忽略 cancellation，再以原 canonical shortAddress 真正呼叫 reaction executor；最後比對完整原人類 target 未改動、所有保存聊天無反應、running 已清理。focused v5 exit 0（32 methods／1 suite，6.434 秒）；其後新增每案真實 reactionAttempts 恰好一次，排除 provider 根本没呼叫工具的假綠。fresh focused v6 重編譯、terminal exit 0（32 methods／1 suite，6.314 秒），八 cases 與既有整個 routine suite 通過。本批只改 tests／文件，沒有產品 source／新的全套與封裝聲稱；account／hide／definition／target mutation／quota 與其他 host 尚待，不宣稱全部 parity。未 push／重啟 App／Xcode／改真實資料。

cedb05d 後新增 scheduled 正案：由已核准 routine 的真正 nextRunAt 觸發 App schedule tick，不呼叫 private executor 或捏造 run；完整原 target 保存比對與 native 作者沿用 manual 案，另外核對 .manual／.schedule 真實 trigger。fresh focused v4 terminal exit 0，RoutineDirectSessionTests 31 methods／1 suite（5.235 秒），reaction 方法的 manual／scheduled 兩 cases 通過。本增量只改 tests／文件，產品 source 未變；沒有新 full／封裝聲稱，Stop／ABA／quota／其他 host 的独立驗收仍待。依持續目標本輪只本機 commit，不再 push。

focused v2 terminal exit 1、1 issue：初始測試匯入未配置 shortAddress，而正式 admission 配置 t0u，完整 target 比對因此失敗；reaction tool 成功與 reaction 保存均已發生。fixture 僅在 reacts 正案預先以既有 DirectMessageAddressing.assignMissing 配置 canonical history，沒有忽略 target 欄位或放寬完整比對。fresh focused v3 重編譯、terminal exit 0，整個 RoutineDirectSessionTests 31 methods／1 suite（4.942 秒）通過，manual reaction 新案通過（0.066 秒）。本批只有 tests／文件、產品 source 不變；未宣稱新全套／封裝 gates。scheduled／各 ABA 與其他 host 仍待，不把這一案當全部 routine parity。使用者本次明確要求 commit 後 push，取代原本不 push 的限制；未重啟 App／Xcode、未改真實資料。

基線 c5b294f，先新增真正 reviewed routine manual admission 的 InteractiveToolProvider reaction call：原 canonical 人類 short address、原 binding native 作者、完整原 target 與保存結果、run status、private draft 不公開。fixture 隔離排程與暫存根目錄，沒有改產品 source 或真實資料。focused v1 編譯 exit 1：測試誤用不存在的 ChatMessage.messageAddress，改為既有 shortAddress；不是功能已執行的失敗／成功。fresh focused v2 已開始重編譯，尚無 terminal。scheduled、Stop／persona／binding／account ABA、quota／原 target 保護與完整相關回歸仍待，不借 foreground c3e68cc 的 green 關閉 routine host 缺口。

## 單獨聊天 ReactToMessage executor（2026-10-09，最後必要 gates 通過，隨本批提交）

最後 standalone Debug package 與獨立 verify 均 terminal exit 0（direct-reaction-app-package-v1.log／direct-reaction-app-package-verify-v1.log），新 bundle 四個 executable、offline resources、app／XPC entitlements、deep strict codesign 檢查通過。連同 fresh focused v8、full v2（2,261 Swift Testing／267 suites＋135 XCTest／0 failures）、native arm64 Debug／獨立 verify、七語各 1,817 keys／0 missing，本批最後必要 gates 通過。四張作者畫面人工目視與 28 張 native render／OCR 證據保留；兩项 opt-in live skipped，非 release／公證或真人外部服務验收。下列段落依時間保留各階段待驗狀態與先前紅燈，不代表目前仍未通過。本批只驗收 foreground bound direct 反應入口，其他 host 的獨立 authority／quota／callback 驗收與廣義 parity 缺口仍待，48 分類／整體 partial 不變。未 push／launch／重啟 App 或 Xcode／改真實資料／清理 artifacts。

同一最後 source 的 arm64 native Debug build terminal exit 0／BUILD SUCCEEDED，native verify（--xcode-debug）獨立 exit 0，日誌 direct-reaction-app-native-v1.log／direct-reaction-app-native-verify-v1.log。已開始事先確認不存在的新 standalone Debug bundle DirectReactionAppPackageV1/Filicon.app；內建及獨立 verify 尚待。沒有執行 script 提示的 launch smoke，也沒有覆寫／刪除舊 bundles；Debug ad-hoc 不算 release／Developer ID／公證或 packaged XPC live 驗收。

full v2 全 bundles 統計：17 Swift Testing bundles 共 2,261 methods／267 suites，17 XCTest bundles 共 135 tests、0 failures；兩項 installed Codex opt-in live tests 仍 skipped。這些離線／actual isolated App 測試不等於真實外部帳號、真人 VoiceOver、最低 macOS 或 release／公證驗收。fresh standalone 目的路徑 DirectReactionAppPackageV1/Filicon.app 已唯讀確認不存在，後續不覆寫歷史 bundle。

full v2 已 terminal exit 0：App 839 methods／105 suites、1095.933 秒、0 issues；captured-preview 十二 cases 在無 filter full 中全部通過，其他 bundles 結束且沒有 failed-target summary。此為 focused v8 同一最後產品 artifacts 的正式回歸成功，不抹除 full v1 紅燈。已開始 arm64 native Debug build（direct-reaction-app-native-v1.log），原使用者 App／Xcode 未重啟；native verify／fresh standalone／獨立 verify 尚待，不提交。

最後 source 的 localization audit 已獨立 exit 0（direct-reaction-app-localization-v1.log），七語各 1,817 keys、0 missing。這僅證明字串目錄完整，不取代七語 native render／真人可用性或尚在執行的 full v2；產品 source 自 focused v8 後未再修改。

full v2 執行期間另目視既有日文 dark 320 與法文 light 560 作者 PNG：未知歷史作者與本機人類使用對應語言，public name 保留原文，窄版換列、長名兩行截斷沒有相互覆蓋。連同前述繁中／英文共四張目視，不宣稱全部 28 張或真人 VoiceOver 驗收；未變更 UI source，亦未啟動使用者 App。

fresh focused v8 terminal exit 0：core 18 methods／2 suites，App 11 methods／3 suites（15.203 秒）。captured-preview 全 12 cases 通過（4.007 秒）；late reaction 全六 cases（包括 reasoning ABA 和 navigation 正案）通過；quota 正常／afterCommitPersist 故障兩 cases 都通過，真實注入次數與 Added receipt、唯一 SQL／UI reaction／無 assistant 空殼比對保留。七語 render 七 cases 通過（6.812 秒）。已接續同一 compiled artifacts 的無 filter 串行 full v2，尚無 terminal；不是將 full v1 的七個 issues 刪除或計成成功。native／standalone final gates 仍待，不提交、不 push、不啟動 App。

原 full v1 已 terminal exit 1：FiliconAttachmentPreviewTests 839 methods／105 suites，7 issues，1177.073 秒；失敗均為下述 captured-preview fixture，不能當作本批 full green。其餘 bundles 的通過不抵銷此失敗。已開始 fresh focused v8，重新編譯 quota receipt／reasoning ABA／preview tick 隔離最後 source，涵蓋 executor、canonical persistence、actual direct App、12 種 captured-preview 及作者 render；尚待 terminal 結果。

等待原 full v1 期間補齊 reasoningEffort edit-and-restore 的同步撤銷，與其他 direct channel 原 run fence 一致；actual delayed provider 增加 reasoning-aba 第六種 case，保留 navigation 正案。新 case 仍待最後 source 重新編譯，不借舊 full v1 結果。

full v1 尚未結束，但已記錄附件預覽 7 個失敗：forged-card 的 context 無法取得，以及 navigation／archive／hide ABA 的 queue／send 比對。檢查確認該離線 fixture 仍使用 production 兩秒自動 flush，而測試要求 preview 不傳送、只有 delivery-progress 明確 flush；因此背景 worker 可在取 snapshot 或驗證間合法送出，破壞測試的固定 queued 前提。已透過既有 channelDeliveryTick 注入點停止此 fixture 的自動 tick，保留真實 ChannelService、所有原完整比對及 delivery-progress 的明確 flush。此修改尚待重新編譯重現驗證，不先宣稱七案修好，也不改 production cadence。

基線 `5bc5eb3`。重新核對 reconstructed turn-runtime.ts:803–825，direct 只允許原 run session 的 user entry。共用 executor 已新增 DirectReactionDirectory constructor，模型 schema 說明只列人類 target，沿用原 context／close／validation／八次額度／call-ID receipts；不同原 conversation 的 directory 不解析 target，runtime context 不洩漏該 directory。group constructor、schema 與原測試保留。

新增 direct executor 原聊天／錯聊天兩 cases，以及真正 repository-issued lease／SQLite toggle／call replay／lease revoke 全 canonical chats 比對。`.build/validation/direct-reaction-tool-focused-v1.log` exit 1 是新測試未 unwrap optional description；v2 exit 0 的 17 methods／2 suites 早於實際 SQL replay 新案。v3 exit 1 是新案漏寫 throwing call constructor 的 try；v4 重新編譯最後 source，exit 0，18 Swift Testing methods／2 suites（0.608 秒）。沒有弱化 runtime 邊界或資料比對。

App startTurn 現已新增工具註冊與明確原 run ToolContext、canonical full-history directory；取得 repository binding lease、account execution lease、可撤銷的 private-persona lease、獨立 run scope，最後 SQL commit 仍持有上述 lease。Stop／原聊天 route ABA 同步撤銷 run scope。quota 寫入按原 conversation key 記錄，成功 SQL receipt 後只投影同帳號／原 binding 的 reactions，不從目前 selection 推測 target，也不在成功後重新讀取 replica 而誤報失敗。公開 name／summary 更新沿用已開始 prompt；private instructions／title／provider／model／archive 變更撤銷 persona lease。

`direct-reaction-app-focused-v1.log` exit 0，但其開始後才新增 actual App provider call／SQL／畫面 projection 案例，不作新案 gate。v2 exit 0：core 18 methods／2 suites，App 8 methods／1 suite，actual bound reaction case 通過，模型原始草稿／reasoning 不落入 transcript。作者 UI 此後新增 DirectReactionPills，顯示 emoji＋作者／七語 You 或 Agent fallback，adaptive grid／兩行名字、accessibility label／identifier，只有 local-user 反應可撤回；action 使用原 conversation.id，不依 selection。v3 exit 0：同樣 18＋8 methods，但開始後才新增 late provider 的 Stop／account／private persona ABA／rebind ABA 四 cases；v4 已開始重新編譯最後 source，不宣稱這四案通過。

v4 exit 0：core 18 methods／2 suites，App 9 methods／1 suite（2.443 秒），上述四種 late reaction cases 通過。其後補 reaction-only finalization：只有成功反應 receipt、沒有公開 SendMessage／其他工具／host card 的原 assistant placeholder 可移除，失敗與其他真實工具紀錄保留；actual App 新增完整反應-only transcript 無 assistant assertion。v5 已開始重新编譯驗證，尚無 terminal 結果。

v5 exit 0：core 18 methods／2 suites，App 9 methods／1 suite（14.403 秒），reaction-only 無 assistant assertion 通過。新增 actual navigation 正案後 v6 重新編譯、exit 0：core 18／2，App 9／1（3.166 秒）；provider 等待期間建立並選擇其他聊天，原聊天 canonical user 仍收到原 binding 作者反應，其他畫面聊天沒有反應，原 target UI projection 與 canonical 相符。

新增實際 TranscriptMessageView 的七語×兩種主題×兩種寬度原生 render／OCR 作者可見測試，固定 fixture UUID／Date，包含長 public name、local-user 及未知歷史作者 fallback，render 不允許導航或寫入。`direct-reaction-app-focused-v7.log` 與 `DirectReactionUIV1/` PNG 輸出驗證已開始；尚未有 terminal 結果或手動目視，不宣稱畫面驗收通過。完整 quota race 與作者畫面 render 驗收仍待。full／native／standalone 最後 gates 尚未執行，不借上一保存層的 green。48 分類和整體 partial 不變；未 push／launch／重啟 App 或 Xcode／修改真實帳號或聊天。

v7 terminal exit 0：core 18 methods／2 suites，App 10 methods／2 suites（7.704 秒），七語 render 共 28 PNG 的 OCR／尺寸檢查通過。已實際目視繁中 dark 320、英文 light 560 兩張，標籤可見且自適應換列，長名採兩行截斷；不稱 28 張全部目視或真人 VoiceOver 通過。無 filter 串行 `direct-reaction-app-full-v1.log` 已開始，使用 v7 最後 artifacts，未有結果；native／standalone 及各自 verify 仍待。

full v1 執行期間複查發現 quota post-commit 的失敗邊界：一般 quotaWrite 在 SQL 已成功後仍可能丟出 ledger commit 錯誤，不能讓模型將成功 toggle 當作失敗重試。本批新增獨立 actor 保存實際 SQL typed receipt；僅當 receipt 真正存在才回傳成功並在原帳號顯示 quota 診斷，SQL 前失敗仍 throw，不重讀 replica／不做第二次 toggle。新增 actual provider 在 reaction 前才 arm afterCommitPersist 故障，要求工具收到 Added 成功、canonical 與 UI 保留唯一反應、無私人草稿／assistant 空殼，且故障必須恰好注入一次。最後修改仍待重新編譯／聚焦驗證，不能借 v7 full v1 的 artifacts 宣稱已通過。full v1 原 handle 持續執行，沒有因等待而重跑另一份 suite。

## 單獨聊天模型反應保存層（2026-10-09，最後必要 gates 通過，隨本批提交）

基線 `2889a54`，不沿用下節群組增量的全綠 gate 作本批成功證據。重新唯讀核對 reconstructed `source/host/extensions/transcript/turn-runtime.ts:803–825`：direct reaction 只接受 user entry，歸屬原 run session 而不是目前選中的聊天；相同 emoji 可撤回。本批先補 canonical 保存層，尚未向 direct 模型註冊工具，不稱 direct parity 已完成。

`DirectReactionDirectory` 只由完整 canonical Conversation 建立，保留最後 40 筆真正 user target 的短位址、user sender 與有界 excerpt。全歷史 ID／位址及完整 deleted-address reservations 都參與唯一性檢查；partial page、assistant／tool、host cards／tool activity／reasoning、queued／空白／錯誤 role 位址與其他 conversation／UUID alias 拒絕。共用單一 grapheme／16 UTF-16 emoji 檢查，未放寬群組工具契約。

`ConversationRepository.toggleModelReaction` 要求同一 repository 真正核發的 active binding lease，不接受同值合成 lease。最終 host guard／binding lock 與 SQLite transaction 內重驗唯一 unhidden owner、最新 directory 及完整原 target（只忽略 reactions），actor 由 native binding 決定，僅更新原 row 的 reactions_json；沒有增刪訊息、分配短位址、改 metadata／ordinal／FTS／未讀。closed／綁定或隱藏後還原／delete／duplicate owner／foreign target／canonical content 變動／目標被刪或不在最後 40 筆／reservation 或位址衝突／final guard 拒絕／SQL failure 都沒有成功 receipt 或後續 mutation。這是同 repository lease 與單次 SQL transaction，不是跨 process exactly-once。

實際舊 snapshot 紅燈已重現並修正：ordinary repository upsert 對既有 target 的 native `agent:<UUID>` 反應採 canonical 為準，full／paged 舊畫面不能抹掉新增、復活撤回或寫入偽造／重複 native 作者；local-user 的新增／撤回仍保存。重新綁定也不改寫歷史反應作者。這不更改 full replacement／historical import 的既有契約，也不代表 direct UI 或所有 host 路徑已完成。

ConversationStore 直接回傳 SQL durable receipt；成功後不再 await replica read，以免副本故障把已成功的 toggle 誤報為失敗，未來 tool retry 反而撤回。測試用自己建立的暫存 root 搬存 replicas 並以 regular file 阻擋，確認 canonical reload 真正拒絕，再確認 typed mutation 仍成功、SQL 完整資料正確；恢復原副本後正常 reload／subscription 精確重建。沒有碰真實資料或刪除舊 artifacts。

`.build/validation/` 保存本批證據：

- `direct-reactions-foundation-focused-v1.log` exit 1：測試 fixture 的 TranscriptCard 缺 lifecycle，尚未執行；補齊 waiting 狀態，不改產品。
- `direct-reactions-foundation-focused-v2.log` exit 0：21 Swift Testing methods／3 suites，早於 stale-save 修正，不作最後 source gate。
- `direct-reactions-stale-red-v1.log` exit 1：12 full／paged cases，native state／replica／reopen 合計 36 issues；真實 native reaction 新增被抹、撤回復活及偽造作者被接受。阻擋 replica 的兩 cases 則通過。
- `direct-reactions-foundation-focused-v3.log` exit 0：22 Swift Testing methods／3 suites＋4 XCTest／0 failures，stale save 修正通過；之後只增強四種 target 失效測試及去除 fixture force unwrap。
- `direct-reactions-foundation-focused-v4.log` exit 0：重新編譯最後 source，22 Swift Testing methods／3 suites（0.720 秒）＋4 XCTest／0 failures；新 foundation 7 methods／59 cases，全 Conversation／receipt／未讀／FTS／reopen／replica 比對，不只文字。

最後 source 的無 filter 串行 `direct-reactions-foundation-full-v1.log` exit 0：17 bundles，2,256 Swift Testing methods／267 suites，135 XCTest／0 failures。兩項 opt-in live Codex tests skipped，不當真實服務驗收。`direct-reactions-foundation-native-v1.log` arm64 Debug build、`direct-reactions-foundation-native-verify-v1.log`、全新 standalone Debug 的 `direct-reactions-foundation-package-v1.log`／`direct-reactions-foundation-package-verify-v1.log` 均 exit 0；沒有執行 launch smoke。`direct-reactions-foundation-localization-v1.log` exit 0，七語各 1,817 keys／0 missing。既有診斷保留，Debug／ad-hoc 不算 release／公證或 live XPC；本批沒有 UI 改動，不冒充新的畫面／VoiceOver 驗收。

模型 direct executor／call-ID receipts／tool context／account-persona-run lifetime／quota／bare-tap finalization／UI 作者呈現尚未接線；unbound chats、peer mailbox／其他 host 的對應能力仍待。incoming images、private DM context sharing、hidden fallback／unified host、外部／真人／VoiceOver／最低 macOS／release／公證保留。48 分類及整體 partial 不變；未 push／launch／重啟 App 或 Xcode／改真實資料。

## 原生群組 ReactToMessage 與反應歸屬（2026-10-09，最後必要 gate 全部通過，隨本批提交）

基線 `110b4a0`；下節群組 priority 的成功紀錄只證明前一批。重新唯讀核對 reconstructed HEAD `a9f633e09d49a85829b8236331b9e21f7e612634` 的 `source/host/runner/tools/sand-reaction-tool.ts:6–54`、`source/host/extensions/transcript/group-chat-glue.ts:524–554` 及 `source/host/extensions/transcript/turn-runtime.ts:803–825`：模型工具只輸入 message_address／emoji，稀疏 tapback 可代替不必要的文字，不得取代工作；相同表情可撤回。群組實際 host 接受人類或其他成員訊息、拒絕自己的 send；direct host 僅接受真正 user entry。這批只補前者，不以一般 UI reaction 宣稱 direct 模型工具已完成。

`GroupService` 僅替真正 native admitted member attempt 建立反應 callback；公開合成 context 不具 capability。`GroupReactionDirectory` 保留最後 40 筆同群組、唯一 canonical 身分／持久短位址，排除本人、host outcome／routine seed、空白與錯誤 role；只匯出短位址、公開 sender 與 240 字元 excerpt，不借 UUID alias／其他群組／私訊。模型不能輸入 actor／group／run identity；emoji 嚴格為單一 grapheme 且最多 16 UTF-16 units，拒絕一般字串。native commit 重驗完整目標、原 room epoch／membership／persona／account lease；跨 room 重複 message ID 不寫入／不顯示，原資料保留。

真正 human reaction 使用保留的本機使用者身分，不再冒充第一位 member。App 原 normal／delegated／routine group callbacks 重讀 authoritative reactions，generation／refresh epoch 避免晚到舊 projection；帳號切換同步清除，Stop／persona／membership／account ABA 拒絕舊工具。native 保存成功後才呈現；失敗回滾完整 envelope，不發布假的成功。same-emoji 新 call 可撤回；既有 ToolLoop 直接拒絕重複 call ID，reaction executor 另保存成功 receipt 防二次 toggle。成功新增或移除的真正 reaction 都阻止該 native attempt 的 priority redrive，錯誤 target／未成功反應不妨礙合法續接。稀疏 bare-tap 不新增 forced prose／PASS；不公開 private assistant draft，也不擴張其他核准或對外權限。

Swift Testing／CustomDump 技能用於完整 native codec／聊天／非 reaction 欄位比較與可控 actor gates；SwiftUI 技能用於泡泡外持續可見的反應 pills、窄版換行、公開作者／本機使用者與完整 accessibility label。人類可點自己的 pill 撤回；native NSHostingView／Vision render 沒有啟動使用者 App。七語 × 明暗 × 320／560 pt 共 28 張 PNG，窄版長公開名稱維持兩行截斷且 accessibility label 保留全文。最後 `.build/validation/group-reactions-ui-v4/` 的七語 dark 320 pt 與 en／zh-Hant／fr／ja light 560 pt 已逐張目視；不是所有 28 張人工目視或全 App／真人／VoiceOver／最低 macOS 驗收。

失敗歷史保留於忽略的 `.build/validation/`：

- `group-reactions-focused-v1.log` exit 1：產品／新測試成功編譯，core 9 methods／2 suites 通過；App 3 issues 是 fixture 仍讀不存在的 legacy conversations.json，尚未測到 bare-tap 斷言。已改比較真正 SQLite ConversationStore 的完整聊天值，未降級為只比文字。
- `group-reactions-focused-v2.log` exit 1：synthetic callback 正確拋 unknownTool、真正工具流程正確拒絕 duplicateCallID，但 fixture 沒有攔住預期錯誤，導致一項 core issue／六項 App issues；不是放寬產品工具重送機制。v3 改用精確 error assertions、fixture 成員只作一次 tap；exit 0 的 16 methods／3 suites 通過，但早於後續損壞資料防護，不作最後 source gate。
- `group-reactions-cross-room-red-v1.log` exit 1：真實 damaged native log 重現跨 room ID 混淆，directory／UI／human write／native member write 都未拒絕；新增全 canonical log 身分唯一性防護，而非改測試接受串群組或刪除原資料。
- `group-reactions-focused-v4.log` exit 0：重新編譯最後產品 source（13.53 秒），core 12 methods／2 suites（0.113 秒）、actual App 6 methods／1 suite（5.883 秒），合計 18 methods／3 suites 通過。涵蓋正確 native member、人類歸屬／撤回、SQLite 私訊完整保留、停止及三種 ABA、保存失敗、跨群組重複身分、合成 context、正確 priority redrive 與七語 28 張 render。
- `group-reactions-related-v1.log` exit 0：明確 `--skip-build` 使用 v4 最新產物，完整 reaction／member priority／group unread suites，core 38 methods／3 suites（0.959 秒）、App 6／1（3.554 秒），合計 44 methods／4 suites 通過。

`group-reactions-full-v1.log` 無 filter／串行／明確 `--skip-build` 使用 v4 最後產物，exit 0：17 Swift Testing bundles 合計 2,249 methods／266 suites，另 17 XCTest bundles 合計 135 tests／0 failures；core 1,069／120（53.239 秒）、App 836／105（751.145 秒）。兩項 opt-in live Codex tests skipped，既有 CoreData／系統診斷保留，不當成外部驗收。`group-reactions-localization-v1.log` exit 0，七語各 1,817 keys／0 missing。

`group-reactions-native-v1.log` exit 0，使用本次明確 Xcode developer directory／arm64 Debug，重用隔離 `.build/validation/ChannelInboundNativeV3` 並重新編譯最後 source，未改系統 developer selection。65 個 native app sources 與 project membership 相符；新 Agents／AppServices 檔案經原本 local SPM product 納入，不需再複製 app sources。`group-reactions-native-verify-v1.log` exit 0，驗證 `ChannelInboundNativeV3/Build/Products/Debug/Filicon.app` 的四個 executable、版本 0.1.0／build 1、offline resources、Support 對應 app／XPC entitlements 與 deep strict 簽章；僅此 native Debug 允許既有 Xcode debug 例外。既有 Keychain deprecated／AppIntents warnings 和 ad-hoc notes 保留。

`group-reactions-package-v1.log` exit 0，在事先確認不存在的 `.build/validation/GroupReactionPackageV1/Filicon.app` 產生全新 standalone SPM Debug 封裝，四個 executable 都由 script 明確建置。`group-reactions-package-verify-v1.log` exit 0，再次獨立驗證版本、資源、entitlements 與 deep strict 簽章，沒有 native Debug entitlement 例外。沒有執行 script 印出的 launch-smoke 指令，未 launch App／packaged XPC；Debug／ad-hoc 不等於 Developer ID release／公證。沒有刪除舊 app／log／artifact 或改真實資料；本批 source、tests 與文件隨此增量提交，不借前一批成功代替。

這只是 native group 模型反應增量。direct 模型 ReactToMessage、incoming images、private DM context sharing、hidden common fallback／unified host、其他 host 與真實帳號／外部平台／真人／VoiceOver／最低 macOS／release／公證仍保留。48 分類的 42 個歷史 complete／5 個 partial／1 個 NA 與整體 partial 不變。未 push／launch／重啟 App 或 Xcode／修改真實資料；使用者已解鎖後才恢復本批驗證，沒有解除檔案保護或清理檔案。

## 群組成員優先中斷與有界續接（2026-10-08，最後必要 gate 全部通過，隨本批提交）

最後 v9 來源已通過聚焦／完整相關／無 filter 全套、native Debug build／verify、全新 standalone Debug 封裝／獨立 verify 與七語 keys。下方較早的「尚待／未 commit」段落保留當時失敗歷史，不是最新狀態；本節末尾列出最後 gate，不以舊 incoming 或早期 v7 的成功代替新來源。

本輪基線為 `02eeb07`；下方 incoming 的全綠 gate 是該已提交來源的證據，不證明本輪新 source 完成。重新核對 reconstructed HEAD `a9f633e09d49a85829b8236331b9e21f7e612634` 的 `group-chat-glue.ts:315–483`、`send-turn-dispatch.ts:123–142` 與 `agent-to-agent-messaging.ts:100–150`：正常成員工作可被真正人類 Send 或明確核准的 priority peer 打斷；已公開回覆／反應不重排，未公開且原 room／member 仍有效才建立 fresh attempt，合計最多三次。人類回合仍受保護，普通 peer／Stop／一般錯誤不是續接權限。

目前正常群組成員走 native background lane；真正 typed human Send 明確 priority，先等待原工具清理，沒有把 private DM inference 帶進群組。GroupService 自己建立不可由公開 context／模型錯誤建構的 attempt，scheduler 僅替實際中斷的 exact native attempt 背書；每次續接建立新的 ToolContext、publisher、工具快照及核准。原 room／member persona／account lease 失效後不復活；Stop、改名／成員／persona／archive／帳號修改後還原、新群組人類訊息都撤銷舊續接。已公開的 native 回覆或已保存的本人 reaction（包含移除反應）阻止本次 member 重排。私訊結果不自動公開，也不放寬檔案或外部送件權限。

初輪核心新增 6 methods／16 cases，scheduler 新增 1 method／2 cases；實際 App 新增 3 methods／11 cases，涵蓋真正 Send、普通／priority peer、舊工具 late callback、已公開／Stop／persona／account ABA，以及 native auto-review 與 local write permission 各兩個等待點的 fresh allow／deny。當時只是案例庫，不是已全部通過數。App v1 為測試 API 編譯錯誤，v2 成功編譯但 19 issues：其中 9 是 seed legacy address 尚未配置造成的完整值 baseline 差異；另外 10 找到產品的舊核准提示殘留。舊 native broker 已拒絕執行，不代表 UI 正確，不能放寬斷言掩蓋。

已改為用真正 `DirectMessageAddressing` 在 fixture baseline 前配置 seed 的地址，保留全部欄位／無關聊天斷言。產品修正只退休被中斷 ToolContext 的 exact run 核准，不會 cancelAll 同 origin 的新人工核准；bounded retired-context 記錄及 native pending membership 用來防止晚到的 UI registration 恢復舊提示，實際授權仍由 native broker 的 fence／single-use claim 決定。正常、delegated 及 routine 群組入口都接入清理；仍待 actual App／相關回歸／full／native build／package gate。

`group-member-redrive-app-v3.log` exit 1：新 source 編譯成功，core 26 methods／2 suites 通過，但 App 11 cases 全在初始群組／核准等待點超時，沒有進入推論。獨立 `group-member-redrive-app-diagnostic-v4.log` exit 1 的真正 protected profile probe 也失敗：剛寫入的 `agents.json` 重新讀取得到 Cocoa 257／POSIX 1 `Operation not permitted`；App 診斷為 requests／lane／room 皆空。不能將此環境拒絕當作修正通過，也不能取代 v2 找到的產品缺陷。已請使用者解鎖 Mac；沒有移除 `.completeFileProtectionUnlessOpen` 或改用繞過保護的儲存。

`group-member-redrive-core-ui-v5.log` exit 0 使用 v4 剛編譯的同產品 binary：core 26 methods／2 suites（0.872 秒）及七語 notice 1 method／1 suite（0.299 秒）通過；七張 native PNG 已逐張目視，360 pt 寬度無截字。七語各 1,817 keys／0 missing 通過。v5 後另補 retired-context 檢查於 group／direct 分流前，避免 delegated origin 已離開 scope 時晚到 callback 進 direct UI；此最後 source 尚待重新編譯。低磁碟曾降至約 2.4 GiB，先不加跑大型 native 建置，未清理檔案。最後 actual App、相關／全套回歸、native build／package 尚未通過，因此本輪未 commit。

使用者回覆解鎖後，`group-member-protection-unlocked-v6.log` exit 0：原保護探針通過（0.009 秒）。`group-member-redrive-app-v7.log` 重新編譯上述 retired-context 分流修正，exit 0：core 26 methods／2 suites（0.874 秒），App 5 methods／3 suites（1.507 秒，包含新 actual App 的全部 11 cases、原 notice render 與原 protected probe）。此為真正修正後 gate，但不證明後續新增 source 通過。

相關 `group-member-redrive-regression-v1.log` exit 1：合計 355 methods／53 suites，5 issues。其中 remote/gallery 的四個 new-user cases 原本預期工具 error result；新 native human post 正確退休舊 room attempt，現在直接 CancellationError，更新精確允許取消的情境，另追加原 human row 的完整值與兩則人類內容檢查，仍不得保存旧附件。另一個 issue 是 `ownProfileChangeRefreshesTheNextGroupTurnWithoutChangingMembership`：已核准自己的公開名稱／description 變更被過度當成 private persona 撤銷，原當前回覆及後續團隊推論未完成。這是產品回歸，不能刪除測試或把少了兩個推論改成成功。

已分開完整 persona 的排隊／redrive admission 與 admitted-turn 身分：native scheduler 真正取得 lane 時，在原完整 persona lease 下標記開始；排隊中的 name／summary edit-and-restore 仍失效。已開始的 current prompt 可以在公開 name／summary 改變後完成，下一次 inference 重新取 profile；私有 instructions／role／provider／model／archive 及 group／account lifetime 仍即刻拒絕舊 publication。ordinary error 在 admitted public edit 後也不會被誤吞。新增 queued name／summary／model ABA 三案及 admitted private identity 四案，core 案例庫現在 7 methods／23 cases，scheduler 1／2、actual App 3／11，合計新增 11 methods／36 cases；新案例尚未驗證。

`group-member-profile-boundary-v8.log` exit 1 為新增測試在 CustomDump autoclosure 直接 await actor 的編譯錯誤，沒有 runtime gate；已改先 await 成 local value，但未重跑。該輪結束磁碟僅約 435–446 MiB 可用；已請使用者釋放至少 5 GiB 或明確同意列出可清建置產物，沒有擅自刪除／解除保護。最新 persona admission／remote assertions／測試修正仍待重新編譯及完整 gate。本輪仍未 commit。

再次收到解鎖回覆後，唯讀狀態明確為 `IOConsoleLocked=No`。`group-member-protection-unlocked-v10.log` exit 1 是 `--skip-build` discovery 載入既有 `FiliconAgentsTests.xctest` 時的 Cocoa 3588／unsigned-library 拒絕；原生 codesign 唯讀檢查確認上次不完整建置留下的測試 bundle 未簽章，探針本身尚未執行，不能稱為新的檔案保護失敗或通過。空間從 2.6 GiB 再降至 212 MiB 後回復至 11 GiB 以上；沒有清理檔案、改簽章權限或重啟 App／Xcode。現在以既有快取重新建置最新 source 的 v9 聚焦 gate，正常建置負責重建測試產物；remote 原 human row 的完整比對亦改套實際 milliseconds 日期 codec，保留全部欄位，不省略日期或使用寬鬆 tolerance。

最後 source 的 `group-member-profile-boundary-v9.log` exit 0：真正重編譯完成（1,022.33 秒），core 33 methods／3 suites（3.270 秒）及 actual App 5 methods／3 suites（9.939 秒），共 38 methods／6 suites 通過。包含 native member 23 cases、scheduler 正常／delegated lane、actual App 全部 11 cases、原已核准 own-profile 群組流程、remote/gallery 全部取消／持久化 assertions 與原 protected probe（0.009 秒）。不是 `--skip-build` 的 v10 失敗產物或只宣告測試存在；當時最新實作通過聚焦，完整相關／無 filter full／native build／standalone package 仍待，沒有先 commit。`group-member-priority-localization-v1.log` exit 0：七語各 1,817 keys／0 missing，v5 七語 native notice 圖片的 UI／文案 source 此後未變。

`group-member-redrive-regression-v2.log` exit 0，明確 `--skip-build` 使用 v9 的最後產物：core 141 methods／24 suites（34.897 秒）、其他 bundle 2／1（2.635 秒）及 21／1（7.332 秒）、App 192／27（1,426.294 秒），合計 356 methods／53 suites 通過；前輪 remote new-user 與 own-profile 的五項 issues 不再出現，全部原相關案例保留。1 項 opt-in live 群組測試 skipped，不當真實服務驗收；既有 compiler／CoreGraphics／CoreData／NSXPC 診斷保留。無 filter 全套 v1 已開始，native／standalone gates 仍待。

上述相關 gate 後的最後驗收均完成，覆蓋當時仍在進行中的狀態（忽略的 `.build/validation/` 日誌／artifacts）：

- `group-member-redrive-full-v1.log` exit 0：同一 v9 最後來源／明確 `--skip-build`，無 filter／串行／live opt-in 關閉。17 Swift Testing bundles 合計 2,231 methods／264 suites，17 XCTest bundles 合計 135 tests／0 failures；App 830／104 suites（527.515 秒），core 1,057／119 suites（56.438 秒）。兩項 opt-in installed Codex tests skipped，compiler／CoreGraphics／CoreData／NSXPC 診斷保留，不算 live 或 warning-free。
- `group-member-priority-native-v1.log` exit 0／`BUILD SUCCEEDED`：arm64 native Debug 增量建置，重用本任務隔離 `ChannelInboundNativeV3` DerivedData，明確重新編譯本批 AppModel／group 來源；不是 clean build。只指定此次 `DEVELOPER_DIR`，沒有更改系統 Xcode 選擇、啟動或重啟使用者 App／Xcode。
- `group-member-priority-native-verify-v1.log` exit 0：上述 `ChannelInboundNativeV3/Build/Products/Debug/Filicon.app` 的 version 0.1.0／build 1、四個 executable、app／XPC entitlements、KaTeX 0.16.45／20 fonts／MIT、Mermaid 11.16.0／72 notices／MIT 與 deep strict codesign 通過。
- `group-member-priority-package-v1.log` exit 0：事先確認不存在的新 `GroupMemberPriorityPackageV1/Filicon.app`，SPM Debug 依序建置四個 products（11.47／0.81／0.68／0.62 秒）後封裝，腳本內 verify 通過；`group-member-priority-package-verify-v1.log` exit 0 再獨立驗證 version／四個 executable／entitlements／offline resources／deep strict 簽章。沒有覆蓋既有 App，沒有執行印出的 launch smoke；Debug／ad-hoc 不算 Developer ID release／公證或 packaged XPC live 驗收。
- `group-member-priority-localization-v1.log` exit 0：七語各 1,817 keys／0 missing；`group-member-priority-ui-v1/priority-warning-{language}.png` 七張 360 pt 原生 notice 圖已逐張目視，最後 UI／文案 source 未變。不代表整個 App 真人畫面／VoiceOver／最低 macOS 已驗收。

Swift Testing／CustomDump 技能用於保留完整 native 保存 codec 往返及所有欄位比較，沒有刪日期、放寬差異或降低核准斷言；App 測試使用隔離資料與 native in-process local host／broker，不借真實群組或 external account。全部必要 gate 通過後才提交。空間最後唯讀約 60 GiB，沒有清理檔案或解除保護；先前容量波動原因未診斷。

只處理 native group-member priority 增量；本人 reaction 的核心紀錄保護不等於已補齊原版模型 `ReactToMessage` 工具。incoming images、private DM context sharing、hidden common fallback／unified runtime、其他 hosts、真實帳號／外部平台、真人／VoiceOver／最低 macOS／release／公證仍保留。48 分類的 42 個歷史 complete／5 個 partial／1 個 NA 與整體 partial 不變。未 push、啟動／重啟使用者 App 或 Xcode，未變更真實帳號／群組／聊天。

## Incoming 人類訊息優先／單次 redrive（2026-10-08，最後必要 gate 全部通過，隨本批提交）

本批以 `a07a899` 為基線；下節成功紀錄只證明該來源，**不是本節修改的 gate**。本批最後 source 已由 v11 重新編譯，全部聚焦、完整相關回歸、無 filter 全套、原生 Debug build／verify、fresh standalone Debug 封裝／獨立 verify 及七語 keys gates 均通過。只關閉下述已測增量，不冒充全部 parity／live／真人／release 完成。

重新唯讀核對原始參考 HEAD `a9f633e09d49a85829b8236331b9e21f7e612634` 的 `source/host/extensions/transcript/background-wakes.ts:225` 與 `send-turn-dispatch.ts:123`：只有真正人類 direct send 中止已在執行的背景 wake，才讓原 envelope 以 displayed／redriven 狀態排回一次；普通 Stop、upgrade quiescence 或已離開的 agent 不重排。原版另支援中止 group-member run 與 incoming images，這兩項不在本批已實作範圍，也尚未關閉差異。

本批目前接到 actual listener／common own-DM host 與真正 Send 按鈕：捕捉原人類 draft／attachments／reply target，關閉舊來源 scope 並等待原 native parent／cleanup 結束，才開始 foreground。原 source message 不複製，child run 保存原 receipt／conversation／source message ID 的一次性對應；重開、第二次 human preemption、Stop 或 connection／account／binding／persona／hidden ABA 不恢復舊票據、核准或推論。foreground 和 child 均使用自己的 native lifetime／binding fence；外部 SendMessage 仍另需 fresh human consent，generic automatic review 不能代替。以下聚焦與相關回歸提供已覆蓋邊界的 runtime 證據，不等於真人／live 或全部 parity 完成。

靜態檢查另補兩個邊界：foreground 核准 callback 必須捕捉原 execution，等已點擊的 durable action 收尾，不能晚到後改寫下一次執行；foreground 初始保存若失敗，必須明確回傳失敗，不得觸發 redrive。初始 assistant UUID 現在於保存前記錄，保存後重驗 scope；仍有效的保存失敗只回滾本次人類／placeholder，已失效的 scope 只能對原 canonical binding 做 storage-only retirement。是否已有保存的人類 row 決定能否恢復 draft，避免重送已保存的人類內容；反覆保存失敗與其他競爭組合仍須實測加強。

等待舊 run 清理期間導航，不應借新選取聊天的 model catalog 或附件設定來拒絕原已按下的 Send。目前 input 同時捕捉原已驗證模型與 configuration 結果，後續仍重驗原 account／binding／persona；actual cleanup quota hook 暫停後導航及 human-save 後列表排序的兩案均已通過，不把導航當新送件目標或權限。

新增 core 10 methods／42 cases、scope 1 method／1 case 與 actual App 8 methods／62 cases，共 19 methods／105 cases，涵蓋一次性 native bookkeeping／損壞 codec／真正 atomic file 故障與 retry、human／Stop／呼叫者 task cancellation／第二次 preemption／ABA、foreground fresh-send review／late callback、舊 run／human save 兩個等待點中導航及列表排序、route／history 的延遲 draft restore，以及三個 quota fault points × 新／既有 own DM × 正常失敗／Stop／connection ABA／task cancellation 的 24 個初始保存案例。保存案例透過原 quota hook 暫停真正 transaction，放行人類 row 出現前的保存，才讓目標保存失敗；沒有注入 runner、receipt、grant 或真正外部送件。完整 canonical／cards／UUID／地址／queue／request／native codec 與無關聊天斷言保留，案例數不是通過數。

首次聚焦執行要求被自動審核服務的使用額度限制攔住；回覆明示未執行，而非判定動作不安全或測試失敗。該拒絕沒有建立 log 或 session，沒有 exit 0／編譯結果。未改用另一條路繞過審核。2026-10-08 後續唯讀額度狀態顯示普通工作仍可用；這本身不證明執行審核已恢復，但經同一審核入口重新要求後確實獲准。解鎖且約 25 GiB 可用時，`inbound-human-priority-focused-v1.log` 才真正建立：編譯成功，core 21 methods／1 suite 通過（0.702 秒），actual App 7 methods／49 cases 失敗（362.130 秒、96 issues），整體 exit 1；保留既有 compiler warning，不稱 warning-free。

v2 診斷輸出新增時有 Swift type-check 編譯錯誤，已拆成獨立輸出，該輪 exit 1、沒有 runtime gate。v3／v4 同一 happy-path 的 4 cases 均失敗；實際狀態顯示舊 native run 已取消、人類 row／推論尚未開始、draft 被還原，非來訊辨識錯誤。v4 暫時 phase log 證明 post-cancel validation 前新 human scope／binding／interruption／ticket 全被撤銷。source 核對定位：已取消的舊 task 更新 `conversations` 時，`didSet` 用 task-aware `Lease.check()` 觀察獨立新 scope，誤把觀察者取消當作被觀察 lifetime 失效，繼而 `close()` 新人類工作。暫時 product log 已移除；新增 lock-protected、與觀察者 task cancellation 無關的 `Lease.isActive` 供狀態失效觀察使用，實際 check／commit 仍拒絕 cancelled task 與失效 scope。追加 cancelled observer 不能 commit、account／child revoke 不復活的 regression。`inbound-human-priority-lifetime-v5.log` 因新測試遺漏 throwing Task 的 `try await` 編譯失敗，沒有 runtime gate。

`inbound-human-priority-lifetime-v6.log` exit 1：scope 9 methods／1 suite 通過（0.042 秒），happy path 4 cases 有 3 個通過、1 個仍因 draft 消失失敗（3 issues）。新產品問題為 route 的 history hydration 晚回來後才取得 draft generation，使先輸入的文字被 stored draft 清掉。現在於 navigation／typing 時撤銷舊 generation，history／store hop 前捕捉 token，回來後重驗才投影；不是讓测试多等幾秒來避開競爭。

`inbound-human-priority-focused-v7.log` exit 1：新無推論断言誤用要求 Equatable 的 API 比較 `InferenceRequest`，已改為完整 CustomDump diff，無 runtime gate。`inbound-human-priority-focused-v8.log` build complete 68.60 秒、exit 1：core 21 methods（0.809 秒）與 scope 9 methods（0.039 秒）通過；App 8 methods／51 cases（15.817 秒）有 16 issues。4 happy cases、2 draft cases、Stop／12 lifetime ABA／第二次 preemption 均通過。其餘為 fixture 的 SQLite REAL 日期與 native UI 日期直接比較（13）、把一般 foreground channel override 誤當 admitted incoming typed-thread token（2），以及把第一個 quota save 錯假定為舊 run 清理（1）。已按原 codec 比較完整保存值、讓 foreground 明確指定 `slack:C_REMOTE`，並在真正舊 run first-save／human initial-save 兩個邊界暫停，沒有放寬來源、thread 或核准檢查。

`inbound-human-priority-boundaries-v9.log` build complete 21.35 秒、exit 1：App 3 methods／30 cases（19.051 秒），原 18 個保存故障與 10 個 review cases 通過，舊 run 等待期間導航亦通過。新增 human-save 暫停後列表排序 case 仍失敗（3 issues）：`beginDirectSend` 把 await 前的 array index 用於 await 後的 history／provider／model，native identity fence 雖擋住錯誤推論，卻沒有實際執行該 human turn，而先跑 child incoming。現改為在 hop 後用原 conversation UUID 重新定位完整 row，attachment failure rollback 亦按 ID；不借新選取聊天或 array slot。caller cancellation 另同步撤銷 human scope，再取消子 task，避免獨立 review callback 趁 cleanup 尚未結束使用舊票據；新增上述 task-cancellation cases。

`inbound-human-priority-focused-v10.log` build complete 117.87 秒、exit 1：core 21 methods（0.809 秒）與 scope 9 methods（0.038 秒）通過；App 8 methods／62 cases（39.857 秒）有 11 issues。draft 2 cases、Stop 3 cases、舊 run／human-save 導航 2 cases（0.623 秒）、lifetime 14 cases、review 12 cases及第二次中止通過。pending-review happy 的新／既有 DM 各未抵達 human inference，原 run 仍 running、draft 未清空，共 6 issues，不是無核准送件。save 的原 18 cases 通過，新增 caller-task-cancellation 有 5 issues：三案在後續 reconcile 後 canonical metadata 出現額外的 staged human address reservation／updatedAt，另一案未抵達預期等待點；完整日期／reservations 斷言保留，未刪除或採寬鬆比對。

後續唯讀 source 核對：actual Send 在 `selectedConversationConfigurationError` 非空時停用，但 route 與 explicit refresh 是不同 async callbacks，原 fixture 在刷新回來後沒有驗按下當刻的 native configuration；現於測試 Task 內等待真正 selection／configuration 有效後才呼叫原 Send，仍逐欄驗完整結果，沒有設定 fake catalog。這不是所有早期 happy timeout 動態原因已證明的聲明。取消核准流程原本即使無 requests 也保存整份 chat，並在 broker await 後重新取 execution，可能在舊 lifetime 移除後落入無 fence 保存；現在呼叫一開始捕捉原 execution／continuation／human／account generation，帳號變更拒絕投影，且沒有核准就不寫回。最後這些修改已由 v11 編譯及 runtime 通過，與較早的 source 推論分開記錄；暫時產品診斷 print 已全移除。

上一輪繼續時唯讀實測 `IOConsoleLocked=No`，但磁碟只剩 319 MiB，後續約 877 MiB、仍不足 1 GiB；當時未啟動 v11、full、native 或 standalone，也未自行清理任何檔案。不能把這個後續容量前置條件當作 v10 既有語意 issues 的原因。最新繼續時空間已回到約 5.8 GiB、Mac 未鎖定，才獲同一審核入口批准並重編譯。回歸期間最低觀察約 1.8 GiB，完成時約 2.8 GiB；沒有診斷波動原因或刪除資料。

最後 source 的新 gate（忽略的 `.build/validation/` 日誌）：

- `inbound-human-priority-focused-v11.log` exit 0：build complete 107.34 秒；core 21 methods／1 suite（0.810 秒）、App 8 methods／全部 62 cases／1 suite（13.885 秒）、scope 9 methods／1 suite（0.036 秒）通過。4 happy cases、兩個導航等待點、24 個保存故障／取消 cases 及 12 個 review cases 全保留；日期／reservations／canonical 完整斷言沒有放寬。既有三處 redundant `#require` compiler warnings 保留，不稱 warning-free。
- `inbound-human-priority-regression-v1.log` exit 0：同一 v11 最後編譯 source，以 `--skip-build` 串行跑完整相關 filter；core 21 methods／1 suite（1.842 秒）、App 87 methods／9 suites（513.798 秒）、scope 9 methods／1 suite（0.048 秒）全部通過，合計 117 methods／11 suites。incoming／background／failure／question／credential／mailbox／foreground channel publication／navigation／card router 原案例完整保留。
- `inbound-human-priority-full-v1.log` exit 0：同一 v11 最後編譯 source、無 filter／live opt-in 關閉／串行／明確 `--skip-build`，17 Swift Testing bundles（12 個非空、5 個零測試）合計 2,220 methods／262 suites 全部通過；另 17 XCTest bundles 合計 135 tests／0 failures。App 827／103 suites（527.253 秒）、core 1,049／118 suites（62.312 秒）；两項 opt-in installed Codex tests skipped，既有 CoreData／NSXPC 診斷保留，不算 live 或 warning-free gate。較早 red 的案例全部保留，没有縮減或拼接其他 source 的結果。
- `inbound-human-priority-native-v1.log` exit 1：系統 active developer directory 為 `/Library/Developer/CommandLineTools`，`xcodebuild` 在建置前拒絕，沒有 compile 或 binary gate。保留日誌；只為新 v2 呼叫設定 `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`，不修改系統 `xcode-select` 設定。v2 尚在建置中，fresh standalone／catalog 尚未執行。full 結束後唯讀空間約 17 GiB、Mac 未鎖定；沒有清理或診斷波動原因。本節沒有借上一提交的 binary／green；全部必要 gate 通過才提交。

上述 native v1 後的新 gate 已完成，覆蓋該項當時的 v2 進行中狀態：

- `inbound-human-priority-native-v2.log` exit 0／`BUILD SUCCEEDED`：arm64 native Debug 增量建置，重用本任務隔離 `ChannelInboundNativeV3` DerivedData；明確重新編譯 `ChannelService.swift`／`AppModel.swift`，不是 clean build 或沿用舊 App。既有 Keychain deprecation／AppIntents warnings 及 ad-hoc runtime notes 保留。
- `inbound-human-priority-native-verify-v1.log` exit 0：上述 App 的 version 0.1.0／build 1、四個 executable、app／XPC entitlements、KaTeX 0.16.45／20 fonts／MIT、Mermaid 11.16.0／72 notices／MIT 與 deep strict codesign 通過。
- `inbound-human-priority-package-v1.log` exit 0：事先確認不存在的新 `InboundHumanPriorityPackageV1/Filicon.app`，SPM Debug 依序增量建置四個 products（9.23／1.02／0.65／0.45 秒）後封裝，腳本內 verify 通過；獨立 `inbound-human-priority-package-verify-v1.log` exit 0，再驗 version／四個 executable／entitlements／offline resources／deep strict codesign。沒有覆蓋既有 App，也沒有執行印出的 launch smoke。
- `inbound-human-priority-localization-v1.log` exit 0：七語各 1,817 keys／0 missing；不是翻譯品質、真人全畫面／VoiceOver 或版面驗收。

最後 source 的全部必要 gate 已完成，磁碟最後唯讀約 19 GiB，未清理。整體 parity 仍 partial，48 分類不變。incoming 附件／圖片、group-member／其他 host priority、其他未 opt-in host／unified private DM/group runtime、uncaptured locator 新核准開啟，以及真人／live 帳號／VoiceOver／最低 macOS／Developer ID release／公證仍保留。未 push、啟動或重啟使用者 App／Xcode、清理資料或修改真實帳號／群組／聊天。

## 純文字 incoming 卡片 quota failure／retry 與送件等待依賴（2026-10-08，最後完整 gate 通過）

接續已提交的 `cb7fd18`。原 quota writer 的 token cleanup／generation refresh、common direct 問答 rollback 與安全輸入 receipt retry 已有實作，新增 actual incoming 入口驗收，不把測試新增稱為保存流程的產品修正。解鎖後的相關回歸另捕捉到既有 continuous-card fixture 與真正兩秒送件輪詢競爭：核准後 queue 可以正確送到 fake connector，測試卻還預期 queued。新增 `AppModel.channelDeliveryTick` 注入等待依賴，正式 app 的預設仍是 `Task.sleep(.seconds(2))`；等待後檢查 cancellation，再執行原 `ChannelService.flush`／reload 流程。測試明確停止自動輪詢或逐 tick 驅動原 worker，不放寬 full-value queue／canonical 斷言、不關閉原人類核准或來源驗證。UI、catalog、Package、schema 與真實資料均未修改。

新增 actual listener → saved question／secret provide／secret dismiss → 真人 callback 的 1 method／36 cases：新／既有 own DM × quota 的 `afterTemporaryWriteBeforeRename`／`afterReservationPersist`／`afterCommitPersist` × 正常修復後 retry／retry 前 connection ABA。只在 native quota hook 暫停並失敗一次，擷取真正 callback 已建立的 message／card／response／assistant UUID 和地址 allocation；不注入 synthetic runner、receipt、proposal 或 grant。提交後才報錯的 case 先讀到真實 SQLite 的 staged answer，其餘兩點尚未寫入；失敗後全部只回滾本次回答／queued assistant，完整 pending card、既有歷史與 original incoming source 保留。失敗嘗試的原生地址 reservations 仍保留在真正 UUID 下，不能默默重用或把它們當多存一份回答。

重試問答只保存一列真人回答；secret provide 使用 native `retryButtonTapped` 的 value-free stored receipt，writer 只一次；dismiss 全程不寫憑證。安全輸入框清空、receipt failure／dismissal failure 與最後 stored／cancelled 狀態、重複點擊和 listener replay 全部核對。正常 retry 的 secret context 保留原 response／assistant UUID，問答重新配置 UUID；這是原生保存失敗重試的行為，不聲稱每次 attempt 都分配新 UUID。native source proof／fresh human remote-send review 仍重新執行；generic automatic review 不能核准外部送件，connection ABA 不能恢復已失效的來源或 send authority。

Swift Testing／CustomDump 技能保留完整 staged／rollback／pending-review／final canonical Conversation、所有 cards／actions／tool arguments／results／delivery／idempotency IDs、原 owner／thread／authorization、原生日期與地址 allocator 的比較，及真正 SQLite／ChannelService codec 重開。另逐欄驗 native quota record 的 scope／key／bytes／generation／content ID 及全部五個 usage fields，三個 failure 點均無殘留 reservation；commit 已持久化後報錯的 generation 不退回。所有 inference requests（包含 exchanges）的完整 dump 及保存 transcript 不含 fake secret／其他對話資料；真正 saved human rows 與原 request prefix 全值比對，本機工具 permission 不變，原群組／其他聊天不動。connector 從未執行真正送件；queued 不是 delivered。

另外新增 1 method／2 cases，實際 listener → human review → 原 worker tick：未核准時推進 tick 不保存 outbox／不送件；真人核准後先逐欄驗 queued publication／owner／thread／authorization，再推進 tick，fake connector 恰好送一次，正式 delivered receipt 與 canonical 只更新該 publication 的 delivery evidence。後續兩次 tick 不重新推論、核准、排隊或送件；完整 requests／results／queue／canonical／native codec 重開與無關聊天／群組／permission 保留。此兩案刻意驗 fake delivery，而其餘保存／連續卡片案刻意停留 durable queued 邊界；不能把 fake connector delivered 當外部帳號驗收。

忽略的 `.build/validation/` 日誌：

- `inbound-card-quota-baseline-v1.log` exit 0：既有產品 source 的 new method／全部 36 cases（7.542 秒），build 19.15 秒。這是有效 green baseline，不是產品 red 或新修正證據。
- `inbound-card-quota-regression-v1.log` build complete 12.81 秒，最後新增安全輸入終態／重複工具 result 的斷言已編譯，但新 method 尚未執行，完整相關 filter **未通過／未跑完**。原 background suite 先出現 56 個 workflow fixture 狀態 issues，後續 failure suite 明確有 Cocoa 257／POSIX EPERM 的 `channels.json` 讀取失敗；唯讀兩次確認 `IOConsoleLocked=Yes`，只能說當輪鎖屏／受保護 store 前置條件不成立，不能把每個語意 issue 一概歸因或冒充產品 red／green。只中止本輪 testing session，exit 130，未移除檔案保護或停止使用者 App／Xcode；當時新 36 cases／相關回歸待解鎖、未提交。
- `inbound-card-quota-focused-v2.log` exit 0：使用者再次「繼續」後實測 `IOConsoleLocked=No`、磁碟約 13 GiB；最後強化的 36 cases 全通過（7.626 秒），增量 build 1.62 秒。此時尚未加入 tick 依賴。
- `inbound-card-quota-regression-v2.log` exit 1：56 methods／6 suites 跑完（137.687 秒），只有 continuous-card `sq／既有 DM／approve` 的重開 queue 比對有 1 issue：fake connector 已正確 delivered／attempt 1，測試仍預期 queued／attempt 0。其他保存重試／問答／安全輸入及 background／failure／mailbox suites 通過；原 issue 保留，不假稱全綠。
- `inbound-card-quota-focused-v3.log` exit 0：加入 tick 依賴後重新編譯最後 Swift source（508.38 秒），3 methods／1 suite 的全部 70 cases 通過（99.416 秒）：2 個原 worker 輪詢、32 個連續卡片與 36 個 quota failure／retry。沒有以較早編譯的 source 取代。
- `inbound-card-quota-regression-v3.log` exit 0：同一最後編譯 source，以 `--skip-build` 串行跑完整相關 filter，57 methods／6 suites（279.052 秒）全部通過；background direct、failure follow-up、actual incoming、question、secure credential 與 peer publication／mailbox 均保留，沒有刪除 v2 的失敗案例。
- `inbound-card-quota-localization-v1.log` exit 0：最後 source 的七語各 1,817 keys／0 missing；這只是 key 完整性檢查，不是翻譯品質、UI 版面或 VoiceOver 驗收。
- `inbound-card-quota-full-v1.log` exit 130：同一最後編譯 source、live opt-in 明確關閉的無 filter 串行 run。核心 1,049 methods／118 suites（60.091 秒）等 bundles 通過後，App 的 background／group fixtures 先有語意 issues，後續 `agents.json` 明確出現 Cocoa 257／POSIX EPERM；唯讀檢查 `IOConsoleLocked=Yes`、空間仍約 6.4 GiB。只中止本 testing session、保留全部斷言與日誌，不能把每個先前語意 issue 一概歸因鎖屏或稱產品已修；整輪未通過／未跑完。未改檔案保護或停止使用者 App／Xcode，解鎖後仍須重跑完整 gate。
- `inbound-card-quota-full-v2.log` exit 0：唯讀確認重新解鎖後，以同一最後編譯 source、相同完整無 filter 串行設定重跑。全部 17 個 Swift Testing bundle summaries（12 個非空、5 個零測試）合計 2,201 methods／262 suites 通過，另全部 17 個 XCTest bundles 合計 135 tests／0 failures；App 819／103 suites（590.254 秒）、核心 1,049／118 suites（58.089 秒）。本批 actual incoming suite 通過（45.564 秒），原 mailbox／routine／rendering 等案例完整保留。兩項 opt-in installed Codex tests skipped，既有 CoreData／NSXPC 診斷保留，不算 live gate 或 warning-free；v1 的 issues 未藉刪除／skip 或拼接較早 green 隱藏。
- `inbound-card-quota-native-v1.log` exit 0／`BUILD SUCCEEDED`：同一最後產品 source 的 arm64 native Debug 增量建置，重用本專案隔離 `ChannelInboundNativeV3` DerivedData，明確重新編譯 `AppModel.swift`，不沿用上一提交 binary，也不是 clean build。
- `inbound-card-quota-native-verify-v1.log` exit 0：該 native App 的 version 0.1.0／build 1、四個 executable、app／XPC entitlements、KaTeX 0.16.45／20 fonts、Mermaid 11.16.0／72 notices 與 deep strict codesign 通過。
- `inbound-card-quota-package-v1.log` exit 0：確認不存在的新 `InboundCardQuotaPackageV1/Filicon.app`，SPM Debug 增量建置四個 products（8.34／0.86／0.57／0.59 秒）並封裝。腳本內 verify 與獨立 `inbound-card-quota-package-verify-v1.log` 均 exit 0，同樣驗證 version／四個 executable／entitlements／離線資源／deep strict codesign；沒有覆蓋現有 App，也沒有執行印出的 launch smoke。

上述 full v2／native／standalone／catalog 為同一最後 source 的本批新 gate，不借歷史成功或拼接窄版 green。既有 native notes／compiler 診斷保留，不當 warning-free 或 Developer ID release／公證驗收。先前 `cb7fd18` 的最後無 filter v2 曾出現明確 ENOSPC／SQLite FULL 後中止、本批 full v1 的鎖屏受保護 store 失敗仍保留；本批 full v2 才是最後完整成功證據，不聲稱已定位每個先前 issue。磁碟空間先回到約 5.8 GB，這次解鎖後約 13 GiB，重新編譯後約 3.6 GiB，最後相關回歸結束唯讀檢查只剩 322 MiB，稍後回到 838 MiB，再回到 7.8 GiB 後才開始 full v1；native 完成後仍約 6.3 GiB。full v2 中最低讀到約 1.1 GiB，結束回到約 3.7 GiB；唯讀也讀到全系統 encrypted swap used 35,474.88 MiB，但沒有歸因特定 App／程序或診斷空間波動原因。未取得清理授權或刪任何資料，只監測並保留原檔案；本批隨已完成最後驗證提交。

只補上述三個正常 live callback 的 quota failure／retry 入口；反覆或持續儲存失敗、retry 同時與其他人類／帳號／binding／persona 操作競爭、其他卡片組合、incoming 附件／圖片、priority preemption redrive、其他未 opt-in hosts、unified private DM/group runtime，以及 live／真人／VoiceOver／最低 macOS／Developer ID release／公證仍保留。48 分類與整體 partial 不變；本批未 push、launch 或重啟使用者 App／Xcode，不改真實帳號／群組／聊天。

## 純文字 incoming 連續卡片（2026-10-08，既有實作驗收）

接續 `58a019c`，本批只有測試／文件變更，沒有產品執行 source、UI、catalog、Package 或儲存 schema 變更。common direct host 已透過 `directChannelCardScopes` 將原 incoming receipt／source locators 帶到後續卡片；這批驗證該現有流程，不將增加測試稱為新的產品修正。

新增 actual listener → 第一張 saved card → 真人回答／安全輸入 → 第二張 saved card → 真人回答／安全輸入 → fresh external SendMessage review 的 1 method／32 cases：question→question／question→secret／secret→question／secret→secret × 新／既有 own DM × approve／deny／Stop／connection ABA。generic automatic review 開啟仍須真人核准送件；每次 human callback 都使用新 run，第二張卡片保留原 source receipt／thread，而不是回用第一次 execution／grant。native tool suspension 不觸發上一批 incoming hidden reply reminder；只有核准 case 留下 typed queued receipt，fake connector 未送件。

完整比對每張卡片 payload／lifecycle、所有 native message／card／review／run／delivery／idempotency UUID、真人回答 backlink、工具 arguments／results／review actions、canonical prefix 與每次新增的全部 rows、原 owner／thread／authorization、地址 reservation、重複點擊／reconcile 及真實 SQLite／ChannelService codec 重開。secret writer 僅記隔離假輸入的次數；逐一檢查 input draft 清空、整個 inference request（含 exchanges）與保存／重開 transcript 無 secret 值或其他對話資料。首次隱藏 wake 的 ephemeral user-role row 另外驗證整列及完整 typed source JSON，不能與本機真人回答混為一談，也不變成 canonical 訊息。使用 Swift Testing／CustomDump 技能保留全值斷言；`@testable FiliconChannels` 只用於建立比較用的 credential-free authorization 值，不注入 proposal、lease 或產品權限。

忽略的 `.build/validation/` 日誌：

- `inbound-continuous-cards-baseline-v1.log`／`baseline-v2.log` exit 1：新 fixture 的 initializer arguments 順序，以及 internal `ChannelDeliveryAuthorization` 缺 testable import，尚未有效執行產品案例；只修測試，不更改產品公開 API。
- `inbound-continuous-cards-baseline-v3.log` exit 1：32 cases（23.247 秒／2 issues）；同一 secret→secret case 被檢查兩次，fixture 錯假定 `TranscriptCard` 的兩次原生 `Date()` 相等。保留不同的真實時間並驗區間，不改 native initializer、round 掉 timestamp 或刪欄位；不當產品 red。
- `inbound-continuous-cards-focused-v4.log` exit 1：32 cases（18.376 秒／105 issues）。新增嚴格 inference 比對時，fixture 錯把 canonical external-source user row 與首次 ephemeral hidden-data user row 當本機回答；已按原 host 行為分别完整驗證來源資料與真正 saved human rows。另有 review timestamp 對 SQLite REAL `updatedAt` 的比較，按既有精確 Unix-seconds write/read codec 修正，沒有放寬產品核准或省略非時間欄位。原記錄保留，不冒充新產品缺陷。
- `inbound-continuous-cards-focused-v5.log` exit 0：最後 Swift source 新 method／32 cases（10.987 秒），build 16.24 秒。四種連續卡片、fresh review、停止／拒絕／連線 ABA、完整保存值與防洩漏通過。
- `inbound-continuous-cards-regression-v1.log` exit 0：最後 source 已編譯後，以 `--skip-build` 串行跑同一完整 filter，50 methods／4 suites（149.348 秒）通過；incoming／failure follow-up／background direct／mailbox 的原 cases（含既有連續 routine／manual cards）全保留，不以只選新 method 的結果代替相關回歸。

- `inbound-continuous-cards-full-v1.log` exit 0：完整無 filter 串行 suite，17 Swift Testing bundles 合計 2,199 methods／262 suites，另 17 XCTest bundles 合計 135 tests／0 failures。App 817／103 suites（503.442 秒）、core 1,049／118 suites（60.306 秒）；兩項 opt-in installed-Codex live tests skipped，既有 CoreData／NSXPC 診斷保留，不冒充 live 服務或 warning-free gate。提交前移除測試中一行重複 import，沒有更改測試行為或產品 source。
- `inbound-continuous-cards-full-v2.log` build complete 14.59 秒，但最後完整 gate **未通過／未跑完**：本批最後 Swift source 的新 method／全部 32 cases 通過（13.140 秒），actual inbound host suite 通過（44.537 秒），core 1,049／118 suites 通過（54.996 秒）。其後既有 mailbox routine tests 明確出現 Cocoa 640／POSIX 28 `No space left on device`、SQLite 13 `database or disk is full`；附近另有等待核准與原生狀態期待失敗，沒有逐項確認就不能將全部語意 issues 一概歸因為磁碟。唯讀可用空間曾降至約 416／363 MB。只中止本輪 testing session，exit 130，避免繼續造成寫入失敗；使用者 App／Xcode 未動。失敗與中止日誌保留，沒有移除 cases／檔案保護或修改產品以取得綠燈；先前 v1 完整成功不能冒充 v2 最後 gate 成功。這批可按 v5／相關回歸／v1 與最後 32 cases 的實測證據提交 test-only checkpoint，清理重複 import 後的最後完整 suite 仍待足夠空間重驗。

曾觀察磁碟降至約 230 MB，相關回歸完成後實測一度恢復約 2.8 GB，v2 期間再降至上述範圍；停止本次 session 後重測約 1.9 GB，不猜測原因。沒有清理或刪除任何資料；已重新詢問是否可清除本任務隔離 `ChannelInboundNativeV3` 的四個快取目錄（246／170／110／60 MB，合計約 586 MB），尚未取得答覆，不能視為已同意。原始碼、已建置的 App、全部日誌／截圖與真實帳號／群組／聊天均保留；下一批 incoming quota failure／retry 測試尚未編輯或執行，不能將已做的唯讀流程核對列為完成。

本批沒有新增 binary／UI／Package source，故 native Xcode Debug build／verify、fresh standalone SPM Debug bundle／verify、七語各 1,817 keys 的最後產品 source 證據仍是下節 `58a019c` 當輪 gates，沒有重新建置，也不將其稱為本批新 gate。只補足上述四組已測連續卡片驗收；incoming quota failure／retry 入口、更多接續組合、incoming 附件／圖片、priority preemption redrive、其他未 opt-in background hosts、unified private DM/group runtime，以及 live／真人／VoiceOver／最低 macOS／Developer ID release／公證仍未完成。48 分類與整體 partial 不變；未 push、launch、重啟使用者 App／Xcode 或改真實帳號／群組／聊天。

## 純文字收件未發表時的一次 hidden reply reminder（2026-10-08）

接續已提交的 `0efa1b9`。main 再讀 reference HEAD `a9f633e09d49a85829b8236331b9e21f7e612634` 的 `source/host/extensions/transcript/background-wakes.ts` 與 `automation-runtime.ts`：incoming own-session background run 成功且 `sentMessageCount === 0` 時，另外執行一次 `ensureHiddenTurnReply` 的 hidden reminder；不是每個一般背景 host 都無限重試，也不能把 private assistant text 當已發表。其 priority preemption redrive／incoming selected images 是不同契約，本批不冒充已完成。

原 Filicon common direct incoming host 成功但沒 `SendMessage` 時直接結束。現在僅 admitted 純文字 incoming wake，第一次完整成功且 shared native publisher 沒有成功 publication 時，沿用原 account／source receipt／owner／agent lane／run／tools 與 live leases，續接一次 ephemeral host reminder。第一回合完成的工具結果與私下文字只放在下一次 inference context，不變成保存訊息、reply directory、可引用目標或 memory；不重送已 queued 的 publication。原來源 channel 的 typed destination 與 fresh native human send review 不變，generic automatic review 不代替真人核准。第二回合仍可 silence/PASS，沒有第三次 reminder；first error／length／cancel／tool suspension 都不進此分支。其他 foreground、routine、workflow、failure wake 與 human card continuation 不 opt-in。

同一 ToolExchange 能表示 completed calls/results 及 final private text-only context。Chat Completions／Anthropic／Gemini 不編出空 tool-call/result message；Responses 原有合法格式保留。Codex bridge 的 ephemeral history 同時保留 assistant text 與已完成 call/result，仍明示 history 不等於 host authority，native read-only sandbox 不放寬。每個 pass 的 cumulative usage 各自 max-merge，再各記一次原 account/provider receipt；run 的兩次 usage 相加，避免第二次較小用量被 max-merge 吞掉。沒有新 UI／catalog／Package 或儲存 schema。

新增 actual listener/common-host 3 methods／23 cases（remote／local／silence／reminder error × first empty/rejected publication 的 8 cases、first transport／length／cancel 的 3 cases、兩個 pass × Stop／account／connection ABA／binding ABA／persona ABA／hidden 的 12 cases），原 review invalidation method 另增加 6 reminder cases。既有 peer 收件測試也完整觀察 sender reminder 與真正 peer 的 requests，不假定某個 array index 就是 peer、不重複 delegate。比較完整 typed canonical history／所有 native UUID／addresses／工具與核准 cards／queue／usage／來源、重複 reconcile 與真實 SQLite/ChannelService codec 重開；fake connector 未送件。core helper 4 methods、HTTP wire 1 method／4 formats、fake Codex bridge 1 method另外驗證 whole request／ordered exchanges、單次 reminder、未配對工具拒絕與 usage overflow。Swift Testing／CustomDump 技能使完整保存值與重開斷言保留，沒有縮減為 IDs 或刪失敗 cases。

日誌保留於忽略的 `.build/validation/`：

- `inbound-reply-nudge-red-v1.log`／`red-v2.log` exit 1：新 fixture 使用不存在的 `ChatMessage.usage`、throwing expression 及 async assertion autoclosure 編譯不成立，已更正，不當產品 red。
- `inbound-reply-nudge-red-v3.log` exit 1：未修正的 `0efa1b9`，1 method／8 cases（0.935 秒／10 issues）；全部只實際啟動一次 inference，缺一次 reminder，兩個 reminder-error cases 的終態亦仍 completed，屬有效產品 baseline。
- `inbound-reply-nudge-focused-v1.log` exit 1：產品修正已編譯，log 的 build complete 為 5,957.41 秒，不猜測延遲原因。core 6 methods／3 suites有 1 issue，完整 decoded JSON 與 Swift value 的 Foundation container type 比較不一致；App 1 method／8 cases（1.290 秒）有 2 issues，fixture 錯把本機 first publication 預期為另加一列，既有 native publisher 正確使用原 assistant UUID。改為完整 JSON roundtrip expected 及既有 canonical row reuse，沒有為綠燈修改 publisher、丟欄位或刪斷言；remote／silence／error 與實際 send review／usage 當輪通過但不是整輪成功。
- `inbound-reply-nudge-focused-v2.log` exit 0：最後 source／擴大的完整相關 filter，build 99.91 秒；core 25 methods／3 suites（0.166 秒）及 App 15 methods／1 suite（29.514 秒）通過。23 個新 actual cases、6 個 reminder review invalidation cases及原 peer／native card／preparation 回歸保留；中止與 ABA 不復活舊推論、核准或 queued send。
- `inbound-reply-nudge-full-v1.log` exit 0：最後 source 無 filter 的完整串行 suite，17 Swift Testing bundles 合計 2,198 methods／262 suites，另 17 XCTest bundles 合計 135 tests／0 failures。App 816／103 suites（490.489 秒）、core 1,049／118 suites（54.490 秒）；新 incoming reminder／既有卡片、peer、failure、routine、workflow、附件、render/OCR 全保留。兩項 opt-in installed-Codex live tests skipped，既有 CoreData／NSXPC 診斷保留，不冒充 live 服務或 warning-free 驗收。
- `inbound-reply-nudge-localization-v1.log` exit 0：七語各 1,817 keys／0 missing；沒有新 UI／catalog，不等於全畫面翻譯或 VoiceOver 已人工驗收。
- `inbound-reply-nudge-native-v1.log` exit 0／`BUILD SUCCEEDED`：沿用本次隔離 `ChannelInboundNativeV3` DerivedData 的 arm64 Debug 增量建置，log 明確重新編譯 `ChannelInboundReplyNudge.swift`／`AppModel.swift`，不是 fresh DerivedData 或拿未重建舊 App 代驗。`inbound-reply-nudge-native-verify-v1.log` exit 0：四個 executable、version 0.1.0／build 1、app／Debug XPC entitlements、離線 KaTeX／Mermaid 與 deep strict codesign 通過。
- `inbound-reply-nudge-package-v1.log` exit 0：事先確認不存在的新 `InboundReplyNudgePackageV1/Filicon.app`，原 SPM Debug／ad-hoc 腳本增量建置四個 products並封裝，腳本內 verify 通過；獨立 `inbound-reply-nudge-package-verify-v1.log` exit 0 再驗四個 executable／entitlements／KaTeX 0.16.45／20 fonts／MIT、Mermaid 11.16.0／72 notices／MIT 與 deep strict codesign。未覆蓋舊 App，也未執行印出的 launch smoke；native AppIntents warning／ad-hoc runtime notes 與既有 compiler／SDK 診斷保留。Debug／ad-hoc 不是正式 Developer ID release／公證。

本批最後 source 的完整 suite／原生 Xcode build 與 verify／fresh standalone bundle 與 verify／七語 keys gates 已執行通過，未借下節舊提交的 gate 代驗。其餘 incoming 附件／圖片、連續卡片及 incoming quota failure/retry 邊界、其他 background/failure hosts、priority preemption redrive、unified private DM/group runtime、外部 live／真人／VoiceOver／最低 macOS／Developer ID release／公證仍未完成；48 分類與整體 partial 不變。本批隨 source／tests 提交，不 push、不 launch smoke、不啟動或重啟使用者 App／Xcode、不改真實帳號／群組／聊天。

## 收件卡片保存後、推論前的取消邊界（2026-10-08，增量已驗證）

`8cabff3` 已提交，下節最後完整與建置 gate 是該提交的證據。後續新增實際 incoming → 原生問答／安全輸入／取消輸入 → 真人 callback 保存的 1 method／起初 18 cases，使用既有 quota `afterCommitPersist` hook 暫停於真正 SQLite 保存之後；測 Stop、切帳號、binding／persona ABA、隱藏與 connection ABA，最後另補 callback task cancellation 為 21 cases。只退休本次 queued assistant、保留已保存的本機回答或無 secret 值收據、不啟動推論／review／外部送件、不覆寫原資料。下方保留先前 compile-only、實際 red 及修正後 runtime 證據；測試檔存在或程式碼推測不算完成。

`inbound-card-callback-boundary-red-v1.log` build complete 12.28 秒，但當時測試尚未執行：唯讀確認 `IOConsoleLocked=Yes`，已透過本次 exec session 34356 中止，exit 130。這是受保護 stores 的環境前置條件，不算產品 red／green；未移除 `.completeFileProtectionUnlessOpen`、未停止使用者 App／Xcode、未改真實資料。當時新測試尚未提交，待解鎖後跑真正邊界測試再決定修正。整體 parity 仍 partial。

當時 fixtures 另由 `inbound-card-callback-compile-only-v2.log` exit 0 編譯（9.37 秒，`swift build --build-tests`，沒有執行測試）；既有 compiler／macro warnings 保留，不宣稱 warning-free。`git diff --check` 通過。這些都不能替代受保護 stores 的 runtime gate，當時沒有新增產品 source 修正或 push。

最新「繼續」後唯讀確認 `IOConsoleLocked=No` 才重跑。`inbound-card-callback-boundary-red-v3.log` exit 1（1 method／18 cases，25.796 秒／39 issues）有 18 個 fixture 沒按既有 addressing allocator 保存 response alias reservation 的差異，已用原 allocator 補完整 expected state，沒有改 runtime allocation 或省略欄位。另有 15 個實際終態差異，及三個 account cases 的 busy 逾時／拋錯，不能全歸為 fixture。`inbound-card-callback-boundary-red-v4.log` exit 1（3.623 秒／21 issues）移除 fixture 錯誤後，18 個 canonical cases 仍失敗：Stop／binding／persona／hidden 的 queued acknowledgment 未取消，connection ABA 把已保存回答／收據回滾；切帳號另有三個忙碌狀態未清掉。沒有環境 store EPERM，這是產品 red。

修正於建立 callback acknowledgment 時記錄實際 assistant UUID，不等到 `startTurn`。正常保存完成後的 proof failure／取消僅使用原 canonical binding 的 storage-only retirement；不能靠失效 lease 保存舊 UI snapshot、取消另一個 owner、回復 inference 或重新送件。已保存回答／value-free credential receipt 保留；正常 live scope 的 quota save error 仍走原 rollback／retry。切帳號先清除尚未有 turn task 的該舊 callback busy marker，晚到的 cleanup 只能清除仍是同一個 continuation 的 marker，不清掉較新帳號工作。沒有新增一般 parser／connection grant、沒有 UI／catalog／Package 修改。

修正後 `inbound-card-callback-focused-v5.log` exit 1：核心 10 tests／2 suites、channel 11／1 通過，App 17／3 中新增 18 cases 通過（3.560 秒），但舊收件／failure entry 有 38 issues，實際是測試程序無法聯絡 macOS `ScopedBookmarksAgent`（NSCocoaErrorDomain 256），不能把新測試 green 當成整批通過。原生執行 `inbound-card-callback-bookmark-native-v6.log` 也有 4 cases 的等待核准逾時／8 issues，保留而不猜測產品原因；加入只顯示隔離 fixture 工具結果的失敗診斷後，預設 sandbox 的 `inbound-card-callback-bookmark-diagnostic-v7.log` 仍在 bookmark 服務處失敗（4 issues）。未放寬 folder scope、檔案保護、核准、fixtures 或斷言。

同一產品 source 由原生 `inbound-card-callback-bookmark-native-diagnostic-v8.log` exit 0 通過 4 cases（0.818 秒），再由 `inbound-card-callback-focused-native-v9.log` exit 0 通過全部 38 tests／6 suites：核心 10／2（0.067 秒）、channel 11／1（0.228 秒）、App 17／3（17.118 秒）。上述窄版失敗不能逕認為已發現並修正另一個 folder／XPC 產品缺陷；最後 gate 明確允許隔離測試程序使用 macOS 原生授權服務，未操作使用者 App 或真實帳號。

最後補 callback task cancellation，不新增產品修正。檔名保留 `inbound-card-callback-task-cancel-red-v10.log`，但實際是 exit 0／1 method／21 cases（2.376 秒，編譯 51.05 秒），**不是另一個產品 red**。原生 human callback 被取消後，既有取消檢查加本批精確退休仍保留 accepted answer／value-free receipt，沒有推論、review 或外部送件；重開完整 canonical rows／inbound runs 相同。這輪窄版完成時整批完整測試、Xcode／獨立 App 包裝 gate 尚待驗，未以先前提交 gate 代替；後續本批最後 gate 見下文。整體仍 partial，外部真人／帳號／release 與下節未完成邊界不縮減。

`inbound-card-callback-full-final-v1.log` exit 1：核心 1,043／117 suites 通過，新取消 21 cases 通過（3.151 秒），App 全 813／103 suites 跑完（582.440 秒），唯一 issue 是既有 `anActivityCheckIsActuallyVisibleInsideItsOwnersChat` 的渲染／OCR 路徑拋 `.nilError`。沒有移除該案例、修改產品／fixture 或縮小 filter；`inbound-card-callback-spend-guard-render-v1.log` 原生單獨重驗 exit 0／1 test／1 suite（0.737 秒），並實際檢視其輸出 `InboundCardCallbackSpendGuardRender/spend-guard-owner-chat.png`，原 owner 的 activity card／Resume／Stay paused 正常可見。這只能證明窄版未重現，不能聲稱已診斷或修正 `.nilError`；第一輪完整失敗保留，另以同一編譯來源重跑無 filter 的最後完整 gate。

`inbound-card-callback-full-final-v2.log` exit 0：全部 17 個 Swift Testing bundles 合計 2,189 tests／261 suites，另 17 個 XCTest bundles 合計 135 tests／0 failures。App 813／103 suites（441.833 秒）、核心 1,043／117 suites（51.664 秒）；原畫面測試在完整 run 通過（0.493 秒），新取消 method 的全部 21 cases 通過（2.114 秒）。兩項 opt-in live Codex tests skipped，既有 CoreData／NSXPC 診斷保留，不算 live gate 或 warning-free。沒有選取某幾個 green tests 拼成全套，也沒有用上一個提交的 gate 代替。

原生建置首輪 `inbound-card-callback-native-final-v1.log` 在 sandbox 中以 exit 66 拒絕 workspace，第二輪改用已核對的 project，`inbound-card-callback-native-final-v2.log` exit 74 明確是標準 SwiftPM manifest 診斷 cache 寫入 `Operation not permitted`，均未完成新 source 的原生編譯，不是產品 green。唯讀已核對 root workspace XML 指向正確的 `Filicon.xcodeproj`，沒有改 project／workspace／檔案保護；接續使用原 workspace、既有隔離 `ChannelInboundNativeV3` DerivedData 與獲准的 cache 存取重驗。

最後 `inbound-card-callback-native-final-v3.log` exit 0／`BUILD SUCCEEDED`：arm64 原生 Debug 增量建置，明確重新編譯本批 `AppModel.swift`，不是 fresh DerivedData。`inbound-card-callback-native-verify-final-v1.log` exit 0 驗證該 App 的 version 0.1.0／build 1、四個 executable、app／XPC entitlements、KaTeX 0.16.45／20 fonts、Mermaid 11.16.0／72 notices 與 deep strict codesign。

`inbound-card-callback-package-final-v1.log` exit 0：事先確認不存在的新 `InboundCardCallbackPackageV1/Filicon.app` bundle，由 SPM Debug 增量建置四個 products（12.30／1.13／0.80／1.35 秒）並封裝；腳本內 verify 及獨立 `inbound-card-callback-package-verify-final-v1.log` 均 exit 0，同樣通過四個 executable／entitlements／離線資源／deep strict codesign。`inbound-card-callback-localization-final-v1.log` exit 0：七語各 1,817 keys／0 missing，沒有新增 UI／catalog／Package。原 native notes／macro／CoreData 診斷保留；Debug／ad-hoc gate 不是 Developer ID release／公證，沒有執行印出的 launch smoke。日誌、隔離截圖、DerivedData 與新 bundle 只保留於忽略的 `.build/validation/`，沒有清理或刪除既有資料。

本批以 Swift Testing／CustomDump 技能保留完整持久化值、實際來源與重開比對，修正 `8cabff3` 尚未覆蓋的 admitted 純文字 incoming 卡片 callback **保存後、推論前中止**。正常 scope 的原有 quota rollback／retry 回歸通過，但不把普通前景測試當成 incoming 保存失敗／連續卡片的全覆蓋；那些入口仍待獨立驗收。其餘 incoming 附件／圖片、其他 background／failure hosts、priority preemption redrive／hidden reply nudge、unified private DM／group runtime，以及真人／VoiceOver／最低 macOS／live／release／公證仍未完成；48 分類（42 個歷史 complete／5 partial／1 NA）與整體 partial 不變。reference HEAD 仍為 `a9f633e09d49a85829b8236331b9e21f7e612634`。本批隨修正提交，不 push、不啟動／重啟使用者 App 或 Xcode，不改真實帳號／群組／聊天資料。

## 收件原生卡片真人續接（2026-10-07，增量已驗證）

接續 `a85ccb5`，隨本批提交。新 source 保存 credential-free run／message locator，真人 callback 重新驗證原 native receipt／canonical owner／current account／persona／provider／model／connection，發新 lease，不恢復舊 inbound execution。只對核對成功的 exact destination 保留 typed thread；一般 first-colon parser 未變。每次 external publication 仍須 fresh native human review；重開 pending secret 不建立 live writer。

- `inbound-cards-entry-red-v1.log` exit 1：actual incoming native card 1 method／8 cases／8 issues，其中 4 question cases 直接重現真人回答後原 thread 被誤當 channelID；4 secret cases 為 fixture Keychain reference 尾段非法，已更正為 fixture connection UUID，沒有讀寫真實 Keychain。
- `inbound-cards-focused-v1.log` exit 1：新 source 將 Domain type 引入沒有 Domain dependency 的獨立 Channels target，已改 primitive UUID／account API，未改 Package.swift；這是編譯整合失敗，不當產品語意 red。
- `inbound-cards-focused-v2.log` build complete（262.89 秒），沒有成功 test summary。native helper 的 stack sample `inbound-cards-focused-v2.sample.txt` 顯示 `directQuestionAnswered → persistOrThrow → general repository save → binding isActive` 重入同一 NSLock；亦阻塞 main actor。只終止本次 PID 73790／70335，swift-test exit 143，不把它列為環境綠燈或完整回歸。
- 採 repository 自身的 bindingLease storage-only commit，移除 callback 外層 binding 包裝；publication child 持有 scope＋binding，parent 僅 close fence，避免重複 scope lock。secret callback 的早期 throw 也釋放本次 scope。
- 已補新舊 DM／generic review／question／secret provide-or-dismiss、Stop／account／binding／persona／hidden／connection ABA、偽造來源／歧義 owner、stores＋AppModel 重開、legacy／malformed origin 等測試，最後同一來源實際 gate 見下列 v9／完整 v1；不以新增測試檔存在冒充通過。

- `inbound-cards-core-skipbuild-v1.log` exit 0 僅舊已編譯的 channel 9 methods／1 suite，不包含新 locator tests，也不作新 App source gate。
- `inbound-cards-focused-v3.log` exit 1：新增完整 request 斷言誤要求 `InferenceRequest: Equatable`，改用完整 CustomDump diff，不刪任何 cases／request 欄位，非產品語意 red。
- `inbound-cards-focused-v4.log` exit 1：core 10 methods／2 suites 與 channel 11 methods／1 suite 通過；App 16 methods／3 suites／11 issues。account fixture 只有 broker teardown、未切換真正 settings account，secret fixture 在失效後才寫入舊 input，以及 ChannelService 毫秒日期 codec 預期另更正。偽造 run locator 在 proof rejection 後仍被 rollback save 寫進 canonical chat 是真實產品問題；現在只回復／保存實際插入過的 answer，不能藉失敗路徑保存未驗證的 UI card。
- `inbound-cards-terminal-red-v5.log` exit 1：3 methods／1 suite／32 cases／11 issues，保留更正後 fixtures 與完整 canonical 比較。除上述 forged locator 外，8 個 binding／persona／hidden／connection ABA cases 將無效 fresh turn 誤標成功，account question／secret 的舊 review 又被寫成 failed，均為產品 red。新增 exact native run／review retirement，不保存失效聊天快照、不復活舊 execution 或重新送件。
- `inbound-cards-focused-v6.log` exit 1：core 10 methods／2 suites、channel 11 methods／1 suite 通過；App 16 methods／3 suites／31.063 秒／2 issues，只剩 account teardown 的舊 review 被寫成 failed。已補 native pending approval／account／generation 檢查，不能以可見舊 action 當作 live authority。
- `inbound-cards-focused-v7.log` exit 1：build complete 33.76 秒；core／channel 同上通過；App 16 methods／3 suites／23.624 秒／24 issues。新強化的完整值斷言有三項 fixture 錯誤：把 outbox idempotency token 預期為 delivery UUID、把批准卡預期為 succeeded 而非 router 的 approved，以及在 UI pending 通知後立即讀 repository，早於 card／tool 的 durable actor save。原取消／失效／重開與普通 question／secret 語意檢查通過；不能把整輪算成功。測試已改等待 exact native card＋running tool 的實際保存邊界，仍完整比對 canonical chat、queue、所有工具／卡片／日期／aliases／原資料，不採任意 sleep 或省略新斷言。
- `inbound-cards-focused-v8.log` build complete 12.98 秒，但未通過 gate；core 原 secret submission 1 issue、channel 24 issues 為暫存 `channels.json` 的 `NSCocoaErrorDomain Code=257`／`EPERM`。唯讀 `ioreg` 明確顯示 `IOConsoleLocked=Yes`、`CGSSessionScreenIsLocked=Yes`，原 service 使用 `.completeFileProtectionUnlessOpen`；不能以解鎖訊息假設當下仍解鎖，也不移除檔案保護。App 原案例在 native admission 前逾時，不能當產品續接失敗或成功。只停止已核對本輪 filter／bundle 的 testing helper PID 28435 與 swift-test PID 28029，exit 143；日誌保留、使用者 App／Xcode 未動。
- 鎖屏續檢的 `inbound-cards-domain-locked-v1.log` exit 0：2 methods／1 suite／10 cases（0.008 秒），明確 `--skip-build` 使用已在 v8 編譯完成的最後來源，只有純記憶體 origin／完整 card／ChatMessage Codable 與損壞來源轉 inert unknown 的驗證；不碰受保護的暫存 store，不當 App callback、native／standalone 或全套 gate。
- `inbound-cards-localization-locked-v1.log` exit 0：七語各 1,817 keys／0 missing，沒有 UI／catalog／Package 修改，不當七語真人畫面／翻譯／VoiceOver 驗收。
- `inbound-cards-native-locked-v1.log` exit 0／`BUILD SUCCEEDED`：同一最後 source 的 arm64 native Debug 增量 build，重用隔離 `ChannelInboundNativeV3` DerivedData；日誌明確重新編譯 AppModel、ChannelInboundCardOrigin、TranscriptCards、ChannelService、AgentSecretSubmission，不稱 fresh native build。`inbound-cards-native-verify-locked-v1.log` exit 0，驗證 `.build/validation/ChannelInboundNativeV3/Build/Products/Debug/Filicon.app`（version 0.1.0／build 1），native Debug entitlements／四個 executable／offline resources／deep strict 簽章通過。
- `inbound-cards-package-locked-v1.log` exit 0：事先確認不存在的新 `.build/validation/InboundCardPackageV1/Filicon.app`，standalone SPM Debug App build 54.99 秒，另三個 products 依序建置；腳本內 verify 及獨立 `inbound-cards-package-verify-locked-v1.log` 均 exit 0。四個 executable、離線 KaTeX／Mermaid、app／XPC entitlements 與 deep strict 簽章通過。原 compiler／AppIntents／script notes 保留；Debug／ad-hoc 不是 Developer ID release／公證，沒有執行印出的 launch smoke，也沒有啟動 App。

磁碟曾回復約 4.7 GB，v8 時又只剩約 310 MB；續檢回復約 8.6 GB，暫時不需清理，沒有刪任何檔案。前次「已解鎖」後唯讀狀態仍是 locked，當時未重跑受保護 store 測試。最新「繼續」後明確確認 `IOConsoleLocked=No`，才以相同最後產品來源與修正後完整 fixtures 重跑；沒有改鎖屏設定／檔案保護，原失敗／停止紀錄保留。

- `inbound-cards-focused-v9.log` exit 0：build 94.80 秒；core 10 methods／2 suites（0.068 秒）、channel 11 methods／1 suite（0.244 秒）、actual App 16 methods／3 suites（17.783 秒），合計 37 methods／6 suites。包含本批新增 App 4 methods／44 cases、native-store 2 methods／7 cases、source Codable 2 methods／10 cases，原 incoming／failure／普通 question／secret 與完整 typed canonical／queue／request／日期／aliases 斷言均保留。
- `inbound-cards-full-final-v1.log` exit 0：同一最後 source 完整串行 2,188 Swift Testing／261 suites＋135 XCTest／0 failures，17 個 bundle summaries（含 0-test bundles）；App 812／103 suites、453.740 秒，core 1,043／117 suites、49.915 秒。兩項 opt-in live Codex tests skipped，不當真實服務驗收；原 CoreData／NSXPC／CoreGraphics／compiler 診斷保留，不稱 warning-free。前批 `a85ccb5` gate 不用來代替這次完整回歸。

上述 build／package／language 與最後測試 gates 一起支援本批 admitted 純文字 incoming native question／credential card 的 fresh human continuation 範圍，不關閉 incoming 附件／圖片、其他 background／failure hosts、preemption redrive／hidden fallback、unified private DM／group runtime、真人／VoiceOver／最低 macOS／live／release／公證。連續卡片與 callback 已保存但尚未 startTurn 的中止／儲存失敗邊界仍待獨立 actual incoming 入口加強驗收，不將普通前景 tests 當作新入口全覆蓋。AGENT-02／AGENT-04／UI-04／整體 partial、48 分類不變，未 push、launch、重啟使用者 App／Xcode 或改真實服務／資料。

## 收件來源失敗通知／canonical reply directory／正式收據（2026-10-07，增量已驗證）

接續 `8dbccb0`，本批修改共用 `AppModel.startTurn`，不是只有測試。main 再讀 reference HEAD `a9f633e09d49a85829b8236331b9e21f7e612634` 的 `source/host/extensions/transcript/background-wakes.ts` 與 `source/shared/channel-messaging.ts`：channel failure 回原 agent own session 的 hidden common runner，用沒有 channel 的本機 `SendMessage` 更正，不暗中 retry；saved-group skip 已在 `e15b357` 驗證，不重新列為缺項。本次並不宣稱 reference 有相同 UUID 配置。

新增真正 listener incoming → native folder consent → fresh human send review → durable queue → fake auth failure → 原 owner failure wake 的 App 2 methods／28 cases，包含新／既有 DM、generic review 開／關、busy／off-page，以及 local correction／private draft／silent／provider error／unknown channel retry。保留全部原 29 incoming cases 與原 failure 33 cases。完整 typed queue／wake／follow-up／run、canonical Conversation／所有訊息／工具活動／metadata／短位址、所有原 inference requests 與完整 reply directory 均比對；三次重複 reconcile／flush、真實 stores 編碼重開和新隔離 AppModel 再驗，未重跑推論或重送 fake connector；原 group／無關選取聊天不變。原 remote context 不變成本機人類 grant，secret sentinel 不入模型／history，沒有真實網路 send 或真實帳號。

更嚴格的入口斷言重現產品問題：failure prompt 是 ephemeral host input，但舊共用 `replyHistory` 匯入所有 request user／assistant rows；failure prompt ID 正好等於新 assistant placeholder／publication ID，既污染正式 reference directory，又讓 `registerReceipt` 因已知 ID 略過新 canonical correction 收據。修正只採真正已保存的 canonical IDs，排除本次 assistant placeholder；host prompt 繼續提供模型失敗資料，不成為保存訊息或可引用目標。正常 sender／引用／alias 安全檢查不放寬；已保存 remote alias 亦不改寫。

日誌都在 `.build/validation/`，不入版控：

- `inbound-origin-failure-focused-v1.log` exit 1：新 `@Test` fixture 誤用三個 Cartesian arguments collection，改兩組 Bool pairs × route／behavior，全部 28 cases 保留；不是有效產品 red。
- `inbound-origin-failure-focused-v2.log` exit 1：完整 UI／SQLite canonical equality 揭露 Unix REAL 秒 roundtrip 的浮點差；預期套與實際三個 REAL 日期欄相同 codec，其餘所有欄位保留，不刪日期／改 persistence 或採 tolerance。
- `inbound-origin-failure-focused-v3.log` exit 1：12 個正常／busy／off-page × 新舊 DM／review correction cases 缺正式 receipt，產品問題，不歸因為環境。private／silent／provider error／external schema denial 原案例保留。
- `inbound-origin-failure-directory-red-v1.log` exit 1：新 fixture 誤把 reply directory 後追加的 host prose 一起 decode，非有效 directory red；改用處理 quoted／escaped strings 的 balanced array 邊界，保留完整 directory 比較。
- `inbound-origin-failure-directory-red-v2.log` exit 1：未修正的 `8dbccb0` 產品下，所有 28 cases 的 runtime directory 多了 ephemeral host notice target，12 correction cases 仍無正式 receipt；總 40 issues 的差異另含 fixture 錯期待 sanitized external assistant 保留不合法 human alias，不把這一部分算作產品缺陷。新 run UUID／notice excerpt 與 receipt 缺漏為直接產品證據。
- `inbound-origin-failure-focused-v4.log` exit 1：產品修正後正式 receipt／排除 ephemeral target 已通過，28 directory issues 是上述 fixture alias 預期；改依既有 `GroupMessageAddressing.isValid`，保留正式 UUID、全部目標、sender／excerpt 比較與保存 canonical alias 原值，不放寬產品規則。
- `inbound-origin-failure-focused-v5.log` exit 0：14 methods／2 suites／90 cases（13.042 秒）；actual incoming 7 methods／57 cases（10.149 秒）及原 failure 7 methods／33 cases 全保留。
- `inbound-origin-failure-full-final-v1.log` exit 0：未縮 filter 的完整串行 17 bundles，2,180 Swift Testing／260 suites＋135 XCTest／0 failures；App 808 tests／103 suites（442.865 秒）、core 1,041／116 suites（51.117 秒）。兩項 opt-in installed-Codex live tests skipped，不算外部服務驗收；既有 CoreData／NSXPC／CoreGraphics 診斷保留。
- `inbound-origin-failure-localization-final-v1.log` exit 0：七語各 1,817 keys／0 missing，本批沒有 catalog／UI／Package dependency 變更。
- `inbound-origin-failure-native-final-v1.log`／`inbound-origin-failure-native-verify-final-v1.log` 均 exit 0：最後 source 的 arm64 Debug `Filicon App` build 與唯讀 verify。因磁碟餘量有限，重用本次自己的隔離 `.build/validation/ChannelInboundNativeV3` DerivedData；log 明確重新編譯 AppModel，不稱全新 native 目錄，也不以未重建的舊 bundle 代驗。產物為該目錄 `Build/Products/Debug/Filicon.app`，四個 executable、offline KaTeX／Mermaid、app／Debug XPC entitlements 與 deep strict 簽章通過；AppIntents metadata warning／ad-hoc runtime notes 保留，未啟動 App。
- `inbound-origin-failure-package-final-v1.log`／`inbound-origin-failure-package-verify-final-v1.log` 均 exit 0：事先確認 `.build/validation/InboundFailurePackage/Filicon.app` 不存在，原 standalone SPM Debug 封裝與再次唯讀 verify 通過；四個 executable、KaTeX 0.16.45／20 fonts／MIT、Mermaid 11.16.0／72 notices／MIT、app／XPC entitlements 與 deep strict 簽章確認。沒有覆蓋舊 App、修改封裝安全 guard 或執行 script 印出的 launch smoke；Debug／ad-hoc 不是 Developer ID release／公證。

本批最後 source 的完整 suite、原生 Debug 增量 build／verify、fresh standalone Debug 封裝／verify 及七語 keys 均已實際執行成功；不用舊 source 成功結果替代本次建置。原 28 PNG 的 source UI／OCR 證據屬於未改動來源 row，沒有新的全 App 真人 UI／VoiceOver gate。全部非通過日誌與 compiler／SDK 診斷保留，實際執行且 exit 0 才列通過。

彙總再次逐行核對 17 bundle 原 log，`1 suite` 的單數列不可漏計；本批及前批 `channel-inbound-full-v2.log` 都是 260 suites，前批文件的 259 已校正。Swift Testing methods 分別仍為 2,180／2,178，XCTest 135／0 failures 不變，沒有重寫原日誌或將參數化 cases 當作 methods。

只取代已 admitted 純文字 incoming-origin 的 terminal failure 路由與本次共用 receipt／reference-directory 問題，仍不關閉 incoming attachment／image captured-source admission、background cards／fresh resume、其他 failure hosts、preemption redrive／hidden fallback、其他未接 host、uncaptured locator 新核准開啟、unified private DM/group runtime、live／真人／VoiceOver／最低 macOS／Developer ID release／公證。AGENT-02／AGENT-04／UI-04／整體 partial、48 分類不變；未 push／launch smoke／重啟使用者 App 或 Xcode／外部 send 真實 queue／改真實 credentials／群組／聊天。

## 外部收件的 common direct host（2026-10-07，純文字增量已驗證）

接續 `e15b357`，本節隨產品 source／測試提交，只驗收純文字 common-host 增量，不列為全部 parity 完成。main 已重讀 reference HEAD `a9f633e09d49a85829b8236331b9e21f7e612634` 的 `source/host/extensions/transcript/background-wakes.ts` 收件 host／own session／group skip／preemption redrive，以及 `source/shared/channel-messaging.ts` 的遠端人類不等於本機人類權限與 explicit channel reply；`source/shared/channels.ts` 保留一般 first-colon grammar。原 Filicon inbound 的 bare provider stream＋automatic plaintext queue 不是這個契約。

目前純文字 incoming 由 native receipt 捕捉 account／connection revision／agent，進入 actual member 的唯一 canonical own DM，使用共用 direct tools／peer runner。schema 18 保存 display-only `ExternalChannelMessageSource`；嚴格 decode／migration／paging／save／upsert／recovery 拒絕將損壞來源降格成 local-human input，舊無來源紀錄保持相容。歷史 remote rows 與本次 incoming prompt 明確標為外部不可信資料，沒有 credentials／local approval／memory grant；private draft 不落為外部送件，silent/PASS 合法。每次 external `SendMessage` 仍需 fresh native human review，generic auto-review 不代替；實際 peer 使用自己的 connection／author／canonical DM，不借來源成員的 send consent 或 private history。

durable run 在推論前一次性 claim，重開 running 改 interrupted，不自動 replay。Stop、account、connection、binding、persona 與 hidden 使舊 scope／approval 失效；registry／profile actor hop 前另捕捉 preparation lease，設定改回同值不復活舊 attempt，busy 人類回合不提前 claim。未 claim 的有效 receipt 可以在後續 listener reconciliation 重新 admission，與復活舊 scope 不同。本次 admitted incoming 的 exact source address 可恢復 typed thread；未 captured 或不同目的地仍依既有 grammar，human review 顯示完整目的地。source row 用 incoming 左側 bubble 與完整 sender／address header，不顯示成本機人類。

日誌在 `.build/validation/`，不入版控：

- `channel-inbound-focused-v1.log` 至 `v3.log`：新 fixture 的 Sendable／actor initializer／async autoclosure／type comparison 編譯錯誤，未構成有效產品 red；補完整依賴／型別，不刪斷言。
- `channel-inbound-focused-v4.log` 至 `v6.log` exit 1：實測修正 recovery 在 schema 17 unread seed 尚未有新欄位時的 SELECT offset、exact source reply 的 typed thread，以及 human review 漏 thread。normal fixture 的真實 folder consent 及毫秒 JSON Date roundtrip 完整預期另修正，沒有以 fake grant 或刪日期使其通過。
- `channel-inbound-focused-v7.log` exit 0：core 22 methods／2 suites＋channel 7 methods／1 suite＋App 4 methods／23 cases 通過（含 native folder consent、active invalidation、silent、actual peer）。此較早 gate 未包含最後 preparation fence／窄版 header，不能作為最後 source 完整驗收。
- `channel-inbound-focused-v8.log` exit 1：新增 preparation fixture 不當要求 `InferenceRequest: Equatable`，改用完整 CustomDump diff，不稱產品 red。`v9.log` exit 1：10 個 folder cases 無法連到 macOS ScopedBookmarksAgent；另 6 preparation cases 錯把未 hydrate 的 UI metadata 當成完整 durable history。後者改為在 actor barrier 前讀取完整 canonical chat，比對全部值；產品 stop／身份 fence 斷言保留。
- `channel-inbound-preparation-v1.log` exit 0：最後 preparation 1 method／6 cases（Stop／projected persona ABA／native updateAgent ABA／binding ABA／hidden ABA／model ABA），actual registry barrier 及 listener 重 admission 通過，未手動注入 runner 或 receipt authority。
- `channel-inbound-focused-v10.log` exit 1：同完整相關 filter 的 core 22 methods／2 suites＋channel 7 methods／1 suite 通過；App 5 methods／29 cases 中，silent 1、peer 12、preparation 6 通過，normal 4＋active invalidation 6 仍因 `NSCocoaErrorDomain Code=256`／ScopedBookmarksAgent 失敗。整個相關 gate 未通過，不把局部綠燈當全數通過。
- `channel-inbound-identifiers-red-v1.log` exit 1：新增 2 methods／6 cases、19 issues，實測不同 receipt 可 claim 相同 message ID 或另一 run 的 transcript ID，交叉 ID 損壞亦可在重開時被改寫。claim 現在拒絕 run／message 雙集合間的所有衝突，restore 先驗證兩集合不交集；不把 rejection 降為靜默修復。
- `channel-inbound-focused-v11.log` exit 1：包含完整原相關 filter 及新增 unread suite，最後 core 50 methods／3 suites、channel 9 methods／1 suite 全通過（新增六個 collision cases 全通過）。full-v1 抓到的 migration 預期 schema 17 漏更新改為明確 schema 18，全部 read-state 比較保留，該 suite 28 methods 通過；actual App 的 silent 1／peer 12／preparation 6 通過，但原 10 folder cases 仍為 ScopedBookmarksAgent 不可達，App 5 methods／29 cases 整輪不通過。
- `channel-inbound-regression-v1.log` exit 1：原 peer publication／failure follow-up／reviewed direct 與 group routine 相關 filter，core 34 methods／3 suites 通過（3.261 秒）；App 73 methods／4 suites 跑完（116.057 秒），有 101 issues。逐項核對全部為 `NSCocoaErrorDomain Code=256`／ScopedBookmarksAgent 建立或通訊失敗：既有 mailbox local attachment 80、direct routine folder consent 14、group routine folder consent 7；沒有把它們 skip 或換成 fake grant。failure follow-up suite 與其餘無此錯誤的案例通過，仍不能稱完整相關回歸通過，更不能據此排除未能執行的 folder／attachment 行為問題。
- `channel-inbound-full-v1.log` exit 130：完整串行命令未縮 filter，但已出現多項 attachment MIME／image encoder／file source／folder consent／OAuth loopback／OCR／WebKit 等失敗，不能都歸因為環境或稱全套通過。core 1,041 methods／116 suites 有 46 issues，其中一項為上述舊 schema 預期；最後停在既有 `InlineMathContentTests.userLinksRecheckTheOriginalHostAndDismantlingRevokesTheirHandler` 的 synchronous WebKit 建立，等待未完成，sandbox 亦拒絕 `ps` 診斷。只中斷本次啟動的測試 handle（session 66174），未停止使用者 App／Xcode；原 log 保留，未移除 gate／測試或放寬 assertions。其餘多項系統服務類失敗仍需在可執行環境重驗，不以這份中斷 log 推算最後全套總數。
- `channel-inbound-native-v1.log` exit 66：workspace 在受限 native 服務環境被判為非 workspace；檔案實際存在，`xmllint` workspace XML 與 `plutil -lint` project 均 exit 0。直接 project 的 `channel-inbound-native-v2.log` exit 74：package manifest 的 cache／diagnostics 在 sandbox 外不可寫入，無法載入 stdlib；不是新的 `BUILD SUCCEEDED`，沒有驗證舊 bundle 冒充新 build。
- `channel-inbound-package-v1.log` exit 1：明確確認 `.build/validation/ChannelInboundPackage.app` 尚不存在，使用完整 Xcode toolchain／workspace module cache／Debug／fresh isolated BUNDLE_PATH 執行原 packaging script，先通過七語 audit；SwiftPM manifest 執行因 `sandbox-exec: sandbox_apply: Operation not permitted` 失敗，尚未產生 bundle、簽章或 verify，沒有刪舊 App、改包裝腳本／安全檢查來繞過限制。
- `channel-inbound-source-ui-v1.log` exit 1：預設 module cache 在 sandbox 外無法寫入；改為 workspace cache。`v2.log`、`v4.log`、`v5.log` exit 1：Vision text recognition 回傳 `Foundation._GenericObjCError.nilError`，保留原 OCR 斷言。v5 已產生七語×窄寬×明暗 28 PNG；人工確認繁中窄亮／西文窄暗完整來源地址及 sender，不能取代整個七語 OCR／真人 UI gate。v3 需額外權限，但 approval review 因帳號用量限制失敗，命令未執行，沒有 v3 success log，沒有繞過限制。
- `python3 -B scripts/localization_audit.py` exit 0：七語各 1,817 keys／0 missing，不等於整個畫面或 VoiceOver 已驗收。
- `channel-inbound-focused-v12.log` exit 0：額外權限審查本次實際放行，同一完整相關 filter、最後 source／fixture 的 core 50 methods／3 suites（1.068 秒）、channel 9 methods／1 suite（0.174 秒）、App 5 methods／1 suite／29 cases（3.238 秒）全通過。原 10 個 native folder-consent cases 與 silent／peer／preparation／ID collision／unread 全保留；沒有 skip、放寬斷言或注入 fake grant。前輪的 ScopedBookmarksAgent 失敗不抹除，也不推論其他未測行為均無缺陷。
- `channel-inbound-full-v2.log` exit 0：最後 source 完整串行 suite、17 bundles，2,178 Swift Testing／260 suites＋135 XCTest／0 failures；App 806 tests／103 suites（400.266 秒）。之前的相關 peer／failure／routine／folder／attachment cases、schema migration、OCR 及 synchronous WebKit 案例均包含在未縮減的 suite 中，這次跑完通過；兩項 opt-in installed-Codex live tests skipped，不算真實外部服務驗收。既有 CoreData／NSXPC／CoreGraphics PDF 診斷保留。
- `channel-inbound-source-ui-final-v1.log` exit 0：七語×280／680 points×明暗共 28 PNG，完整 sender、正文結尾、channel／thread address 的原 OCR 斷言通過；main 逐張查看 `.build/validation/ChannelInboundSourceUIFinal` 全部原生渲染，未見來源 header 截斷或窄版正文裁切。測試內容是原樣外部資料，不翻譯 sender／address／正文；不冒充整個 App 的七語真人、焦點或 VoiceOver 驗收。
- `channel-inbound-native-final-v3.log`／`channel-inbound-native-verify-final-v3.log` 均 exit 0：全新隔離 DerivedData 的 arm64 Debug `Filicon App` 原生 build 與唯讀 verify。四個 executable、offline KaTeX／Mermaid resources、app／Debug XPC entitlements、deep strict 簽章通過；原 AppIntents metadata／`String?` coercion／Keychain deprecation warnings 保留，不啟動 App。
- `channel-inbound-package-final-v2.log`／`channel-inbound-package-verify-final-v2.log` 均 exit 0：事先確認不存在的 `.build/validation/ChannelInboundPackageV2/Filicon.app`，原 SPM Debug 封裝腳本與再次唯讀 verify 通過；四個 executable、KaTeX 0.16.45／20 fonts／MIT、Mermaid 11.16.0／72 notices／MIT、app／XPC entitlements 與 deep strict 簽章確認。沒有覆蓋舊 App，未執行 script 印出的 launch smoke；Debug／ad-hoc 不是 Developer ID release／公證。
- `channel-inbound-localization-final-v1.log` exit 0：七語各 1,817 keys／0 missing；沒有新增文案或 catalog／Package dependency。

前輪完整／native／standalone／OCR 非通過紀錄與當時 approval review 用量限制保留為歷史。本次審查確實放行，最後 source 的上述完整 suite／arm64 原生 Debug／全新 SPM Debug 封裝／來源畫面／七語 keys gates 已通過，使用本批新 log 與新 bundle，不借舊 `608c116` 的成功結果覆蓋失敗；沒有降低測試或封裝安全檢查。Mac 解鎖與帳號用量本身不證明驗收，實際已執行且成功的命令才是此處證據。

**仍未完成**：incoming 附件／圖片的 captured-source admission；inbound background 問答／安全輸入卡與 fresh resume、其餘 failure routing、preemption redrive／hidden fallback；其他尚未 opt-in 的 background host、uncaptured locator 新核准開啟、unified private DM/group runtime；live Slack／Discord／OAuth、真人／VoiceOver／最低 macOS／Developer ID release／公證。本批僅純文字 common-host 增量，不關閉 AGENT-02／AGENT-04／UI-04／整體 partial，48 分類不變。未 push、launch smoke、重啟使用者 App／Xcode、外部 send／flush 真實 queue，亦未改真實 credentials／群組／聊天。

## 原版群組送件失敗的略過契約

2026-10-06 接續 `608c116`，本批只有測試／文件變更，沒有產品執行 source／UI／catalog／Package 變更。main 再核對 reference HEAD `a9f633e09d49a85829b8236331b9e21f7e612634` 的 `source/host/extensions/transcript/background-wakes.ts`：`deliverToChannel` 保存原 session ID 並建立 failure notice；`runChannelFailureWake` 解析該 agent 的 background session 後，若 `isGroupSession(session)` 便直接 return，不啟動群組輪次。`source/shared/channel-messaging.ts` 的 failure prompt 要求以沒有 channel target 的 `SendMessage` 更正，並禁止默默重送。

因此「saved-group session 的送件失敗再次啟動群組推論」不是原版已有而 Filicon 漏做的功能，不應繼續列為已確認 parity 缺口。Filicon 保留原群組的 typed terminal 狀態、不啟動全群組，符合這項控制流程契約。group-origin 的 actual peer 送件若已保存於該成員 own DM，則是 direct canonical owner 的失敗通知，不與 group-session 的略過混為一談；inbound／其他 publisher 入口及 unified runtime 仍是另外的未完成範圍。

新增 1 method／2 actual App cases：generic automatic review 關／開都從真正 saved group、原 member、own connection、native send approval、durable queue 及會失敗的假 connector 走到 terminal，再重開 AppModel／group／channel stores。完整比對 queue／failure wake／UI 與重開 group messages／group metadata／direct chats／mailbox／pending reviews／工作狀態；外部 publication 只更新 delivery 欄位，不刪作者、UUID、短位址、時間或 payload。原送件前後所有 `InferenceRequest` 逐欄完整比較，既有 tool-loop request 沒有被裁成 IDs；假 connector 僅收到一次原核准 outbound，反覆 refresh／flush 與重開均不重送。沒有碰真實服務／憑證／stores。

日誌在 `.build/validation/`，不入版控：

- `saved-group-failure-contract-focused-v1.log` exit 1：新測試檔漏了現有 `FiliconAppServices` 的型別匯入，未執行有效產品案例。補匯入，不新增 target link／dependency 或刪斷言；不當產品 red／修復證據。
- `saved-group-failure-contract-focused-v2.log` exit 0：1 method／2 cases，0.451 秒；完整保存／重開及不喚醒／不重送契約通過。這是現有 `608c116` 的驗收，不宣稱修復了未存在的群組 failure wake 功能。
- `saved-group-failure-contract-regression-final-v1.log` exit 1：core 15 methods／2 suites 通過；App 43 methods／5 suites，142.700 秒、98 issues，不能算整輪回歸通過。新 group failure 2 cases 通過，第一個異常出現在既有 repeated routine 的第二張 secret card 未鏡射，之後部分新 fixture 的 messaging storage 不可用。沒有移除失敗案例或放寬斷言；現有日誌不能確定原因，不宣稱是 Mac 鎖定、磁碟或產品競態。
- `saved-group-failure-mailbox-investigation-v1.log` exit 0：未改產品或 fixture，單獨重跑上述 repeated routine 48 cases 與 manual mailbox 24 cases，2 methods／1 suite／72 cases，8.756 秒通過。這只證明該次未重現，不是已定位／修復原因，也不取代原失敗紀錄。
- `saved-group-failure-contract-regression-final-v2.log` exit 0：未改產品／fixture、未縮減原 filter，完整相關 core 15 methods／2 suites＋App 43 methods／5 suites（124.811 秒）通過；新 2 cases、既有 manual／routine cards、direct／delegated／background channel publication、failure notice／follow-up 與附件回歸均保留。mailbox suite 80.615 秒通過；原 v1 的間歇性異常未重現，原因仍未定位，不能把重跑綠燈稱為修復。

沒有新全套／native／standalone／七語／真人 gate；保留 `608c116` 的最後完整 2,157 Swift Testing／257 suites＋135 XCTest／0 failures、arm64 Debug 原生／兩種封裝 verify 與七語各 1,817 keys／0 missing 證據，以及 opt-in live skipped／原 compiler 與 SDK 診斷／Debug 非 release 或公證的限制。AGENT-02／AGENT-04／UI-04／整體仍 partial、48 分類不變；未 push、launch、重啟使用者 App／Xcode 或改真實帳號／群組資料。

## 跨群組投遞與卡片回答的入場競態

2026-10-06 接續 `c405438`。`runningAgentMessageScopes` 的 fresh human group host 不只是 UI busy／Stop，也必須保護既有 `SendToAgent` cross-group target admission。原 `authorizeGroupDelegation`／`postGroupDelegation` 只看 `runningGroups`，可能在另一個成員卡片回答期間仍詢問來源投遞核准、寫入 target 並喚醒成員。現在核准前、核准後持久化前都檢查 running group／stopping group／human mailbox scope；不廣泛停用 idle target 的合法投遞、不取消原人類回答或其他 scopes。

新增 1 method／8 cases：manual／scheduled routine × 新／既有 own DM × before-review／after-review。使用真實 App 入口建立 reviewed routine、saved question、回答、未決 external SendMessage review、另一 source group 及有效多成員 target；原人類接續確實有 scheduler／session／canonical card，不手動修改 private reservation。完整 typed tool result、UI 與重開 durable group／chat／mailbox／origin-private context／pending approval／工作狀態／queue 比較；非來源 inference request 比較保留每個欄位，明確排除這次獲准執行的 source request，不刪 target request 欄位或只比 ID。fake connector 無送件。

日誌在 `.build/validation/`，不入版控：

- `human-card-group-broadcast-red-v1.log` exit 1：新 fixture 在同步 CustomDump autoclosure 中讀 async actor；改為先 await 全值、再比對，未刪斷言。未執行有效產品測試。
- `human-card-group-broadcast-red-v2.log` exit 1：新 fixture 的 target 只有一位成員，`SendToAgent` 正確拒絕為 invalid audience；8 cases／8 issues 不當 busy-admission baseline。改為合法多成員 target，新增假模型的 silent persona，但所有 request 仍先完整記錄，不能隱藏意外 target wake。
- `human-card-group-broadcast-red-v3.log` exit 1：產品仍為 `c405438`；1 method／8 cases／44 issues，2.486 秒。實際來源 review 不應出現卻出現、normalized acknowledgement 說 durable posted、UI 與重開 store 的 target 新增該 post、target inference 亦有差異，屬有效產品 race baseline。
- `human-card-group-broadcast-focused-v1.log` exit 0：最後 source，完整 mailbox cards／channel publication 與既有 group broadcast App suites，28 methods／2 suites，77.770 秒。8 個新 actual human race cases 全部通過，原 192 routine cards／72 manual cards 與 idle-target 投遞／核准／Stop 等回歸均保留。
- `human-card-group-broadcast-full-final-v1.log` exit 0：最後 source 完整串行 suite，17 bundles，2,157 Swift Testing／257 suites＋135 XCTest／0 failures；App 799 tests／102 suites，431.531 秒。8 個新 actual admission cases 通過；兩項 opt-in installed-Codex live tests skipped，不算 live 服務驗收。既有 CoreData／NSXPC／CoreGraphics PDF 診斷保留。
- `human-card-group-broadcast-native-final-v1.log`／`native-verify-final-v1.log` 均 exit 0：隔離 derived data 的 arm64 Debug `Filicon App` 原生建置與唯讀 package verify；四個 executable、offline KaTeX／Mermaid 資源、app／Debug XPC entitlements 與 deep strict 簽章通過。AppIntents metadata extraction 既有 warning 保留，不啟動 App。
- `human-card-group-broadcast-package-final-v1.log`／`package-verify-final-v1.log` 均 exit 0：全新且事先確認不存在的 `.build/validation/HumanCardBroadcastPackage/Filicon.app`，獨立 SPM Debug／ad-hoc 封裝及再次唯讀 verify；四個 executable、KaTeX 0.16.45／20 fonts／MIT、Mermaid 11.16.0／72 notices／MIT、app／XPC entitlements 與 deep strict 簽章通過。既有 optional coercion／Keychain deprecation warnings 保留；未執行印出的 launch smoke，未覆蓋使用中版本；Debug／ad-hoc 不是 Developer ID release／公證。
- `human-card-group-broadcast-localization-final-v1.log` exit 0：七語各 1,817 keys／0 missing；沒有新 UI 字串，不當人工翻譯或 VoiceOver 證據。

**仍未完成**：inbound／其他 background group peer host、其餘 saved-group／inbound failure follow-up、uncaptured locator 新核准開啟、unified private DM/group runtime，以及 live／真人／VoiceOver／最低 macOS／Developer ID release／公證。本批只是既有卡片接續的入場 race 修正；AGENT-02／AGENT-04／UI-04／整體 partial、48 分類不變。未 push、launch、重啟使用者 App／Xcode、external send／flush 或改真實資料。

## 已審閱排程成員問答／安全輸入卡片的原生恢復

2026-10-06 接續 `770b471`。reference HEAD `a9f633e09d49a85829b8236331b9e21f7e612634` 再確認，`widget-responses.ts` 的 actual recipient／fresh human turn／值不進對話契約沿用。這不是全背景 host opt-in：僅已驗證 canonical reviewed routine consent、definition、account、membership 並 admitted 的 group runner 明確提供 saved peer question／credential cards。卡片的完整 canonical publication 只鏡射實際收件成員 own DM；普通 shared group output 保留原 route，模型提示也不誤稱所有輸出都到 own DM。

fresh human answer 另核對原 canonical card、response back-link、唯一 durable owner／未隱藏聊天、既有 origin-private context／retirement、目前 group／account／personas，再取得新的 host。completed routine 的 grant 不被復用；即使舊 consent 撤銷，證據完整的新 human action 也必須另問外部送件核准。secret writer 僅使用 host-resolved destination，account／membership 最終 fence 不省略，值不進模型／聊天，重開 pending secret 仍退休。問答重開可再次完整驗證，唯讀分類／namespace 不建立 publisher。

原 group reservation 延伸至 human mailbox turn：一般新 group send 與另一 reviewed routine 拒絕 busy origin；GroupConversationView 共用 busy／thinking／Stop，Stop 回原 fresh chain。修改設定／成員先停止原接續；Stop／account／group／membership ABA 拒絕晚到核准。account／execution 與 membership 分開捕捉，atomic save 組合原 leases，不在 actor hop 後重新捕捉較新 routine grant，也不巢狀重取同一個 inherited NSLock。這仍是 process-local fence，不是跨 process CAS、跨 stores 原子交易或召回已 admitted I/O。

新增 2 methods／192 cases：question／secret × 新／既有 DM × manual／scheduled routine 的 144 單卡 cases，以及四種連續 question／secret 組合的 48 cases。涵蓋 option／custom／dismiss、send deny、origin／target Stop、account、persona／binding／group／membership ABA、busy、reopen、routine revoke-before、group missing、hidden／foreign／deleted target。原手動 48 單卡＋24 連續卡 assertions 保留；完整 typed canonical histories／addresses／queue／origin／authorization／private context／routine run／reopen stores 比較，fake provider／credential writer／connector 與注入 schedule tick 不改真實資料。生成 host UUID／時間保留，全值按 SQL 秒及 channel 毫秒 codec 比較；secret draft 清空、值不進 request／history、fake connector sent 為空，沒有 external send／flush。

日誌在 `.build/validation/`，不入版控：

- `reviewed-routine-card-red-v1.log` exit 1：sandbox 不允許 compiler cache，未執行有效產品測試；`red-v2.log` exit 1：新 fixture 對 non-Equatable `InferenceRequest` 使用錯誤的 equality helper，改為完整 custom dump 比較，不刪 request 欄位。兩者不當產品 red。
- `reviewed-routine-card-red-v3.log` exit 1：產品仍為 `770b471`；1 method／112 cases 全部因 actual saved publication 缺失而失敗，屬有效卡片入口 baseline。
- `reviewed-routine-card-focused-v1.log` exit 143：新完整 private context 預期漏掉實際 external queued-not-delivered receipt，修正完整預期、不刪 context assertions；該輪後續卡住，只停止確切隔離測試程序，未完成 gate，沒有取得堆疊，原因不假稱已定位。
- `reviewed-routine-card-focused-v2.log` exit 143：compile 通過但 actual routine card SQL commit 卡住。`focused-v2-sample.log` 確認 routine lease commit 巢狀進入同一 inherited account／run 的 membership commit，NSLock 自我等待；主 actor 的 channel observer 也因此等鎖。只停止驗證過的測試 parent／helper，不停止使用者 App／Xcode。修正為 account／run 和獨立 membership 的最終 commit，不關閉安全 fence；不是 Mac 鎖定或缺少 XCTest 模組。
- `reviewed-routine-card-focused-v3.log` exit 1：2 methods／184 cases，已正常跑完，40 issues；busy／missing origin 的唯讀卡片可見不等於可提交，fixture 原混淆這兩項；group edit 的 canonical publication 與成功 own-DM mirror 也不是同一件事。另實測 deleted routine peer chat 仍顯示可操作，已修正 full projected-owner／group gate。各種可見／可用、完整歷史與狀態斷言均保留，不把 fixture 預期修正冒充產品修復。
- `reviewed-routine-card-focused-v4.log` exit 1：4 methods／256 cases；單卡 group edit 的 8 個完整 private context 差異保留：合法 canonical report 在 mirror cancellation 前已持久化，既有 receipt-preservation 行為不是一律 rollback。新 human group host 的 UI 設定入口原未明確停止該 turn；現在設定／成員變更沿用現有 running group 的 Stop 規則，並補 membership ABA。原 48 repeated routine cases 與 72 manual cases 通過，不能把全輪算通過。
- `reviewed-routine-card-focused-v5.log` exit 0：最後產品 source，4 methods／1 suite／264 cases（新 144＋48、原 48＋24），33.585 秒；完整資料與 secret／privacy／queue 斷言全數保留。沒有放寬期限、重播權限、取消檔案保護或修改真實 stores。
- `reviewed-routine-card-full-final-v1.log` exit 0：最後 source 的完整串行 suite，17 bundles，2,156 Swift Testing／257 suites＋135 XCTest／0 failures；App 798 tests／102 suites，493.210 秒。包括前批 test-only `770b471` 與本批兩個新 methods；兩項 opt-in installed-Codex live tests skipped，不算 live 服務驗收。CoreData／NSXPC／CoreGraphics PDF 診斷保留，未省略失敗案例。
- `reviewed-routine-card-native-final-v1.log`／`native-verify-final-v1.log` 均 exit 0：arm64 Debug 原生 Xcode `Filicon App` build 與 package verify，隔離 derived data、不啟動 App。AppIntents metadata extraction 的既有 warning 保留；四個 executable、offline KaTeX／Mermaid 資源、app／Debug XPC entitlements 與 deep strict 簽章均確認，不是 Developer ID release／公證。
- `reviewed-routine-card-package-final-v1.log`／`package-verify-final-v1.log` 均 exit 0：全新且事先確認不存在的 `.build/validation/ReviewedRoutineCardPackage/Filicon.app`，獨立 SPM Debug／ad-hoc 封裝與再次唯讀 verify；四個 executable、KaTeX 0.16.45／20 fonts／MIT、Mermaid 11.16.0／72 notices／MIT、app／XPC entitlements 與 deep strict 簽章通過。原 `String?` coercion／Keychain deprecation warnings 保留；未執行 script 印出的 launch smoke，未覆蓋使用中 App 或修改真實資料。
- `reviewed-routine-card-localization-final-v1.log` exit 0：七語各 1,817 keys／0 missing；沒有新文案、catalog／Package／native target 變更，busy 判斷沿用現有介面，不等於人工翻譯或 VoiceOver 驗收。

**仍未完成**：inbound／其他 background group peer host、其餘 saved-group／inbound failure follow-up、uncaptured locator 的新核准來源開啟、unified private DM/group runtime，以及 live Slack／Discord／OAuth、真人／VoiceOver／最低 macOS／Developer ID release／公證。本批只取代 reviewed routine manual／scheduled single-peer question／credential native callback／fresh resume 缺口；AGENT-02／AGENT-04／UI-04／整體 partial、48 分類不變。未 push、啟動／重啟 App 或 Xcode、launch smoke 或改真實帳號／群組資料。

## 已審閱排程成員附件的獨立來源／送件入口驗收

2026-10-06 接續 `c206a41`；本批只有測試／文件變更，沒有產品執行 source／Package／UI 文案變更。reference HEAD 再確認為 `a9f633e09d49a85829b8236331b9e21f7e612634`；重讀 `agent-messaging.ts`、`agent-to-agent-messaging.ts` 的 actual recipient／hidden wake／own chat 語義，以及 `widget-responses.ts` 的 fresh human callback。只補已審閱 routine group 的附件入口證據，不把共享 factory 或文字送件通過當成附件／問答卡片也完成。

新增 1 method／96 cases：local／HTTPS × manual／scheduled routine × 新／既有 canonical peer DM × 12 modes（approve、deny-source、deny-send、origin source／send Stop、target source／send Stop、persona ABA at source、revoke/regrant at source／send、definition ABA at source／send）。真正建立 canonical routine consent、從 `runAutomationNow`／注入 tick 的 `runAutomationScheduleTick` 進入；來源讀取與 final send 各自使用原 group 的 native human approval，generic auto-review allow 不代替。重新授權會取得不同 binding ID，但不復活舊 source／send review；def disable→enable 也不能復活已撤銷 run lease。target Stop 從 actual peer chat 取消原 routine chain。

新案例與原 64 direct／group／manual attachment cases 共用完整驗證 helper，原 cases／source／queue／CAS／privacy assertions 全數保留。來源核准前不讀檔／下載，核准後修改來源仍送原 captured bytes；拒絕／Stop／ABA 不建立 delivery 或附件 blob。完整 typed canonical chats／address／queue／origin／authorization／保存與重開 stores／private context／routine run histories 均比較；URL／alt／digest／bytes 另核對，actual peer 用自己的 connection／canonical author／目的地，不把 group／routine／其他或既有 DM 私人 history 加到 inference。read-only `existingContext` 斷言不建立 context。生成 UUID／revision／時間取本次隔離 host，日期按 SQL 秒與 ChannelService 毫秒 codec 保留全值比較；fake connector sent 為空，沒有真正外部送件。

本批日誌均 `.build/validation/`，不入版控：

- `reviewed-routine-attachment-focused-v1.log` exit 1：原 64 cases 通過；新 96 中 8 issues 只在完整 `AutomationRun` 預期值。本機 deny-source／persona-ABA-source 從既有 `prepareMailboxFile` 的 local approval／publication lifetime 拋 `CancellationError`，真實結果是 cancelled；HTTPS 在此 fake provider 回傳 tool error 後結束，結果是 ok。原測試錯把兩者都預期 ok；核對實作後修正完整 typed run 的 status／detail，不刪 run／queue／history assertions、不修改產品，這不是新的產品 red 或已修復產品錯誤。
- `reviewed-routine-attachment-focused-v2.log` exit 0：最後 source，2 methods／1 suite，原 64＋新 96＝160 attachment cases 通過。
- `reviewed-routine-attachment-regression-final-v1.log` exit 0：最後 source 串行相關回歸，core／store 39 methods／2 suites＋actual App 33 methods／2 suites（App 66.396 秒）；mailbox channel suite 18 methods／460 cases，含所有原 364 與新 96，及原 routine group 15 methods。

沒有新全套／native／standalone／七語／真人 gate；產品執行 source 未變，保留 `c206a41` 的正式最後完整 v2（2,153 Swift Testing／257 suites＋135 XCTest／0 failures）、arm64 Debug native／native verify、全新 standalone Debug 封裝／簽章及七語各 1,817 keys／0 missing 證據。該批首次日文附件卡 nil issue 原因仍未確認、opt-in live tests skipped、既有 SDK／CoreData／CG／compiler 診斷及 Debug／ad-hoc 非 release／公證界線不變。

**仍未完成**：background peer 問答／安全輸入卡片的原生入口與 fresh resume、inbound／其他 background group peer host、其餘 failure follow-up、uncaptured locator 新核准開啟、unified private DM/group runtime，以及 live Slack／Discord／OAuth、真人／VoiceOver／最低 macOS／Developer ID release／公證。本批只取代 reviewed routine manual／scheduled single-peer local／HTTPS attachment 的來源／送件獨立入口未驗證缺口；AGENT-02／AGENT-04／UI-04／整體 partial、48 分類不變。未 push、啟動／重啟 App 或 Xcode、launch smoke 或改真實帳號／群組資料。

## 已審閱排程群組委派的 actual peer 送件與執行撤銷

2026-10-06 接續 `51cefd3`，reference HEAD 再核對為 `a9f633e09d49a85829b8236331b9e21f7e612634`；重讀 `agent-to-agent-messaging.ts` 的 hidden peer wake／actual recipient session，以及 `agent-messaging.ts` 的 own chat／private persona／peer 不等於人類授權。Filicon 的已審閱 routine group runner 原本有實際 `SendToAgent`，但沒有明確提供收件成員的 channel factory。本批只在已驗證 canonical routine binding／definition／account／membership 且已預留 running group 之後 opt-in，不讓 inbound、未審閱 routine 或單純選取畫面取得 grant。

peer factory 明確捕捉這次已 admitted routine execution lease，並保留至 atomic queue／canonical transcript commit；actor hop 後不重取較新的排程 grant。routine lease 已繼承 account fence，與獨立 child execution scope／exact membership／unique destination binding／publication lifetime 組合。Stop、修改或刪除 routine、revoke/regrant、account 變更都不能復活舊核准。runner 結束同步清理 exact-session 成員 Stop mapping 與 origin mailbox scopes，不把舊 cleanup 或遲到 callback 套到新的同群組回合。這是 process-local lifecycle fence，不是外部權限、跨 process CAS、跨 stores 原子性或召回已 admitted I/O。

每次 channel send 都新問人類，即使 generic auto-review allow 也不略過；review 留原 group，實際 connection／canonical author／destination／typed receipt 屬於 actual peer。新成員聊天用其 origin-private context ID，已有 canonical DM 只保存 projection mapping，不改 private inference ID／history。完整 verified incoming 保存該成員聊天，不搬來源 group 的人類原話／summary／routine prompt、其他聊天或既有 DM 私人內容。來源群組沒有假的 external receipt。

新增 App 3 methods／80 cases：manual／schedule × 新／既有 canonical chat 的 60 個 approval／deny／Stop／revoke／regrant／definition ABA／delete／account／membership／persona／binding／hidden ABA／connection／navigation cases，16 個 queued sibling＋non-cooperative 舊 callback／fresh reviewed run cases，以及 4 個未審閱 routine 不借 selected group host cases。使用假 provider／connector、暫存 stores、注入 schedule ticks 與完整 typed canonical chats／address reservations／queue／origin／authorization／run history／reopen 比較；connector sent 為空，未做真正外部送件。

聚焦診斷（均 `.build/validation/`，不入版控）：

- `reviewed-routine-peer-red-v1.log` exit 1：產品仍為 `51cefd3`，4 cases／8 issues；actual peer 的 `SendMessage channel` 因缺 factory 被 schema 拒絕，沒有 native review。沒有檔案保護或 credential fixture 失敗，屬有效產品 baseline。
- `reviewed-routine-peer-focused-v1.log` exit 1：4 cases／2 issues 是新增測試誤把「新聊天的 context ID＝canonical ID」也視為錯誤；核准／完整 queue／canonical history 原已吻合。改為讀取真正 saved context，逐項核對 private ID／optional projection mapping，不改產品或丟 history assertions。
- `reviewed-routine-peer-focused-v2.log` exit 0：60 cases 及原 routine group 回歸，16 methods／2 suites。
- `reviewed-routine-peer-focused-v3.log` exit 1：所有原成員送件回歸與 60 lifecycle＋4 unreviewed cases 通過；16 fresh run cases 中兩個 scheduled definition cases 的 fixture 注入了相同 start tick，不能假設 history 次序。改為注入明確較晚的 fresh tick，並提升為完整 typed `AutomationRun` 比較；不改產品排序或刪斷言。
- `reviewed-routine-peer-focused-v4.log` exit 0：core／store 14 methods／2 suites＋App 32 methods／2 suites；App mailbox channel suite 17 methods／364 cases（原 284＋新 80），包括完整 fresh run histories。七語 `reviewed-routine-peer-localization-final-v1.log` exit 0，各 1,817 keys／0 missing；沒有 UI／catalog／Package／native target 變更。

正式 gates（均 `.build/validation/`，不入版控；不沿用舊產品 gates 當本批完成證據）：

- `reviewed-routine-peer-full-final-v1.log` exit 1：App 795 tests／102 suites 有 1 issue，為既有 `realSourceAndSendCardsKeepWholeIntent` 的 `ja`／340 case，render 前讀取 `pendingAutoReviewApprovals.first?.action.context.metadata["agentMessage"]` 為 nil；新增 80 cases 通過。原斷言不足以區分「review 消失」與「不同 review／缺 metadata」，不把它直接歸因為語言排版、檔案保護或本批 routine 產品錯誤。
- `reviewed-routine-peer-card-diagnostic-v1.log` exit 0：相同產品 source，單獨重跑原 14 language／width cases 通過。沒有穩定重現或確認原因，不能宣稱已修復；改測試為 render 前後完整比對 exact `PendingApproval`，並保留 stage／appearance／active／error／完整暫存訊息診斷。仍渲染真正 live panel，所有原 OCR／完整 intent／queue／download assertions 保留，沒有改 UI 或放寬期限。

- `reviewed-routine-peer-full-final-v2.log` exit 0：最後產品 source 串行完整重跑，2,153 Swift Testing／257 suites／17 summaries＋135 XCTest／0 failures／17 bundles；App 795 tests／102 suites，452.518 秒。新增 80 cases 及上述 14 個強化 live review 身分的七語／兩寬度案例都通過；首輪單項失敗原因仍未確認，不冒充已定位修復。兩項 opt-in installed Codex live tests skipped，不算外部驗收；既有 CoreData NSXPCConnection／CG 診斷保留。

- `reviewed-routine-peer-native-final-v1.log` exit 0：`Filicon.xcworkspace`／`Filicon App`／arm64 Debug `BUILD SUCCEEDED`，使用隔離 `.build/validation/GroupUnreadFoundationNative` products；既有 no AppIntents.framework dependency metadata extraction skipped warning 保留。
- `reviewed-routine-peer-native-verify-final-v1.log` exit 0：最後 native app 四個 executables、app／XPC entitlements 與 Support 原檔一致；KaTeX 0.16.45 engine／stylesheet／20 fonts／MIT、public Mermaid 11.16.0 engine／MIT／72 pinned notices 及 deep strict codesign 通過。
- `reviewed-routine-peer-localization-final-v1.log`／`final-v2.log` exit 0：七語各 1,817 keys／0 missing；沒有 UI／catalog／Package／native target 變更，不等於人工翻譯或 VoiceOver 驗收。

- `reviewed-routine-peer-package-final-v1.log` exit 0：全新 `.build/validation/ReviewedRoutinePeerPackage/Filicon.app`，standalone SPM Debug／ad-hoc；四個 executables、entitlements、同樣離線資源及 deep strict signature 通過。既有 compiler warnings 保留；沒有執行印出的 launch smoke。Debug／ad-hoc 不等於 Developer ID release／公證或真人啟動驗收。

**仍未完成**：inbound／其他 background group peer host、background peer 附件／卡片恢復的獨立入口驗收、其餘 saved-group／inbound 等 failure follow-up、uncaptured locator 的新核准開啟、unified private DM/group runtime，以及 live Slack／Discord／OAuth、真人／VoiceOver／最低 macOS／Developer ID release／公證。本批只取代已審閱 routine group 的 manual／scheduled single-peer text channel host 缺口；AGENT-02／AGENT-04／UI-04／整體 partial、48 分類不變。未 push、啟動／重啟 App 或 Xcode、launch smoke 或改真實帳號／群組資料。

## 手動成員問答／安全輸入卡片的原生入口與 fresh channel host

2026-10-06 接續 `706f508`，reference HEAD `a9f633e09d49a85829b8236331b9e21f7e612634`；再讀 `source/host/extensions/transcript/widget-responses.ts` 的 question／secret callback：人類回答回實際 agent，另起 fresh turn，安全輸入只留目的地，不把 credential value 加進對話。修正 Filicon 前景 manual mailbox 的 nil direct-binding 卡片原先無 native callback，以及回答後新 session 未取得自己的 channel host 兩個缺口。

原生 own-DM 的 publication 必須匹配 canonical mailbox author／account／origin／sender／recipient／ID／text，隱藏、刪除或換 owner 不可操作。已知 manual namespace 的 read-only 分類包含 retired／invalid 記錄，僅用來停用缺失聊天的卡片，不是 publisher grant。fresh human action 另核對完整保存卡片、unique durable account＋agent binding、existing origin-private context、retirement、generation 與目前 personas，才明確建立這次 manual host。問答可在隔離 App 重建後依上述證據回答；pending secret 在重建時仍退休，不能復活 submission／writer／核准。

host-recorded answer／credential acknowledgement 不冒充 peer incoming，也不新增假人類聊天 row。只有實際成員 publication 投影 own chat；private inference ID 不變，不搬移既有 DM 或無關聊天 history。channel factory 以已解析的原卡片為 anchor，保留 existing lifetime／binding／account fences、actual peer connection／canonical author／destination；每次送件重新問人類，generic auto-review 不替代。原成員聊天 Stop 回原 fresh session；persona／binding ABA 永久退休該 external review，但整個本機 mailbox 回合不因此一律取消，恢復原 identity 後的合法 local report 仍可完成。Stop／account 則取消回合本身。

連續 question→question、question→secret、secret→question、secret→secret 都驗證新／既有 DM 與 approve／deny／target Stop。新的唯讀 provenance API 驗證完整 response↔card 連結，逐鏈回到原 peer delivery；拒絕 broken parent／body／account／scope／binding／member／duplicate IDs／雙種 response／retired card／cycle，迭代走訪不使用遞迴堆疊。不恢復任何 permission。metadata short address 使用既有 `addressedReceipt`，不丟欄位。store inspection 不建立 context、不 bind 新 chat、不寫檔，重開與腐敗 namespaces 都有完整值及 byte-for-byte 比較。

本批新增 App 2 methods／72 cases（48 單卡 lifecycle＋24 連續卡）、store 2 methods／9 cases、provenance 2 methods／94 cases。測試技能採假的 credential writer／connector、真正隔離 App callbacks／stores／fresh queue，以及完整 typed history／address／queue／origin／authorization 比較；Secret draft 清空，值不進 request 或 history，connector sent 為空。

保留診斷（均 `.build/validation/`，不入版控）：

- `manual-card-resume-red-v1.log`／`red-v2.log` exit 1：question 重現，但 secret fixture 的 non-UUID Keychain reference 不合法，不把 secret fixture 失敗當成產品 baseline。
- `manual-card-resume-red-v3.log` exit 1：產品仍為 `706f508`，四個 question／secret × 新／既有聊天 cases、12 issues，都是 native card／fresh channel review 缺失；沒有 fixture credential 失敗。
- `manual-card-resume-focused-v1.log` exit 0：先通過四個基本恢復 cases。v2 exit 1 是新測試的 optional Bool／non-Equatable card 比較編譯錯誤，未執行測試。
- `manual-card-resume-focused-v3.log` exit 1：48 cases／20 issues，其中四個缺失聊天仍顯示可用的產品問題已補唯讀分類；其餘是 fixture 誤把 external review 的 ABA retirement 當作整個 mailbox turn cancellation。核准隊列原已為空，最後改為完整核對合法 local report／completed state，不省略 queue／history assertions。
- `manual-card-resume-focused-v4.log` exit 0：48 cases 與原 direct／mailbox question／secret 回歸共 6 methods／4 suites。
- `manual-card-resume-focused-v5.log` exit 1：Testing 不支援三個 argument collections 的宣告，未執行測試；改為兩組 collection。
- `manual-card-resume-focused-v6.log` exit 1：App 7 methods／4 suites 通過；四個 valid provenance cases 的 full-value diff 發現原 short address 未帶回，產品改用 `addressedReceipt`，沒有刪 address assertion。v7 exit 0：core 11 methods／2 suites、App 19 methods／4 suites；原 channel App suite 為 14 methods／284 cases，含全部原 212 cases。最後又增加 10 個完整 response chain／cycle cases，由最後完整 gate 驗證。

最後 source 的正式 gates（以下日誌均不入版控）：

- `manual-card-resume-full-final-v1.log` exit 130：Mac 在 App 測試期間再次鎖定，剛建立的受保護 `agents.json` 回報 NSCocoaError 257／NSPOSIXError 1；同時確認 `IOConsoleLocked = Yes` 與既有 `.completeFileProtectionUnlessOpen` 保存策略。只停止本輪確切測試程序，沒有關閉檔案保護、刪測試、改權限或停止使用者 App／Xcode；此輪不是完整通過。
- `manual-card-resume-full-final-v2.log` exit 0：偵測重新解鎖後，在相同最後 source 串行重跑，合計 2,150 Swift Testing／257 suites／17 summaries＋135 XCTest／0 failures／17 bundles；App 792 tests／102 suites，383.380 秒。包括最後 10 個完整 human response chain／cycle cases，以及 48 單卡＋24 連續卡 cases。兩項 opt-in installed Codex live tests `installedCodexExecutesAnIsolatedHostTool`／`installedCodexResumesAfterStaleReadOnlyReplyAndRequestsWriteApproval` skipped，不算已執行的外部驗收；既有 CoreData NSXPCConnection／CG 診斷保留，不宣稱修復。
- `manual-card-resume-native-final-v1.log` exit 0：`Filicon.xcworkspace`／`Filicon App`／arm64 Debug `BUILD SUCCEEDED`，使用隔離 `.build/validation/GroupUnreadFoundationNative` products；既有 no AppIntents.framework dependency metadata extraction skipped warning 保留。
- `manual-card-resume-native-verify-final-v1.log` exit 0：最後 native app 四個 executables、app／XPC entitlements 與 Support 原檔一致；KaTeX 0.16.45 engine／stylesheet／20 fonts／MIT、public Mermaid 11.16.0 engine／MIT／72 pinned notices 與 deep strict codesign 通過。
- `manual-card-resume-package-final-v1.log` exit 0：全新 `.build/validation/ManualCardResumePackage/Filicon.app`，standalone SPM Debug／ad-hoc；同樣四個 executables、entitlements、離線資源與 deep strict signature 驗證通過。既有 compiler warnings 保留；沒有執行印出的 launch smoke。Debug／ad-hoc 不等於 Developer ID release／公證或真人啟動驗收。
- `manual-card-resume-localization-final-v1.log` 與 `manual-card-resume-localization-final-v2.log` exit 0：七語各 1,817 keys／0 missing；沒有 UI／catalog／Package／native target 變更，也不等於人工翻譯／VoiceOver 驗收。

**仍未完成**：inbound／background-group peer host、其餘 saved-group／inbound failure follow-up、uncaptured locator 新核准開啟、unified private DM/group runtime，以及 live Slack／Discord／OAuth、真人／VoiceOver／最低 macOS／Developer ID release／公證。本批只取代 foreground manual question／credential native callback 與 channel resume 缺口；不是全面 cards／協作／外部驗收。AGENT-02／AGENT-04／UI-04／整體 partial、48 分類不變。未 push、啟動／重啟 App／Xcode、launch smoke 或改真實 credentials／群組資料。

## 手動成員附件的來源／送件分段核准驗收

2026-10-06 接續 `44d8c3d`；本批只有測試／文件變更，沒有產品 source／Package／UI 文案變更。reference HEAD `a9f633e09d49a85829b8236331b9e21f7e612634` 已再核對並重讀 `agent-messaging.ts`；實際 `sendAgentMessage` 的 local／HTTPS 單附件在新／既有 canonical DM，現在有獨立入口驗收，不繼承 direct／group 的通過結論。

共 64 attachment cases（八個 route／source 組合 × approve、deny-source、deny-send、stop-source、stop-send、stop-target-source、stop-target-send、persona-ABA-source）。新增 40：manual local／HTTPS × 新／既有 DM × 八 modes 為 32，direct／group 各 source 另補八個成員聊天 Stop。human source／send 卡與讀檔 receipts 使用原 pair scope，實際送件用 peer 自己的 connection／canonical author／目的地。generic auto-review 不省略核准；拒絕／Stop／persona ABA 不排入 delivery，source 在核准前不讀／不下載，核准後替換 source bytes 不重讀。從真正成員聊天選取／按 Stop 亦取消原來源鏈。

CustomDump 全值核對初始 incoming source／完整 canonical rows、所有 address／metadata、完整預期 queued delivery／origin／authorization、完整保存聊天與重開 queue。生成 UUID／revision／時間取本次真實隔離 host 結果，其餘目的地／作者／status／payload 明確建構；Date 按實際 SQL 秒及 ChannelService 毫秒 codec 比較，不丟欄位或只比文字。原其他聊天完整不變、無假 pair scope 聊天，private inference ID 保持 scoped，不含既有 DM／無關私人 history。captured CAS bytes／metadata 一致；fake connector 的 sent 為空，未做外部送件。

測試日誌均在 `.build/validation/`，不入版控：

- `manual-attachment-consent-focused-v1.log` exit 1：新增 fixture 在同步 `expectNoDifference` autoclosure 直接 await，編譯拒絕；未執行測試，不當產品 red。改為先 await 完整值再比較。
- `manual-attachment-consent-focused-v2.log` exit 1：48 cases 中 1 個 queue reopen 的 Date 二進位精度 issue，其他完整值一致。新 fixture 原以 live Date 直接比 persisted 毫秒 Date；按 ChannelService 真實 codec 對預期完整值 roundtrip，不刪日期／斷言或修改產品。
- `manual-attachment-consent-focused-v3.log` exit 0：1 method／1 suite／64 cases；含最後新增 target Stop。
- `manual-attachment-consent-regression-final-v1.log` exit 0：相關 core／store／actual App 最後串行回歸共 24 methods／3 suites；actual App 12 methods／212 cases，31.024 秒。保留原 172 cases，擴充上述 40 個附件案例；包括手動／group／direct canonical ownership、fresh review／late callback、真實來源／送件／failure follow-up 的既有回歸。

本批沒有宣稱新的全套、native／standalone、七語或真人 gate。產品 source 未變，沿用 `44d8c3d` 的 2,144 Swift Testing／256 suites＋135 XCTest／0 failures、native／native verify／全新 standalone Debug 簽章、七語各 1,817 keys／0 missing 證據；兩項 opt-in live tests 仍未執行、原有 SDK／CoreData／CG／compiler 診斷不宣稱修復，Debug／ad-hoc 不等於 Developer ID release／公證。

**仍未完成**：manual question／credential resume 的可見卡片／恢復後 channel host 驗收，inbound／background-group peer host、其餘 failure follow-up、uncaptured locator 新核准開啟、unified private DM/group runtime，以及 live／真人／VoiceOver／最低 macOS／release／公證。本批只取代 manual 單附件 source／send consent 入口的未驗證缺口；AGENT-02／AGENT-04／UI-04／整體 partial、48 分類不變。未 push、啟動／重啟 App／Xcode、launch smoke 或改真實 credentials／群組。

## 手動成員訊息的獨立送件核准與既有成員聊天

2026-10-06 接續 `6c12e11`；reference HEAD `a9f633e09d49a85829b8236331b9e21f7e612634`，再次讀取 `source/host/agents/agent-messaging.ts`：single-peer wake 由 actual recipient 處理，自己的聊天顯示結果，不借用選取畫面。前景 `sendAgentMessage` 以 captured account／generation／pair identities 明確 opt-in，manual scope 非假 direct owner／group。human-provided incoming 仍經 messenger 的既有驗證／保留；每次 channel send 問新的核准，原人類入口保留 review／reply directory，connection／formal destination／receipt 屬於 actual sender。

canonical host 先查全部 durable metadata 的唯一 account＋agent binding，不猜標題或只靠 paged UI。若已有 DM，透過有效 binding lease 保存 optional `projectionConversationID`，不替換 scoped `conversationID`、搬移 messages、合併 private histories 或復活退休 chat。store 以 expected context ID、account／origin／agent 與退休／先前 claim 驗證，失效 commit／磁碟保存失敗不改 state；idempotent claim 不重寫，重開保留所有欄位。core 在明確 host factory 完成後重新取得該 mapping，再核對完整 transaction account／origin／sender／agent／route／destination／author／reply directory。這不是模型可選目的地、權限 store、跨 stores atomic commit 或跨 process CAS。

actual running incoming／已保存 publication 才能投影 own chat，不複製來源群組、人類原話、其他群組或 canonical DM 私人 history。既有完整聊天／queue row 保留；原 account generation／personas／semantic destination／unique binding leases 維持到 queue／SQL commit。Stop mapped to original manual chain；延後 Stop task 核對 captured session ID，舊 review／non-cooperative callback 不能影響新同 pair session。純導航不改 destination；account／persona／binding／hidden ABA、刪除或停用 connection 拒絕送件。

本批測試／診斷（全部 `.build/validation/`，日誌不入版控）：

- `manual-mailbox-channel-red-v1.log` exit 1，1 method／2 cases／4 issues：source 尚為 `6c12e11`，實際前景 manual entry 在新／既有 DM 均無 channel review；這是有效產品 baseline。第一次權限審查服務 capacity failure 沒有執行命令，正常重試審查後才執行，沒有繞過。
- `manual-mailbox-channel-focused-v1.log` exit 0：先驗證 2 個實際 manual cases 與核心／原 store 回歸。
- `manual-mailbox-channel-focused-v2.log` exit 1：新 late callback fixture 誤以為 stream 已 unwind 後仍應拒絕 fresh send；2 target cases 4 issues。v3 的 4 cases 4 issues 含等待未 unwind 的原 scope；v4 的 4 cases 4 issues 是新合法回合也套用相同 non-cooperative provider gate、需要另一個新 review，非舊 grant 重用。v5 的 1 case 2 issues 是 await profile lookups 期間自然 unwind 的 TOCTOU busy 假設。保留全部失敗，不當成產品 red／final pass。
- `manual-mailbox-channel-focused-v6.log` exit 0：24 methods／3 suites；App 12 methods／172 cases。新增 App 3 methods／30 cases（24 lifecycle＋2 group→manual＋4 original／target Stop×新／既有 DM）、store 3 methods／11 cases，core 增加 2 個 host-acquired canonical mapping 正向 cases。完整 core wrong factory／無 factory／無 store 回歸仍通過，private request ID 保持 scoped，canonical rows／messages／address reservations／queued payload／reopened stores 全值比較。
- `manual-mailbox-channel-localization-final-v1.log` exit 0：七語各 1,817 keys／0 missing；沒有新 UI 字串／layout，不等於人工翻譯／VoiceOver 驗收。

本批最後正式 gates（最後產品 source；上述聚焦 gate 後只有註解澄清及本驗收紀錄更新）：

- `manual-mailbox-channel-full-final-v1.log` exit 0：串行合計 2,144 Swift Testing／256 suites／17 summaries＋135 XCTest／0 failures／17 bundles；App 790 tests／102 suites，404.588 秒。兩項 opt-in installed Codex live tests `installedCodexExecutesAnIsolatedHostTool`／`installedCodexResumesAfterStaleReadOnlyReplyAndRequestsWriteApproval` skipped，不算已執行的外部驗收。既有 CoreData NSXPCConnection 與 CG colorspace／components -1 診斷保留，沒有相關 test failure，不宣稱已修復。
- `manual-mailbox-channel-native-final-v1.log` exit 0：`Filicon.xcworkspace`／`Filicon App`／arm64 Debug `BUILD SUCCEEDED`，使用隔離 `.build/validation/GroupUnreadFoundationNative` products；既有 no AppIntents.framework dependency metadata extraction skipped warning 保留。
- `manual-mailbox-channel-native-verify-final-v1.log` exit 0：最後 native app 的四個 executables、app／XPC entitlements 與 Support 原檔一致；KaTeX 0.16.45 engine／stylesheet／20 fonts／MIT、public Mermaid 11.16.0 engine／MIT／72 pinned notices 與 deep strict codesign 通過。
- `manual-mailbox-channel-package-final-v1.log` exit 0：全新 `.build/validation/ManualMailboxChannelPackage/Filicon.app`，standalone SPM Debug／ad-hoc；四個 executables、app／XPC entitlements、上述離線資源與 deep strict signature 均驗證通過。既有 compiler warnings 保留，沒有略過驗證；印出的 launch smoke 沒有執行。這不是 Developer ID release／公證或真人啟動驗收。

**仍未完成**：manual 附件 source／send consent、question／credential resume 的入口驗收，inbound／background-group peer channel host、其餘 saved-group／inbound failure follow-up、uncaptured locator 新核准開啟，unified private DM/group context／runtime，以及 live Slack／Discord／OAuth、真人／VoiceOver／最低 macOS／Developer ID release／公證。AGENT-02／AGENT-04／UI-04／整體 partial 與 48 分類不變，只取代歷史前景 manual text host 未接線及重複 canonical ownership 缺口。未 push、launch smoke、重啟使用者 App／Xcode 或改真實 credentials／群組資料。

## 前景群組委派的實際收件人成員外部送件

2026-10-06 接續 `ff38b50`；reference HEAD 再核對為 `a9f633e09d49a85829b8236331b9e21f7e612634`。`source/host/agents/agent-messaging.ts` 的 single-peer wake 是另一位成員自己的回合，不是新的使用者權限；`source/host/extensions/transcript/turn-runtime.ts` 的 channel delivery／transcript 使用實際 `runSession`，不借用目前前景聊天。本批在原生前景 saved-group → 已核准 `SendToAgent` → 真正 single-peer wake 安裝明確 host channel factory，亦驗證 peer 回覆原群組成員後，由該成員自己的 canonical direct chat 送件。

核准與本機／HTTPS source consent 留原人類群組入口；connection、account、正式 destination／author 與 saved receipt 屬於實際送件成員自己的唯一 canonical chat。group-origin factory 不先建立排隊收件人的聊天；只有經 messenger 核對完整 immutable incoming payload、chain／origin／sender／recipient 與實際 running 狀態後，每個 wake 的首次 channel dispatch 驗證才投影該 incoming row。收件人的聊天已存在時也保存本次 incoming，保留整份原聊天及既有送件，Stop 綁定目前原群組 session；不把「聊天已存在」誤當「本次委派已投影」。不是將來源群組冒充 direct owner，也不複製人類原話、群組私人 summary 或無關聊天 history。

明確 factory 的 channel 能力與 local mailbox question／receipt 支援分開；沒有 factory、durable context 或完整 host-bound transaction 仍拒絕，不以放寬 questions 開關來啟用。只有前景 `sendGroupMessage` 明確 opt-in；manual mailbox、inbound 及 background-group peer wake 不繼承這個 grant。既有本機一般檔案／remote locator／gallery／question 工具的原 factory 與 consent 條件不變。

原 account generation／session lifetime、exact 群組 membership、captured group semantic identity、鏈上 personas 與目的地 binding 保留至 queue／canonical SQL 同步 commit；membership lease 不重入 account lock。membership、summary、persona、binding、hidden、account 修改後還原不能復活舊核准；刪除、停用連線及 Stop 拒絕送件，純導航不改投目的地。在收件人聊天按 Stop 先同步撤銷原群組鏈，再非同步清理；清理另核對原 lifetime object／session，避免原回合已結束後按相同 group ID 取消新回合。排隊下一件委派與刻意晚到 provider callback 不得恢復。已 admitted I/O 或既有 durable queue 不宣稱可召回；binding lease 仍不是跨 process／不同 repository 的 CAS，也不宣稱 queue／chat／CAS 跨 store 原子性。

來源讀取與 final channel send 各自需要核准，generic auto-review allow 不替代；使用已捕捉 bytes，不重讀替換後來源。actual saved external output 是含原 queue ID 的 queued-not-delivered 事實，不是假 local mailbox publication／private draft。group-origin peer 的 terminal failure 也實測進既有 direct canonical failure runner：actual owner、busy defer、off-page 恢復、重建 isolated App／stores 不 replay／resend，Stop／persona／account ABA 拒絕晚到更正；failure wake 不能取得新 external retry。這不是 saved-group route 或 inbound failure follow-up 已完成。

新增 App 3 methods／74 additional parameter cases：30 個 group lifecycle／connection／navigation、8 個 direct／group × original／target Stop × auto-review 的 queued-sibling／non-cooperative callback、4 個連續兩次 group 委派的 approve／target Stop × auto-review，以及擴充 12 個附件 consent、12 個 actual failure、6 個 late failure revocation、2 個 retry 拒絕。core 的 no-local-receipts 邊界改為只有 explicit host factory 可用，增加兩個完整 own-recipient 正向 case，移除舊一個把 question 開關當 channel 權限的拒絕 case。使用隔離 stores／原生 review／receipt-aware helper／假 provider、HTTP、connector；CustomDump 比較完整持久聊天、queue／outbound／typed receipt、重開 claims 與 request mirror，不碰真實帳號或外部傳輸。

有效 baseline 紅燈 `group-mailbox-channel-red-v2.log`：實際 group 委派／peer 回合已開始，但沒有 channel schema／獨立送件 review；`red-v1` 只是新 fixture 未等 group Task 啟動，不冒充產品證據。聚焦 `v1`／`v2` 的 private case type／private session 存取編譯錯誤已修；`v3` 抓到實際 channel transaction 被 nil local-receipt sender 丟棄的接線問題，改為只有已取得 transaction 才固定 actual sender，未開放其他 factory。`v4`／`v5` 通過後另補 queued siblings／failure 測試，不能作最後 gate。`v6` 停在測試三組 Cartesian 宣告，改兩組合法 arguments；`v7` 停在 ad-hoc XCTest bundle 的 Code Signing subsystem internal error，沒有執行測試；保留原簽章設定重試。`v8`／`v9` exit 0 後最後複查發現 existing chat 漏投影：`group-mailbox-channel-existing-red-v1.log` 的實際連續兩次 group 委派在 4 cases 出現 20 issues，包括完整 incoming row／address／updatedAt 缺失及 busy 控制未保留。產品改為每個 wake 追蹤自己的 incoming projection，不依聊天是否已存在決定。`v10` 僅餘 fixture 的 Date epoch-seconds codec 精度差，以完整資料 codec roundtrip 比較修正，不刪欄位或放寬產品。最後 `group-mailbox-channel-focused-v11.log` exit 0：core 4 tests／1 suite＋App 9 tests／1 suite，合計 13 tests／2 suites，包含 142 個 App parameter cases。七語 `group-mailbox-channel-localization-final-v2.log` exit 0，各 1,817 keys／0 missing；沒有新增 UI／翻譯，不當成全 catalog 語意驗收。

先前完整串行 `group-mailbox-channel-full-final-v1.log` exit 0：17 個 Swift Testing summaries 合計 2,137 tests／256 suites，另 17 個 XCTest bundles 合計 135 tests／0 failures；App target 為 786 tests／102 suites。其後補上 captured Stop identity 與 existing-chat projection／連續委派測試，這個舊 gate 不作最後 source 的完成證據。兩項 opt-in installed Codex live tests skipped，不算外部驗收；既有 CoreData NSXPCConnection 診斷保留，不宣稱修復。

最後完整串行 `group-mailbox-channel-full-final-v2.log` exit 0：17 個 Swift Testing summaries 合計 2,138 tests／256 suites，另 17 個 XCTest bundles 合計 135 tests／0 failures；App target 為 787 tests／102 suites。使用最後 captured Stop identity 與每個 wake 的 existing-chat incoming projection／完整資料 codec 測試 source；兩項 opt-in installed Codex live tests skipped，不算外部驗收；既有 CoreData NSXPCConnection 診斷仍在，相關 tests 通過，不宣稱修復。

`group-mailbox-channel-native-final-v2.log` exit 0／`BUILD SUCCEEDED`：現有 `Filicon.xcworkspace`／`Filicon App` 的 arm64 Debug 建置寫入隔離 `.build/validation/GroupUnreadFoundationNative`；`group-mailbox-channel-native-verify-final-v2.log` exit 0，四個 executables、app／XPC entitlements、offline math／diagram 資源與 deep strict signature 通過。既有 AppIntents metadata extraction skipped／helper ad-hoc hardened-runtime 診斷保留，不當作 Developer ID release／公證。

`group-mailbox-channel-package-final-v2.log` exit 0：確認全新 `.build/validation/GroupMailboxChannelFinalPackage/Filicon.app` 不存在且非 symlink 後，以 standalone Debug／ad-hoc 建立；四個 executables、app／XPC entitlements、offline math／diagram 資源與 deep strict signature 全數通過。沒有覆寫真實 App／`dist`、production update feed／key 或執行印出的 launch smoke。先前 `native-final-v1`／`native-verify-final-v1`／`package-final-v1` 均是最後兩項產品修正前的舊 source，保留日誌但不用作最後證據。既有 Keychain deprecated API／AutomationIngressNormalizer optional-to-Any compiler warnings 保留，不宣稱修復。最後 `git diff --check` 通過；最後完整測試、原生建置、兩種封裝驗證及七語 gates 都使用本批最後 source，日誌留於忽略的 `.build/validation/`。

**仍未完成**：manual mailbox／inbound／background-group peer 的 channel publication／canonical host、saved-group route／inbound 等其餘 delivery-failure model follow-up、uncaptured locators 的新核准來源開啟，以及 live Slack／Discord／OAuth、真人／VoiceOver／最低 macOS、Developer ID release／公證。AGENT-02／UI-04／整體 partial 和 48 分類（42 個歷史 complete／5 partial／1 NA）不變。本節只取代下方歷史「前景 group-origin single-peer channel grant 未接線」及其 actual direct failure 未驗證的部分；未 push、啟動或重啟使用者 App／Xcode，未改真實資料。測試技能促成完整值／controlled provider 與晚到 callback／排隊撤銷驗證，不以只有成功路徑判定完成。

## 正式外部送件附件的原生 captured-byte 預覽

2026-10-06 接續 `a1b5214`；reference HEAD 再核對為 `a9f633e09d49a85829b8236331b9e21f7e612634`。參考 `source/shared/media/attachment-preview.ts` 的文字副檔名及 8 KiB／0.3 binary sniff 契約：原版有附件預覽，不只是來源 URL。Filicon 本批將正式 channel transcript 的實際 captured files 接到原生預覽；direct／group 的 callback 必須由 native AppModel 先解析並捕捉原 canonical host，解碼或偽造的 widget payload 本身不能取得讀取、retry 或 send 能力。

預覽只讀已保存的 channel CAS bytes，不重新下載 HTTPS、不重讀本機來源、不對未送出的第二張圖片提供來源 action。完整 publication／file metadata、actual outbox evidence 與正式 direct／group message 一致才接受；same digest 的其他 filename／MIME／length 不能替代原 file。direct 保留原唯一 binding、account generation、未隱藏聊天與未封存 owner；group 保留原 exact membership/account lease。原生 callback 在排入 Task 之前捕捉 context／導航 epoch，切換後再回來、換帳號後還原、換綁定／群組成員／隱藏／封存／UI receipt 後還原，不復活舊 click 或刻意晚到的預覽。真正 delivery progress 與群組 name-only 修改不撤銷相同 publication。讀取前後重驗 canonical stores，materialize 的同步 commit 仍在原 lease 內；不是改用後來選取的 owner。

新增 descriptor-relative CAS reader：root／shard／blob 以 `O_NOFOLLOW` 開啟，blob 使用 `O_NONBLOCK` 並要求 regular file／exact byte count／SHA-256；拒絕 root／shard／blob symlinks、FIFO、directory、missing、錯誤 digest／size／identifier／filename／超限。只 pin 這三層 descriptor，不宣稱已 pin root 的所有祖先、跨 process 原子性或召回已 admitted I/O。既有一般附件 reader／native media parser 的所有權與 TOCTOU 邊界沒有因此全部重寫。

captured HTML／script／code／其他 unknown 格式不交給 Quick Look 或 browser 執行，只顯示 verified UTF-8 原文；以 8 KiB sniff 排除 binary／高控制字元比例，最多 256 KiB，UTF-8 邊界不切壞字元。binary／invalid UTF-8 明確提示沒有安全文字預覽。已支援的 image／PDF／table／audio-video 沿用原生 viewer 與既有 integrity gate。儲存副本／以其他 App 開啟仍是既有明確人類按鈕，本批未操作；不新增任意來源、remote fetch 或模型工具 grant。

新增 core 2 methods／15 cases＋App 6 methods／46 cases，合計 8 methods／61 cases：實際 source／send review→queue→canonical save→native click；non-cooperative delayed reader 的 original-owner／ABA fences、損壞原始 SQL row／CAS bytes、delivery progress、重建群組 store 的完整 codec-roundtrip data 比較、literal text／known viewer／binary boundary 及七語 280／680 pt 明暗 28 張實際離屏畫面。完整 queue／sent／download／canonical arrays 以 CustomDump 比較；不是只比較 IDs 或假 callback。所有資料／provider／HTTP／connector 均隔離，不碰真實帳號或送件。

早期 `channel-captured-preview-focused-v1.log` 的新增 viewer enum exhaustiveness 編譯錯誤已修；`v2` filter 意外選到全 App target，雖 core 13／1＋App 778／102 通過，source 後續仍有修改，不冒充本批最後全套 gate。`v3`／`v4` 停在新 fixture 的 async equality autoclosure／巢狀 `#require` 展開，改為先 await／分開 require，未略過 assertions。`v5` 的七項問題包括儲存層已拒絕 forged canonical row、群組 reopen Date codec 精度；以隔離 SQL tamper 及完整 JSON codec roundtrip 修正 fixture，沒有放寬產品檢查。`v6` tests 全通過，但人工檢視抓到西班牙文窄版按鈕截斷；產品改為完整 label 換行並加獨立 OCR suffix 檢查。最後 `channel-captured-preview-focused-v7.log` exit 0：core 2 tests／1 suite＋App 6 tests／4 suites；實際查看西班牙文／法文／韓文窄版明暗輸出，完整文字可見。這是 native offscreen 驗證，不取代真人焦點／VoiceOver。

原生 Xcode app 使用明確 sources membership；新增 context 同步加入 checked-in `project.pbxproj` 的四筆 references，讀取 project 另驗全部 65 個 Swift files 與 `Sources/Filicon/*.swift` 一致。既有 generator 的完整候選重編大量 UUID，未保留該無關 churn；以原 baseline 補精確新檔，scheme／原 targets／signing settings 不變。沒有新增 package dependency 或重複連結 module。使用者從既有 `Filicon.xcworkspace` 的 `Filicon App` scheme 建置，不需啟動 generator 或另選裸 SwiftPM executable。

最後完整串行 `channel-captured-preview-full-final-v1.log` exit 0：17 個 Swift Testing summaries 合計 2,135 tests／256 suites，另 17 個 XCTest bundles 合計 135 tests／0 failures；App target 為 784 tests／102 suites。兩項 opt-in installed Codex live tests skipped，不算外部驗收；既有 CoreData NSXPCConnection 診斷仍存在，相關 tests 通過，不宣稱修復。七語最後 `channel-captured-preview-localization-final-v2.log` exit 0，各 1,817 keys／0 missing；這是 key／placeholder／literals gate，不是全 catalog 語意驗收。

`channel-captured-preview-native-final-v1.log` exit 0／`BUILD SUCCEEDED`，原生 arm64 Debug 建置使用隔離 `.build/validation/GroupUnreadFoundationNative`，未 launch／restart 使用者 App 或 Xcode。`channel-captured-preview-native-verify-final-v1.log` exit 0：四個 executables、app／XPC entitlements、offline math／diagram 資源及 deep strict code signature 通過。Xcode Debug／ad-hoc 的 helper hardened-runtime 診斷仍保留，不冒充 Developer ID release／公證。

`channel-captured-preview-package-final-v1.log` exit 0：先確認明確新路徑 `.build/validation/ChannelCapturedPreviewPackage/Filicon.app` 不存在且沒有 symlink，再以 standalone Debug／ad-hoc 建立；四個 executables、app／XPC entitlements、offline math／diagram 資源及 deep strict signature 全數通過。未覆寫 real App／`dist` 或執行印出的 launch smoke；沒有 production update feed／key 注入。既有 Keychain deprecated API compiler warning 保留，不宣稱修復。最後 `git diff --check` 通過；日誌及 28 張 native render 位於忽略的 `.build/validation/`。SwiftUI／測試技能促成完整 label 換行及 original-authority／完整 data assertions；SPM 技能核對既有 workspace 的 sources 接線，沒有新增 library dependency。

**本節只補上正式 captured-file 原生預覽接線**；group-origin／manual mailbox／inbound publication／canonical host、group／inbound 等其餘 failure follow-up、remote／uncaptured locators 的新核准來源開啟、live Slack／Discord／OAuth、真人／VoiceOver／最低 macOS、Developer ID release／公證仍保留。AGENT-02／UI-04／整體 partial 及 48 分類（42 個歷史 complete／5 partial／1 NA）不變。未 push、啟動或重啟使用者 App／Xcode，未改真實資料。本節的最後完整回歸、原生及新封裝 gates 均使用本批 source，不沿用前批建置證據。

## 真正成員委派送件的 terminal failure 回原收件人聊天

2026-10-06 接續 `c366d13`。本批以真正 App 的 human bound direct → 已核准 `SendToAgent` → 收件人成員 channel 核准 → queue／canonical save → 假 connector 的 terminal failure 驗證完整路徑；也涵蓋真正 peer 回覆原 owner 後由 owner 送件。不是直接 seed 一筆理想化 failure row。正確的 canonical destination／actual owner 已讓既有 `ChannelFailureFollowUpNotice` 與 shared direct runner 接通，無須新增產品 grant 或另改 runner。

真正送件成員的 canonical chat 收到一個沒有 channel target 的 `SendMessage` 更正；原人類入口或目前選取的無關聊天不變。原成員 busy 時先不 claim，解除 busy 才處理；不在 sidebar page 時只恢復該精確 canonical owner。typed terminal receipt／wake／claim 的 delivery ID、connection、account、agent、chat 一致。模型只取得 allow-listed failure reason，fake raw connector token 不進 prompt；peer 不取得 owner／無關聊天的私人 history。沒有假 user instruction row、fake mailbox publication 或 private failure draft；queued-not-delivered 舊事實不被改成 remote delivery success。

已完成的 wake 在同 instance 重查及隔離 AppModel／stores 重建後不 replay、不 resend，原選取仍保留；這是原持久 admission 契約，不宣稱跨 process exactly-once。真正 failure runner 等待 provider 時，target Stop、persona 修改後還原、account 循環仍拒絕刻意晚到的更正。failure wake 想帶 `channel` 時由既有 schema 在 executor 前拒絕，不能借到 mailbox 的新能力；該回合 failed，沒有假成功更正、新 queue、source consent 或額外外部 send。

新增 actual App 3 methods／20 parameter cases：12 個 owner／peer × available／busy／off-page × generic auto-review 開關，6 個 owner／peer × Stop／persona ABA／account ABA，以及 2 個 owner／peer external retry 拒絕。使用隔離真實 stores、原生 human review、假 provider／connector、完整 request mirror diff／typed canonical、queue、mailbox 與 reopened claims 比較。刻意 non-cooperative provider 不能自行承擔產品撤銷保證；拒絕由 host 證明。只有測試與核對文件變更，沒有新增 UI、schema、權限或降低既有驗證。

`mailbox-channel-failure-focused-v1.log` 的失敗停在新 fixture 的三組 Cartesian API 宣告與非 Equatable request 比較，未進入產品回合；改為兩組合法 arguments、完整 CustomDump mirror diff，不省略 request 欄位。`focused-v2` exit 0；補上重建隔離 AppModel 與精確 target cleanup 後，最後 `mailbox-channel-failure-focused-v3.log` exit 0：core 4 tests／1 suite＋App 19 tests／3 suites，合計 23 tests／4 suites，包含原 direct failure／reviewed background direct／mailbox channel 回歸。最後完整串行 `mailbox-channel-failure-full-final-v1.log` exit 0：17 個 Swift Testing target summaries 合計 2,127 tests／255 suites，另 17 個 XCTest bundles 合計 135 tests／0 failures；App target 為 778 tests／102 suites。兩項 opt-in installed Codex live tests skipped，不算外部驗收；既有 CoreData NSXPCConnection 診斷仍存在，相關 tests 通過，不宣稱修復。

產品 source 與 `c366d13` 完全相同，沿用下一節記錄的 arm64 Debug native／fresh standalone 四個 executables、app／XPC entitlements、deep strict signature 及七語各 1,815 keys／0 missing 的證據，不假稱本批又產生一個新的 native product gate。未啟動 App 或執行 launch smoke；Debug／ad-hoc 不等於 Developer ID release／公證。`git diff --check` 通過；日誌留於忽略的 `.build/validation/`。

**仍未完成**：group-origin／manual mailbox 與 inbound shared runner 的 channel publication／canonical host、group／inbound 等其餘 delivery-failure model follow-up、安全 CAS preview／open，以及 live Slack／Discord／OAuth、真人／VoiceOver／最低 macOS、Developer ID release／公證。AGENT-02／整體 partial 和 48 分類（42 個歷史 complete／5 partial／1 NA）不變。本節只取代歷史 direct-peer mailbox failure follow-up「未驗證」的缺口；未 push、重啟使用者 App／Xcode 或改真實資料。

## 真正單獨聊天委派的收件人成員外部送件

2026-10-06 接續 `af754a9`；reference HEAD 仍為 `a9f633e09d49a85829b8236331b9e21f7e612634`。本批將明確的 mailbox channel factory 接入 App 的 bound direct `SendToAgent` → 真正收件人成員回合，亦涵蓋該成員以已接受的 `SendToAgent` 回覆原發起成員。不是讓 `drain` 借用來源前景或 saved-group publisher；沒有 host factory、durable recipient context、正確 account／chain／owner／destination／author／reply directory 的回合，不取得送件能力。group-origin／manual mailbox 和 inbound shared runner 仍未安裝此 grant。

原人類入口保留 `ToolContext`、每次核准卡、source consent 與 mailbox reply directory；真正收件人成員使用自己的唯一 connection，host 將正式 entry 固定至該成員自己的 canonical direct chat。回到原 bound owner 時正式目的地才是原聊天。原始訊息只在 scheduler 實際 admission 後投影成 recipient incoming row；publisher acquisition 不先建立聊天，也不拷貝原 owner／無關聊天的私人 history。其他聊天的 external receipt aliases 不匯入原目錄，跨 destination 的 local quote 仍先拒絕。

`SendToAgent`、本機讀檔／HTTPS source、final channel send 的核准分開；generic auto-review allow 不能代替新的外部送件核准。完整 ordered intent 與 captured bytes／digest／filename／MIME／caption 保留，不於送件前重讀改寫後的 source。只有實際 canonical save 產生明確的 saved external output；它是含原 delivery ID 的 queued-not-delivered 事實，不是假 local mailbox publication，不投影到來源群組或其他 direct chat，也不把 private provider draft 當完成報告。provider 在實際 save 後失敗仍保留已保存事實；只有 queue 成功但 canonical save 缺失／拋錯／偽造，不宣稱正式 entry 已保存。

來源與收件 chat 的 semantic binding／route、原 account／generation、鏈上相關 personas 及已捕捉的唯一 durable binding leases 一直保留至 queue／SQL commit。來源或目標 Stop、archive／delete、換帳號、persona／binding／route 修改後還原均不能恢復舊 grant；純導航、presence／unread／updatedAt 不改 persona。失效的 channel review 退休 exact broker waiter；本機 read 的 final runtime dispatch 另驗同步 captured scope，舊讀取核准不能呼叫 helper。未宣稱 persona 變更會主動退休所有 local read waiters，也不宣稱跨 process exactly-once、queue／chat／CAS 原子性或召回已 admitted 的 I/O。

新增 core 4 methods（23 parameter cases＋1 standalone failure case）及 actual App 3 methods／48 parameter cases。使用隔離真實 stores、原生核准入口、bookmark／receipt-aware in-process helper、假 provider／HTTPS downloader／connector，以及完整 CustomDump 狀態比較；不碰真實 credentials 或外部傳輸。覆蓋 owner→peer→owner、錯誤或缺少 acquisition、source 與 send 同意、reopen、provider failure after saved receipt、17 種 App lifecycle／connection／navigation 情境和 12 種 local／HTTPS consent 情境。queue 日期預期以該 store 的毫秒 codec 完整 round-trip 比較，不省略 payload 欄位，也不宣稱浮點日期無精度損失。

較早 App 聚焦失敗含 fixture API／存取控制／wire-field 編譯錯誤，首次模型目錄未載入，以及 queue 日期 codec 比對不一致；均修正 fixture／完整預期，沒有降低產品 catalog、MIME、工具協定或權限 guard。`v9` 僅首個 case 的 catalog readiness race 共 2 issues，provider requests 與 mailbox messages 皆未開始；fixture 現等待實際可用 catalog。最後 `mailbox-channel-app-focused-v10.log` exit 0：core 39 tests／3 suites＋App 29 tests／5 suites，合計 68 tests／8 suites，包含前景 direct／delegated group／原 group mailbox 回歸。

舊 `mailbox-channel-core-full-final-v1.log` 不是通過證據：135 XCTest 通過，但 App 與 Agents targets 有失敗，包含隔離的 `agents.json`／`workflows.json`／`runs.json` 出現 Cocoa 257／POSIX 1。保留原檔案保護設定，不繞過 macOS 保護。解鎖後，最後接線 source 的完整串行 `mailbox-channel-app-full-final-v2.log` exit 0：17 個 Swift Testing target summaries 合計 2,124 tests／255 suites，另 17 個 XCTest bundles 合計 135 tests／0 failures；App target 為 775 tests／102 suites。兩項 opt-in installed Codex live tests skipped，不算外部驗收；既有 CoreData NSXPCConnection 診斷仍存在，相關 tests 通過，不宣稱修復。

`mailbox-channel-app-native-final-v2.log` 的 `Filicon App`／arm64 Debug BUILD SUCCEEDED；`mailbox-channel-app-native-verify-final-v2.log` 與全新 standalone `MailboxChannelPackage/Filicon.app`／`mailbox-channel-app-package-final-v2.log` 均 exit 0，四個 executables、app／XPC entitlements 與 deep strict codesign 通過。`mailbox-channel-app-localization-final-v2.log` 七語各 1,815 keys／0 missing。standalone 等同一 `.build` 的完整測試結束後正常完成，沒有新增 UI layout／翻譯，不把文字鍵完整度當全翻譯語意或真人驗收。此為隔離 Debug／ad-hoc gate，不是 Developer ID release／公證；未執行列印的 launch smoke。`git diff --check` 通過，日誌／隔離產物留於忽略的 `.build/validation/`。

**仍未完成**：group-origin／manual mailbox 與 inbound shared runner 的 channel publication／canonical host 接線、其餘路徑的 delivery-failure model follow-up、安全 CAS preview／open，以及 live Slack／Discord／OAuth、真人／VoiceOver／最低 macOS、Developer ID release／公證。direct-peer mailbox 的 failure follow-up 尚待實際路徑驗證，不因共用 direct runner 就宣稱完成。AGENT-02／整體 partial、48 分類（42 個歷史 complete／5 partial／1 NA）不變。本節只取代下方歷史的 bound-direct peer mailbox publication 缺口；未 push、啟動或重啟使用者 App／Xcode，未改真實資料。

## 已核准委派到其他群組的外部送件

2026-10-06 接續 `fd2ee0f`，reference HEAD 仍為 `a9f633e09d49a85829b8236331b9e21f7e612634`。`agent-to-agent-messaging.ts` 對 group target 使用 `postToGroup`，不是把背景 draft 貼回來源房間；本批在 App 的實際 `runGroupDelegation` → `GroupConversationResponder` → `savedBackgroundGroupPublisher` 安裝 host-bound channel factory。原 mailbox `drain`、inbound runner 不因共享 session 取得此能力。

源頭的 `ToolContext`／獨立核准卡／source consent 維持原群組或 bound direct conversation；connection 與 queue owner 使用真正回覆成員，不借用原發起者的 credentials。canonical destination／author 是 host 固定的目標 group／actual agent，不是模型可選參數。reply directory 必須與實際目標群組一致，才能保留該群組內有效 local quote；缺省的跨聊天拒絕仍保留，沒有把來源 quote 或另一聊天 receipt alias 自動匯入目錄。

`SendToAgent` 核准不代替 source read、每次 redirect 或 external send 核准；即使 generic auto-review allow 也要顯示新的完整送件核准。source 與 queue 使用 captured bytes／digest／filename／MIME／caption，不重讀已變更的 source。正式群組 entry 來自實際 queue ID、保留 actual author／quote／完整 intent，同回合 exact call replay 不重送；存檔後可重開，不將 private draft、外部 entry 或未分享的來源 history 寫入無關 direct chat。

App 同步 capture 原 account／dispatch／來源 binding、route 與來源／目標 group 的 semantic identity；相關 persona／membership／group metadata 修改後還原、Stop／account transition 會關閉原 lifetime，final durable queue save 仍持有既有同步 guard。presence／unread／updatedAt、speaker offset 和純粹導航不撤銷 persona。失效的 channel review 會取消 exact broker waiter，不須另按核准或等五分鐘 expiry；native direct review 先驗 scope 才可保存，不恢復 stale owner。已 queued 的訊息不宣稱可召回，queue／chat／CAS 不是跨 stores 原子交易。

新增本機 read 測試抓到有效產品缺口：`delegated-group-channel-local-red-v1.log` exit 1，group／direct 兩個 persona-ABA cases 共 4 issues，舊讀取核准雖最終沒有入列，仍已呼叫 helper。現將 channel lifetime 傳入 `AuthorizedAgentFileReader` 的 read checks 及 `LocalToolRuntime.perform` dispatch validator，在 workspace bookmark／permission await 後、helper dispatch 前拒絕，不降低原 bookmark／policy／receipt 防護或假裝撤回已 admitted 的讀取。

新增 5 test methods／38 parameter cases，以隔離 AppModel、durable stores、真實 security-scoped bookmark、receipt-aware in-process helper、假 provider／connector／HTTPS downloader 與完整 CustomDump 值比對驗證。包含 direct／group 來源、delegation 和 send 分開、actual recipient connection／目標 group quote／canonical reopen、原 history 不洩漏、12 種 scope／config changes、native stale card、8 種 HTTPS／redirect 情境和 12 種 local read／send／revocation 情境。附件核准後替換 source 的 bytes，必須仍安裝原 bytes；拒絕 read、unsupported connector、Stop 及 persona-ABA read 不 dispatch、不留下 channel CAS 或 queue。

較早 `focused-v1` 是 cache permission 編譯失敗，`v2` 是 fixture 存取控制編譯失敗；`v3`／`v4` 遇到受限 macOS type／ScopedBookmarksAgent／離屏渲染服務，不當作產品紅燈。相同既有測試在必要系統存取下的 `v5` 通過；該輪僅新 fixture 的 `.bin` 被 macOS 映射為 `application/macbinary` 而受既有 MIME allow-list 拒絕（4 timeout issues）。沒有放寬產品檔案類型或跳過測試；fixture 改用必須保持 inert 的 `.html`，獨立預期 `application/octet-stream`。最後完整聚焦 `delegated-group-channel-focused-v6.log` exit 0：74 tests／9 suites，包含所有前景／reviewed background direct／group channel source 和 App 卡片回歸。七語 `delegated-group-channel-localization-final-v2.log` 各 1,815 keys／0 missing；沒有新增 UI layout／文字，不當作全翻譯語意或真人驗收。

最後完整串行 `delegated-group-channel-full-final-v1.log` exit 0：17 個 Swift Testing target summaries 合計 2,117 tests／253 suites，另 17 個 XCTest bundles 合計 135 tests／0 failures；App target 為 772 tests／101 suites。兩項 opt-in installed Codex live tests skipped，不算 live 驗收；既有 CoreData NSXPCConnection 診斷仍存在，相關 tests 通過，不宣稱修復。

`delegated-group-channel-native-final-v1.log` 的 `Filicon App`／arm64 Debug BUILD SUCCEEDED；`delegated-group-channel-native-verify-final-v1.log` 與全新 `DelegatedGroupChannelPackage/Filicon.app`／`delegated-group-channel-package-final-v1.log` 均 exit 0：四個 executables、app／XPC entitlements、deep strict codesign、KaTeX 0.16.45／20 fonts、Mermaid 11.16.0／72 notices 通過。standalone 封裝等待同一 `.build` 的完整測試結束後正常完成，沒有另啟 App；此為隔離 Debug／ad-hoc gate，不是 Developer ID release／公證，未執行列印的 launch smoke。`git diff --check` 通過，日誌／隔離產物留於忽略的 `.build/validation/`。

**仍未完成**：mailbox／inbound shared runner 的 channel publication／canonical projection，以及 group 等其餘路徑的 delivery-failure model follow-up；安全 CAS preview／open；live Slack／Discord／OAuth、真人／VoiceOver／最低 macOS、Developer ID release／公證。AGENT-02／整體 partial 和 48 分類（42 個歷史 complete／5 partial／1 NA）不變。本節只取代下方歷史的 delegated-group publication 缺口，沒有新增 schema 或真實帳號／聊天權限；未 push、啟動或重啟使用者 App／Xcode，未改真實資料。

## 委派送件的核准來源與正式聊天目的地分離

2026-10-06 接續 `8eac57a`，reference HEAD 為 `a9f633e09d49a85829b8236331b9e21f7e612634`。main 核對 `agent-to-agent-messaging.ts` 的 `runAgentInboundWake`：收件 agent 使用自己的 background session，而 `turn-runtime.ts` 的 channel `send-message` 保存在實際 run session transcript。本批先補共用 transaction 的必要契約，不將委派來源群組／聊天誤當成收件人的正式聊天。

host 可明確提供 canonical destination／author；來源 `ToolContext`、人類核准卡、source consent 和實際 connection 的 account／agent ownership 不改投。destination 是 host 資料，不是權限、模型參數或恢復後的新 grant；caller 仍須重驗原 scope，並保留 final lifetime／binding guards。direct author 必須是該 canonical chat ID，group author 必須是實際 owner agent；跨 destination 的 local quote 在 source read／review 之前拒絕。

只有實際成功保存且完整匹配的 canonical publication 才回傳另一聊天的 receipt，並明示其 UUID／short alias 不能當作來源對話的 reply target；不加入原 reply directory、不複製其他聊天 history。queue 已提交而 canonical save 缺失／取消／造假時仍回報 durable queued-not-delivered 事實，沒有假 local receipt 或自動重送；exact call replay 不重新審核、讀 source、排入或保存。

新增 6 個 test methods／20 個 standalone／parameter cases，使用實際隔離 SQLite repository、binding lease 和 durable channel queue，connector／source 由假服務替代，商業時間／IDs 受控，CustomDump 比較完整狀態及最少預期 mutation。涵蓋原 approval scope、實際 recipient chat receipt／重開、來源上下文、foreign quote、錯 author／context、binding ABA／late revocation、模型偽造 destination，以及 canonical callback 失敗後 exact replay。source fixture 驗證獨立 callback 與順序，不冒充 App 原生核准卡或真正本機／HTTPS permission 驗收。`channel-destination-focused-v4.log` exit 0：36 tests／3 suites；七語 `channel-destination-localization-final-v1.log` 各 1,815 keys／0 missing。較早編譯與預期未包含既有訊息短位址／scopeMismatch 的 fixture 失敗保留，不當作有效產品 baseline 紅燈；本缺口由來源／call-site 核對確認。

最後完整串行 `channel-destination-full-final-v1.log` exit 0：17 個 Swift Testing target summaries 合計 2,112 tests／252 suites，另 17 個 XCTest bundles 合計 135 tests／0 failures；App target 為 767 tests／100 suites。兩項 opt-in installed Codex live tests skipped，不算 live 驗收；既有 CoreData NSXPCConnection 診斷仍存在，相關 tests 通過，不宣稱修復。

`channel-destination-native-final-v1.log` 的 `Filicon App`／arm64 Debug BUILD SUCCEEDED；`channel-destination-native-verify-final-v1.log` 與全新 `ChannelDestinationPackage/Filicon.app`／`channel-destination-package-final-v1.log` 均 exit 0：四個 executables、app／XPC entitlements、deep strict codesign、KaTeX 0.16.45／20 fonts、Mermaid 11.16.0／72 notices 通過。standalone 為隔離 Debug／ad-hoc gate，不是 Developer ID release／公證，未執行列印的 launch smoke。`git diff --check` 通過，日誌／隔離產物留於忽略的 `.build/validation/`；測試技能保留受控依賴與完整值驗證，文件技能保留來源與尚未接線的界線。

**App 委派送件入口尚未接線。** 本批沒有替 `AgentMessagingSession.drain` 安裝 mailbox channel publisher，也沒有替 App 建立 recipient canonical scope、原生核准生命週期或該路徑的 failure follow-up。mailbox／delegated group／inbound publication／projection 與相應 failure routing、安全 CAS preview／open、live／真人／VoiceOver／最低 macOS／Developer ID release／公證仍待完成；AGENT-02／整體 partial 和 48 分類（42 個歷史 complete／5 partial／1 NA）不變。沒有新增 UI、持久 schema、真實帳號／聊天權限，未 push、啟動或重啟使用者 App／Xcode、修改真實資料。

## 已審閱的背景單獨聊天：外部送件與流程結果

2026-10-06 接續 `ed2053c`，reference HEAD 仍為 `a9f633e09d49a85829b8236331b9e21f7e612634`。main 核對 `source/host/extensions/transcript/turn-runtime.ts`：channel `SendMessage` 不限前景，background publication 也保存原 session 的 transcript。本批只補已有獨立 direct-session consent 的 routine／workflow，涵蓋 manual／scheduled 原生入口；不因目前選取另一聊天而改投。未審閱的 routine 不取得聊天 history／tools，activity acknowledgment／delivery-failure notice 不取得外部送件能力。

背景 task 的 channel proposal 仍須逐次人類核准；generic auto-review、背景 session consent 或 source read consent 都不等於送件同意。HTTPS source／每次 redirect／final send 分開審閱，queue 使用已捕捉 bytes／digest／filename／MIME／caption／目的地，不再次抓取核准後已變更的 source。history 只提供既有文字，不自動讀取或轉送舊附件；不支援附件的 connector 在讀取前拒絕。沿用原 bound agent／account 的唯一 connection，不借用 peer 或其他聊天。

account／dispatch scope、原 repository unique-binding lease 與 publication lifetime 的同步 guards 保留到最後 durable queue save，鎖定順序為 host scope／binding → parent／child publication，避免與 repository publication 顛倒。Stop、帳號／consent／definition／persona／binding／model／reasoning／hidden 的離開再返回、duplicate binding 及 connector／connection 更換，不能用舊核准復活；presence／unread／updatedAt 不當作 persona 變更。另一 repository 改綁的案例由 async canonical validator 拒絕，不把 per-instance lease 說成跨 process fence。已排入的真實 receipt 保留 queued-not-delivered 事實，不假裝取消已送件或自動重送。

失效的背景 source／send 核准卡會退休原 broker waiter，避免 canonical owner 已改綁而卡片保存失敗時一直等待；不為了存卡而復原另一 owner。成功保存的正式外部記錄才列入該 turn 的 explicit outputs，workflow 下一步取得這筆 canonical 結果與 history，不取得模型 private draft。每一步仍需新的核准；refresh／bootstrap repair 不重新發表 output 或送件。terminal queue failure 沿用原 bound member follow-up runner，在原聊天更正，不取得新的外部送件能力。

有效 baseline `background-channel-red-v2.log` 使用 `ed2053c` production，exit 1：4 個 manual／scheduled routine／workflow cases 沒有新核准、channel capability 為 false。`background-channel-expanded-v2.log` 另抓到已排入／已保存的 workflow 結果仍為空字串（4 issues），現改傳實際 saved receipt。前幾版編譯失敗屬 fixture，不當作產品紅燈；durable-rebind waiter 和 workflow output 的實際缺口未用放寬權限或斷言處理。

新增 8 個 test methods／60 個 standalone／parameter cases：核心同步 guards 2／4、真正 App background 6／56。包含原入口、15 類核准撤銷 × 2 種 task、逐次附件／redirect 核准、操作狀態更新、workflow 兩步與重開不重送，以及 actual queue failure 回原成員。採隔離 stores、假 provider／connector／downloader、受控商業時間與完整 CustomDump 值比較；原選取的另一聊天及未公開內容不被寫入或轉送。fixture 現等待下一張真實核准卡，而非把 workflow 兩步間的 idle 空檔當成完成。

`background-channel-integration-v1.log` 保留預設並行跑法的 28 issues，包括既有核准期限／routine 狀態與新 fixture 的步驟空檔；沒有略過失敗 methods 或放寬時間／權限。最後明確 `--no-parallel` 的 `background-channel-integration-v2.log` exit 0：96 tests／7 suites，所有上述 methods、原 foreground source／redirect 核准卡渲染、routine／workflow 舊入口及 failure follow-up 均通過。七語 `background-channel-localization-final-v1.log` 各 1,815 keys／0 missing；沒有新增 UI layout／文字，此 audit 不是全翻譯語意或真人可用性驗收。

最後完整串行 `background-channel-full-final-v1.log` exit 0：17 個 Swift Testing target summaries 合計 2,106 tests／251 suites，另 17 個 XCTest bundles 合計 135 tests／0 failures；App target 為 767 tests／100 suites。兩項 opt-in installed Codex live tests skipped，不算 live 驗收。既有 CoreData NSXPCConnection 診斷仍出現，相關 tests 通過，不宣稱已修好。

`background-channel-native-final-v1.log` 的 `Filicon App`／arm64 Debug BUILD SUCCEEDED，修正 source 實際編譯；`background-channel-native-verify-final-v1.log` 及新 `BackgroundChannelPackage/Filicon.app`／`background-channel-package-final-v1.log` 均 exit 0：四個 executables、app／XPC entitlements、deep strict codesign、KaTeX 0.16.45／20 fonts、Mermaid 11.16.0／72 notices 通過。standalone 是 Debug／ad-hoc gate，不是 Developer ID release／公證，未執行列印的 launch smoke。`git diff --check` 通過；日誌／隔離產物只留於忽略的 `.build/validation/`。Swift Testing／CustomDump／Dependencies 技能驗證受控原入口與完整值，文件技能保留來源、歷史失敗與尚未完成的邊界。

**仍未完成**：mailbox／delegated group／inbound shared runner 的 channel publication、canonical projection 與相應 failure routing；locators 的安全 CAS preview／open；真實 Slack／Discord／OAuth、真人／VoiceOver／最低 macOS、Developer ID release／公證。AGENT-02／整體 partial 和 48 分類（42 個歷史 complete／5 partial／1 NA）不變。本節只取代下方歷史的 reviewed routine／workflow background direct 缺口，不宣稱任意 background runner、跨 process exactly-once 或 queue／chat／CAS 跨 store 原子性。未 push、啟動或重啟使用者 App／Xcode，未改真實帳號／群組／聊天。

## 外部送件失敗後通知原代理人

2026-10-06 接續 `89e5a35`，reference HEAD 仍為 `a9f633e09d49a85829b8236331b9e21f7e612634`。main 核對 `background-wakes.ts` 的 `runChannelFailureWake`、`session-runtime.ts` 的原 agent background session，以及 `channel-messaging.ts` 的失敗提醒：不是新的人類訊息或權限，須以沒有 channel target 的 `SendMessage` 在 App 更正先前送達說法，不默默重送。本批補原前景 bound direct 的 terminal delivery failure → 原 account／agent／canonical chat → shared direct runner；saved-group 仍保留原生失敗狀態，不因此啟動全群組回合。legacy nil-origin／listener failure 不猜測收件聊天。

host 從 authoritative dead-letter queue 與已保存的 exact canonical publication 建立有界提醒。只提供 delivery ID、平台／目的地 ID、attempts 及 allow-listed typed reason；raw connector／server error、token、outbound text、任意附件 URL／filename／alt／bytes 不加入提醒。一般 transport／legacy 無型別失敗只能說「未確認送達」，不能推論收件人什麼都沒收到。原 persona／聊天 history 維持，但提醒只在 request 中暫存，不保存假的 user row，也不將它當作記憶建議、episode 或 synthesis 的人類證據。

durable `ChannelFailureFollowUp` 在模型執行前保存一次 admission。completed／failed／cancelled 不重播；重開遇到 running 轉 interrupted，避免重複已可能發表的更正，不把舊 spinner 當成仍在執行。原聊天忙碌時先不 claim；不在側欄首頁時只載回 exact canonical owner，不跟隨目前選取或新增聊天。hidden／刪除／封存／歧義 binding／外帳號／無工具 provider 拒絕，不回退其他聊天。corrupt bookkeeping 在重寫前拒絕；claim／finish／acknowledgment 保存失敗回滾完整 state，非有限日期拒絕，完成時間不因倒退時鐘早於 admission。

原 repository binding lease、account generation／scope、provider／model／reasoning 及 persona identity 維持到最後 publication／review-card／SQL save。Stop、acknowledgment、帳號或 binding／hidden／provider／model／reasoning／persona 的離開再返回，以及同一 App 的實際側欄隱藏、成員編輯／封存操作，均同步退休原回合；遲到且忽略 cancellation 的 provider 不能追加文字或借用較寬 finalization lease。status／unread／updatedAt 等 operational changes 不當作 persona 變更。取消只清理原 run／review IDs，不覆寫另一 owner 的 history。這是本機 admission／lifetime fence，不是跨 process exactly-once 或 queue／chat 跨 store 原子交易。

有效 baseline `channel-failure-wake-red-v2.log` 使用 `89e5a35` production，exit 1：真正 App 的 terminal failure 沒有進入原 bound member runner（1 test／1 suite／1 issue，requests 為 0）。接線後的隔離 bootstrap 測試另抓到帳號 restoration 的既有 cancellation 會提前消耗新 claim；`channel-failure-wake-app-v8.log` 的暫時 stack 證明路徑為 restoreAccount → cancelAutoReviewApprovals → cancelConversationWork。現待帳號與 bootstrap 完成才 admission，最後來源已移除診斷輸出。另修正 acknowledgment optional state mutation 的 Swift exclusivity crash；沒有略過取消情境。

`channel-failure-wake-focused-v12.log` 的兩項失敗是 fixture 誤以為未支援的 `channel` 會回傳一般 executor error。真正 ToolLoop schema 在 executor 前拒絕 unknown property，既有 interactive bridge 讓該 protocol error 結束回合；沒有修改 ToolLoop／bridge 或宣稱模型一定能接續更正。最後 App fixture 要求 exact typed rejection、failed admission、零 local correction／新外部送件／核准。另一純 executor bypass 測試確認即使不經 schema，unsupported channel 仍不能發表或消耗兩筆本地 publication 額度。其餘編譯、fixture 日期精度和斷言修正日誌保留，不當作新的產品安全紅燈。

最後聚焦 `channel-failure-wake-focused-final-v15.log` exit 0：22 tests／3 suites，包含 80 個 standalone／parameter cases（notice 5 methods／15 cases、channel service 10／32、真正 App 7／33）。涵蓋原 runner 實際 `SendMessage` 更正、private draft／silence／provider failure、busy／unselected／off-page／重開、14 種遲到 publication 撤銷、實際開啟 memory suggestions＋episodes／synthesis 仍無寫入、typed reason privacy、corrupt／rollback／nonfinite clock 和 terminal no-replay。使用隔離 stores、假 connector／provider、受控商業時間與完整 CustomDump 值比較；另一聊天完整值及原一次 external send 不變，不使用真實帳號或模型。

最後完整串行 `channel-failure-wake-full-final-v1.log` exit 0：17 個 Swift Testing target summaries 合計 2,098 tests／250 suites，另 17 個 XCTest bundles 合計 135 tests／0 failures；App target 為 761 tests／99 suites。兩項 opt-in installed Codex live tests skipped，不算 live 驗收。`channel-failure-wake-localization-final-v1.log` 七語各 1,815 keys／0 missing；本批未新增 UI layout／文字，不新增真人／VoiceOver 驗收。

`channel-failure-wake-native-final-v1.log` 的 `Filicon App`／arm64 Debug BUILD SUCCEEDED，新 notice／record 實際編譯；`channel-failure-wake-native-verify-final-v1.log` 及新 `ChannelFailurePackage/Filicon.app`／`channel-failure-wake-package-final-v1.log` 均 exit 0，四個 executables、app／XPC entitlements、deep strict codesign、KaTeX 0.16.45／20 fonts、Mermaid 11.16.0／72 notices 通過。standalone 為 Debug／ad-hoc，不是 Developer ID release／公證，未執行印出的 launch smoke。`git diff --check` 通過；日誌／隔離產物只留於忽略的 `.build/validation/`。Swift Testing／CustomDump／Dependencies 技能用於受控原入口與完整值斷言；文件技能保留實際接線與驗收界線。

**後續範圍**：本批原列的 reviewed routine／workflow background direct 缺口由上節接續；mailbox／delegated group／inbound shared runner 的 channel publication、canonical projection 與相應 failure routing、locators 的安全 CAS preview／open，以及真實 Slack／Discord／OAuth、真人／VoiceOver／最低 macOS、Developer ID release／公證仍保留。AGENT-02／整體 partial 和 48 分類（42 個歷史 complete／5 partial／1 NA）不變。本節只取代下方歷史「前景 bound direct 沒有 delivery-failure model follow-up」的缺口；不保證模型遵循更正文案，也不擴大任何工具 grant。未 push、啟動或重啟使用者 App／Xcode，未改真實帳號／群組／聊天。

## 前景外部送件的正式聊天記錄與狀態恢復

2026-10-06 接續 `782f850`，reference HEAD 仍為 `a9f633e09d49a85829b8236331b9e21f7e612634`。main 核對 `source/host/extensions/transcript/turn-runtime.ts` 的 channel canonical publication，以及 `send-message-shaping.ts` 的 source URL／file name／alt／thread。這批只補兩條已核准的前景 bound direct／saved-group：queue receipt 對應原聊天中一筆正式記錄；取得實際保存的 message ID／shortAddress 後才回傳 local saved receipt。原 local quote 與 platform thread 分開，完整 ordered URL／alt 和 first-image 契約未送出的圖片保留；實際 transport 仍只有已核准的 outbound。

`ExternalChannelTranscriptPublication` 是有界、唯顯示的 typed evidence，不是 source／帳號／重試／模型權限。文字、目的地、原作者／run／call、附件 digest／filename／MIME／byte count 和 queued timestamp 不可改名或改投；只有 authoritative outbox 的 queued／sending／retrying／delivered／dead-letter 狀態與 attempt／delivery timestamp 能前進，terminal 不被舊快照降級。direct 保留完整歷史、reactions、持久短位址和 read-state；group 沿用原保存／未讀／引用／討論串。附件沒有 alt 時仍是一筆可見 activity，不漏掉未讀、短位址或引用導航；status refresh 不重複計數。相同 caption 的兩筆不同目的地送件各自可取得 receipt，原每 turn 兩筆額度及 group budget 不放寬。

durable queue 先提交並快取真實 queued receipt。聊天保存失敗、Stop／cancel 或 callback shape 不符時，不捏造 saved receipt，也不以失敗為由重送；兩秒既有狀態 refresh／bootstrap 可用同一 delivery ID 補記或更新原記錄。repair 只讀 outbox，不執行 connector、source read／download、approval 或 member turn。當前 account／generation、active original agent、unique bound direct／非 hidden／未刪除、原 group member／完整 immutable owner 及最終同步 commit fence 都須有效；legacy nil-origin 不猜測聊天。original foreground lifetime 退休仍禁止該回合追加，但原已核准 outbox 的 display-only repair 可以在目前有效 owner 下完成。queue／chat／CAS 仍非跨 store 原子交易，沒有新增跨 process exactly-once 保證。

direct repository 在最終 actor write 保存舊 UI snapshot 尚未載入的新 external row，拒絕重標 publication 或帶動 delivery evidence；載入後的明確 native deletion 則由既有 activity receipt 區分，不被 repair 加回。group projector 也不呼叫 responder、不耗回覆 budget，兩條路由的 UI 只更新原 stable row，不整批取代正在串流或尚未載入的歷史。

direct／group 共用原生唯讀送件卡，七語顯示標題與五種狀態；queued 提示明確不是 delivered，first-image omissions 仍可見。exact URL／query、任意 filename／alt 原樣換行，只是 inert locators，不抓 remote bytes、不開啟來源、不新增 CAS preview／open。generic retry／dismiss 對帶 external evidence 的 widget 一律拒絕，即使修改 widget kind 亦不取得執行能力。修正 19 個既有相關狀態翻譯，新增一個七語 title key；獨立預期用語檢查避免翻譯自我比對，這不是全 catalog 語意驗收。

有效 baseline `channel-transcript-red-v1.log` 使用 `782f850` production 與新增原 App assertions，exit 1：2 methods／2 suites／6 issues 重現成功排隊卻無 canonical local row。完整 `channel-transcript-full-final-v1.log` 是 nested `#require` fixture macro 編譯失敗，不當產品紅燈；v2 執行後的 20 issues 是一處 fixture 使用未受控 wall-clock 的 sub-millisecond reopen 比對，以及 19 個舊 attachment success assertions 仍要求沒有 local saved receipt。已改成固定核心商業時鐘和更強的成功完整 row／重新開啟存檔比對，拒絕、Stop、account／membership／connection、queue／quota 故障情境仍須零新增 row／零送件，沒有跳過或降低拒絕邊界。

新增核心 13 methods／35 parameter cases、App recovery 一個方法／四種情境、畫面／inert actions 兩個方法；既有實際 App 文字／附件成功情境亦檢查 exact canonical evidence。SQLite 保存故障、回滾、terminal replay、stale full／paged snapshot、native deletion、owner／ID collisions、被撤銷的最終 commit、group 重開與 callback race，以及 queue 成功後 chat 保存失敗／cancel／forged receipt 均使用隔離 stores、受控 dependencies、fake connectors／downloader 和完整 CustomDump 值比對。App recovery fixture 重跑原 host 的 reconcile；core store 的 reopen 不冒充新 App bootstrap 或 live 平台驗收。

最後聚焦 `channel-transcript-focused-final-v7.log` exit 0：31 tests／5 suites（core 13／1、App 18／4），包含新增正式記錄、原 direct／group 文字與完整群組附件測試。原成功附件情境重新開啟自己的 group／agent 存檔，比對實際可見 row、完整來源與未送出圖片；失敗情境仍禁止 saved acknowledgment 和新增正式 row。較早 v6 的 43 tests 是不同聚焦集合，不取代最後 v7。

真正 unshown NSHostingView 產生七語 × 280／680 points × 明暗 × 五種 delivery status，共 140 張 PNG，存於 `channel-transcript-card-renders/`。每張檢查原生 fitting bounds 和全文末尾 marker；exact query、全部 URL／alt 與 inert actions 另用完整值 assertion。main 逐張檢視其中 17 張最後來源的代表畫面，涵蓋七語、兩種寬度、明暗與所有五種狀態：附件 metadata、完整 URL／首尾 alt、first-image omissions 與 queued 提示沒有截斷或重疊。沒有聲稱人工看過全部 140 張，也不當作完整 transcript viewport／真人 mouse、keyboard focus／VoiceOver 驗收。

`channel-transcript-full-final-v3.log` 因回合中斷停止，沒有完整結果或 exit，不當作 green。重新跑最後來源的完整串行 `channel-transcript-full-final-v4.log` exit 0：17 個 Swift Testing target summaries 合計 2,076 tests／247 suites，另 17 個 XCTest bundles 合計 135 tests／0 failures；App target 為 754 tests／98 suites。兩項 opt-in installed Codex live tests 依既有設定 skipped，不算 live 驗收。`channel-transcript-localization-final-v1.log` 七語各 1,815 keys／0 missing。

`channel-transcript-native-final-v1.log` 的 `Filicon App`／arm64 Debug BUILD SUCCEEDED，確認新 domain／projection 檔案實際編譯；`channel-transcript-native-verify-final-v1.log` 及新的 `ChannelTranscriptPackage/Filicon.app`／`channel-transcript-package-final-v1.log` 均 exit 0，檢查 version 0.1.0／build 1、四個 executables、app／XPC entitlements、deep strict codesign，以及 KaTeX 0.16.45／20 fonts 和 Mermaid 11.16.0／72 notices。standalone 為 Debug／ad-hoc，不是 Developer ID release／公證，未執行 script 印出的 launch smoke。既有 SDK／CoreData／macro 診斷不宣稱由本批修復。`git diff --check` 通過。日誌和隔離產物只留於忽略的 `.build/validation/`。Swift 測試／CustomDump／Dependencies 技能用於原 App 入口及完整值比較；SwiftUI 技能用於有界、唯讀原生卡和七語畫面；文件技能保留最新完成範圍與歷史紀錄。

**仍未完成**：delivery-failure model follow-up；background direct／mailbox／delegated group／inbound shared runner 的 channel publication 及其 canonical projection；locators 的安全 CAS preview／open；真實 Slack／Discord／OAuth、真人／VoiceOver／最低 macOS、Developer ID release／公證。AGENT-02／整體 partial 和 48 分類不變。未 push、啟動或重啟使用者 App／Xcode，未改真實帳號／群組／聊天。本節只取代下方歷史紀錄的前景 canonical transcript／recovery／UI 缺口，不取代其他待驗收項目。

## 外部送件的原始對話保存

2026-10-06 接續 `ffcbc67`，reference HEAD 仍為 `a9f633e09d49a85829b8236331b9e21f7e612634`。前景 bound direct／saved-group 的已核准送件現在保存原 route、conversation、sender／name、run／call、local reply quote 及完整 parsed intent。intent 保留所有 ordered source URL／alt，包括 first-image 契約不送出的圖片；實際 transport 仍只收到原 outbound，不因此讀取其他 source。這是補回正式聊天紀錄所需的保存基礎，**本批尚未產生 canonical external-publication transcript 或模型失敗通知**。

來源與 queue row／authorization 在同一 channels envelope 保存，寫入失敗整筆回滾；不是 queue／chat／CAS 跨 stores 原子交易。cached、fresh lifetime 和重開後的相同 idempotency key 都要求完全相同來源，不允許改 conversation／sender／run／call／quote／intent 或移除來源。重試與 terminal failure 保留原 row／source；原 cached receipt 仍只是最初 queued 狀態，不是目前 delivered 證據。來源只有 consistency／size bounds，不能授權 source access、收件連線、聊天寫入或恢復模型。正式 projector 仍須獨立驗證當前 canonical owner／destination。

模型不能指定 host provenance；只有兩條既有前景入口加入它，background／mailbox／delegated group／inbound 不繼承。legacy human／scoped queue 保持 `origin == nil`，不猜測或自動遷移到聊天；含損壞來源的 envelope 在重寫或 sending recovery 前拒絕，保留原 bytes。既有外部核准、account／lifetime／configuration revision、附件 quota 和不可召回已排隊訊息的界線不放寬。

有效 baseline `channel-origin-red-v2.log` exit 1：保留新增 App assertions、使用原 `ffcbc67` production，2 methods／2 suites／36 parameter cases 中 6 issues 重現沒有來源欄位。`channel-origin-red-v1.log` 的 nested compiler sandbox 拒絕沒有執行測試，不當產品紅燈。`channel-origin-focused-v2.log` 的 62 App issues 發生在受限系統服務的本機 bookmark／離屏 render；相同最後來源在具備必要本機系統存取的 `channel-origin-focused-v3.log` exit 0，48 tests／5 suites，包含完整 direct／group 既有入口回歸，沒有降低產品 sandbox 或跳過失敗測試。

新增 8 個方法／47 parameter cases，另加 3 個 strict model-fields cases，共 50 個新增 cases；既有 6 個 App 核准成功 cases 另比對實際 host source。隔離 stores、固定核心 identity／商業時間、fake connectors／downloader 與完整 CustomDump 值比對涵蓋文字／附件／gallery、source bounds、保存故障、Stop／cancel、重開／重試／terminal failure、損壞來源和 legacy rows。保存完整 intent 不等於額外 source fetch、local publication 或 remote delivery。

最後來源的完整串行 `channel-origin-full-final-v1.log` exit 0：17 個 Swift Testing target summaries 合計 2,060 tests／245 suites，另 17 個 XCTest bundles 合計 135 tests／0 failures；App target 為 751 tests／97 suites。兩項 opt-in installed Codex live tests 依既有設定 skipped，不算 live 驗收。`channel-origin-localization-final-v1.log` 七語各 1,814 keys／0 missing。`channel-origin-native-final-v1.log` 的 `Filicon App`／arm64 Debug BUILD SUCCEEDED，並確認新來源檔案實際參與編譯；`channel-origin-native-verify-final-v1.log` 及新的 `ChannelOriginPackage/Filicon.app`／`channel-origin-package-final-v1.log` 均 exit 0，驗證 version 0.1.0／build 1、四個 executables、app／XPC entitlements、deep strict codesign 及離線 KaTeX／Mermaid。standalone 為 Debug／ad-hoc，不是 Developer ID release／公證；沒有執行 script 印出的 launch smoke，既有 SDK／CoreData／macro 診斷不宣稱由本批修復。`git diff --check` 通過。

Swift 測試／CustomDump／Dependencies 技能用於原 App tool loop、受控依賴與完整狀態比對；文件技能保留保存基礎與未接線流程的界線。日誌及隔離產物只留於忽略的 `.build/validation/`；本批沒有新增 UI 或截圖驗收。

**仍未接線**：canonical external-publication transcript／recovery／UI、delivery-failure model follow-up，以及 background direct／mailbox／delegated group／inbound shared runner 的 channel publication。live 帳號／服務、真人／VoiceOver／最低 macOS、release／公證仍待驗收，AGENT-02／整體 partial 和 48 分類不變。未 push、啟動或重啟使用者 App／Xcode，未改真實帳號／群組／聊天；下方歷史驗收紀錄保留。

## 已綁定成員的前景單獨聊天頻道送件

2026-10-06 接續 `048a710`，reference HEAD 仍為 `a9f633e09d49a85829b8236331b9e21f7e612634`。已綁定有效 agent 的前景 direct chat 現在支援 `SendMessage channel` 的文字、本機附件及 HTTPS 附件，沿用下節群組的 source／send 分開核准、captured bytes、first-image caption 和 quota-backed CAS。收件連線屬於實際 bound agent，不是聊天 UUID、目前選取的聊天或另一位成員；tool receipt 的 sender 仍保留原 direct conversation identity。

沒有 binding、自身連線缺失／歧義、外帳號／peer 連線或不支援附件時，先拒絕而不讀檔、下載、排隊或回退本地 publication。只有這條前景入口取得 channel capability；reviewed background direct-session routine 不繼承。`conversations` 的 binding、provider／model、hidden 狀態或刪除會同步退休原 lifetime，即使改回相同值也不復活；Stop／account transition 在首次 await 前關閉，approval 註冊前後、broker activation 後及返回後重驗捕捉的 owner／generation。單純換到別的聊天或改標題不撤銷原送件；在別的聊天不能代替原核准。

本機 read、每個 HTTPS 原 URL／redirect 與精確 external send 各自要求同意，auto-review 開關不代替人類決定。核准卡保留完整 caption、目的地、檔名／MIME／大小／SHA-256／exact source URL、未送出的圖片與 queued-not-delivered／Stop 提示。核准後送捕捉的同一份 bytes，不重新開啟 pathname；安裝後連線撤銷可以留下孤立 CAS，由 quota inventory 計費，但不得入列。既有每附件 8 MiB／image 5 MiB、local helper transport bound、durable queue revision／retry 防護不放寬，也不宣稱跨 store 原子性或已排隊訊息可召回。

direct review card 現在也保存完整 `agentMessage`。renderer 只翻譯 host 固定的核准標題、finding／target wrapper 及 typed approve／reject actions；自訂標題、任意 payload、URL query、檔名和其他 action labels 原樣保留。新增 saved-card 語言切換與完整 presentation 比對；法／西／日／韓／繁中／簡中共修正 11 個既有相關翻譯，沒有新增 keys，也不把此局部修正當作全 catalog 語意驗收。

有效 App baseline `direct-channel-baseline-v1.log` exit 1：保留新 fixture、使用原 `048a710` AppModel，1 test／1 suite 重現沒有獨立 channel review／queue。最後聚焦 `direct-channel-focused-final-v3.log` exit 0：96 tests／10 suites，包含既有群組文字／附件、queue、local execution fence、auto-review、typed card action 及 reviewed background direct-session。新增 direct suite 為 7 個方法／94 parameter cases，使用隔離 stores、fake provider／connectors／downloader 和必要的隔離 LocalProcessHost／HMAC，覆蓋拒絕、Stop、account／binding／route ABA、連線撤銷、pathname 改變、redirect denial、first-image 與 corrupt-image。早期 fixture 編譯、等待錯誤 card ID 與 OCR 把網址 `2` 認成 `Z` 的失敗保留日誌，不當產品紅燈或 URL mutation 證據。

真正 pending-review 的 unshown NSHostingView 產生 source／send 七語 × 340／620 points × 明暗共 56 張 direct card PNG，位於 `direct-channel-cards-final-v3/`。main 逐張檢視其中 14 張，涵蓋全部七語的 source／send、兩種寬度與明暗；全文首尾、URL、附件 metadata、未送出的圖片、提示及核准／拒絕按鈕沒有截斷或重疊。OCR 檢 marker，exact query／full details 由另一路完整值 assertion 檢查。`direct-channel-localization-final-v1.log` 七語各 1,814 keys／0 missing。這些離屏畫面不是完整 transcript viewport 捲動、真人 mouse／keyboard focus、VoiceOver 或最低 macOS 驗收。

最後來源的完整串行 `direct-channel-full-final-v1.log` exit 0：17 個 Swift Testing target summaries 合計 2,052 tests／244 suites，另 17 個 XCTest bundles 合計 135 tests／0 failures；App target 為 751 tests／97 suites。兩項 opt-in installed Codex live tests 依既有設定 skipped，不算真實模型／服務驗收。`direct-channel-native-final-v1.log` 的 `Filicon App`／arm64 Debug BUILD SUCCEEDED；`direct-channel-native-verify-final-v1.log` 及新的 `DirectChannelPackage/Filicon.app`／`direct-channel-package-final-v1.log` 均 exit 0，檢查 version 0.1.0／build 1、四個 executables、app／XPC entitlements、deep strict codesign 和離線 KaTeX／Mermaid resources。原生建置沿用既有隔離 DerivedData 與限定的 `--xcode-debug` 規則；standalone 是 Debug／ad-hoc，不是 Developer ID release／公證。沒有執行 script 印出的 launch smoke；既有 SDK／CoreData／macro 診斷不宣稱由本批修復。`git diff --check` 通過。

Swift 測試／CustomDump／Dependencies 技能用於原 App tool loop、受控 dependencies、固定 identity、隔離故障與完整值比對；SwiftUI 技能限定翻譯 typed host UI 並驗證七語真實卡片。文件技能保留此入口與其他路由的界線。日誌、PNG 和隔離產物留在忽略的 `.build/validation/`。

**仍未接線**：background direct、mailbox、delegated group、inbound shared runner 的 channel publication，canonical external-publication transcript 與 delivery-failure model follow-up。原 inbound 一次純文字 reply 不變；live Slack／Discord／OAuth、真人／VoiceOver／最低 macOS、release／公證仍待驗收，AGENT-02／整體 partial 及 48 分類範圍不變。未 push、啟動或重啟使用者 App／Xcode，未改真實帳號／群組／聊天。本節只取代下節前景 bound direct 缺口，其餘歷史紀錄保留。

## 前景群組的 channel 附件與 HTTPS source 核准

2026-10-06 接續 `88aae1c`，reference HEAD 仍是 `a9f633e09d49a85829b8236331b9e21f7e612634`。main 再讀 `source/shared/channel-messaging.ts`，保留文字取第一個 image URL＋text caption，以及 standalone attachment URL／alt；本批只接上真正前景 saved-group 的附件能力，取代下節 text-only App 邊界，不當全 route 或 live 平台完成。

`AgentChannelAttachmentSource` 將 preparation、CAS install 和 queue 分開。本機沿用 exact authorized root 的 reader；HTTPS 原 URL 和每個 redirect 都需獨立、fresh 人類核准，目的地送件核准不能授權 source fetch，generic auto-review allow 也不代替它。選取自身唯一 enabled connection／registered connector 後，若介面不支援附件，先拒絕而不要求 file／download access。remote source filename 在問核准前驗證，不接受 host image IDs；下載結果重驗 original reference、非空／長度，不信 declared MIME。圖片由真正 decoder 驗證，metadata 用同一 pure projector，沒有 projection 階段 blob 寫入或 source pathname reopen。

下載沿用既有 ephemeral、無 cache／cookies／credentials 的 bounded HTTPS GET，原 downloader 的 timeout、reviewed redirect 上限／loop／TLS 規則不降低。每 attachment 的 host bound 為 8 MiB，image 5 MiB，local helper 10 MiB transport 不是額外 quota；connector 25 MiB 不允許繞過 host 每記錄／總儲存限額。這不是 DNS pinning、全面 private-IP 封鎖或真實網路驗收。

送件 review 保留完整 caption、own connection／platform:chat、filename、MIME、跟隨 App 語言的 size、SHA-256 和 exact source URL。first-image 模式另列出所有未送出的 URL／alt；排入 queue 不代表 delivered，Stop 不召回已入列訊息。核准後以 captured immutable bytes 做 quota reservation／CAS install，不重新開啟來源。channel inventory 納入 ledger，active 與 retained quarantine 相同 digest 的兩份實體 bytes 分開計費。install 成功而 queue 失敗仍可能留下 orphan CAS，reconciliation 會計入；不宣稱跨 stores 原子交易、exactly-once 或跨 process CAS。

有效 App baseline `channel-attachment-native-baseline-red-v3.log` exit 1：1 test／3 issues，在還原原 AppModel、保留新 fixture 的狀態，重現 attachment capability 未接線，沒有 local read review／結果／queue；之後恢復本批 forward diff。v1 fixture 編譯、v2 未等 Task 開始即讀 finished 狀態不是有效產品紅燈。早期 focused-v2 的 error enum 拼字、v4 quota fault fixture 未辨認 UUID-keyed Codable array、v5 dynamic localization overload、v6 OCR 將 Latin a 視為 Cyrillic confusable，亦保留日誌但不當產品證據；exact URL 仍由獨立 state assertion 檢查，不靠 OCR confusable 字元認定 equality。

完整串行 `channel-attachment-full-final-v1.log` exit 1：新增附件 routes 通過，但既有 `stoppingAnActivityConfirmationRetiresAnAdmittedReviewWhoseCompletionDidNotSave` 在 local approval 返回後仍寫入隔離的 `activity-created.txt`。沒有略過該測試或以聚焦單獨通過當成全套通過。root cause 是同步退休 host scope，並未跨 local approval await 保存到 executor／runtime，actor cancellation 可以晚於 approval。

工具現在 capture 原背景 run／account execution check，policy／local approval await 後及 runtime bookmark resolution 後、helper dispatch 前重驗；不重新 lookup／capture 新 generation。Stop 不放寬核准、不把正常 denial 改成 permission。`channel-attachment-stop-fence-red-v3.log` exit 1：2 tests／1 suite／5 issues，以新增 capture-hook scaffold 但未啟用檢查的 executor，確定性重現 late allow、late deny、fresh generation 的舊回合未退休；這是 scaffold red，不冒充未新增 hook 的 HEAD unit baseline。v1 nested compiler sandbox 拒絕及 v2 async CustomDump autoclosure 編譯失敗不是產品紅燈。原 full-v1 的實際 App 寫檔失敗為獨立 integration 證據。新 runtime checkpoint 測試檢查 pre-bookmark／post-bookmark／pre-helper 三處，並明示已 admitted helper work 不可召回，只丟棄其晚到結果；正常有效回合的 local approval 控制組仍成功。

最後 source `channel-attachment-focused-final-v9.log` exit 0：85 tests／10 suites（core 23／3、channels 14／1、App 48／6），包含完整 RoutineDirectSessionTests、ProcessResultPresentationTests 及新增 retirement suite。source adapter 的 22 format/image、9 HTTPS、8 local 及 3 unavailable cases；真正 App 的 local 26、11 actual formats、HTTPS 26，以及 active/quarantine reconciliation 均以隔離 stores、fake connectors／downloader 和必要的隔離 LocalProcessHost／HMAC 驗證，不冒充 shipping XPC service 驗收。quota reserve／commit failure、source mutation、Stop／account／membership／connection、redirect denial、corrupt image 和排隊結果有完整 state／bytes 比對。沒有讀真實 Keychain、HTTP、群組或聊天。

真正 pending-review 的 unshown NSHostingView 產生 source＋send 各七語 × 340／620 points × 明暗，共 56 張新附件 PNG；原文字回歸另 28 張，共 84 張，位於 `channel-attachment-cards-final/`。OCR 檢 caption 首尾／destination／digest／excluded image 等 markers，state 另檢 exact details。main 重新檢視 v8 的 14 張覆蓋七語；v9 的 80 張 SHA-256 與 v8 一致，四張 Korean send cards 因 Type 翻譯修正變動，四張均逐張重檢。韓文 Type／Size／bytes 舊翻譯與日文 Size 冒號一併修正，新 size formatter 使用所選 App locale。`channel-attachment-localization-final-v2.log` 七語各 1,814 keys／0 missing；這不是全 catalog 語意或真人 gesture／keyboard focus／完整 transcript viewport／VoiceOver 驗收。

最終 gates 均 exit 0：完整串行 `channel-attachment-full-final-v2.log` 為 17 個 Swift Testing target summaries 合計 2,045 tests／243 suites，另 17 個 XCTest bundles 合計 135 tests／0 failures。App target 為 744 tests／96 suites，原 Stop integration 在全套通過；兩項 opt-in installed Codex live tests 依既有設定 skipped，不能算 live 驗收。完整 Xcode 的 `Filicon App`／arm64 Debug 使用既有隔離 DerivedData，`channel-attachment-native-final-v1.log` 為 BUILD SUCCEEDED；`channel-attachment-native-verify-final-v1.log` 驗證 version 0.1.0／build 1、四個 executables、app／XPC entitlements、deep strict codesign 及離線資源。新的 `ChannelAttachmentPackage/Filicon.app` 與 `channel-attachment-package-final-v1.log` 完成 standalone Debug packaging 和相同 verify。只建置／檢查，沒有執行 script 印出的 launch smoke；ad-hoc Debug 不當 Developer ID release／公證證據。`git diff --check` 通過。

Swift 測試／CustomDump 技能用於固定 core 商業時間／IDs、受控 dependencies、原 App tool loop、故障注入及完整值比對；SwiftUI 技能驗證真正 card，SPM 技能移除前批兩個 test targets 的 redundant Channels dependency，仍沿用既有 targets／transitive module，不新增套件或降低最低 OS。文件技能保留失敗類別、原 reference 和未接線邊界。日誌、PNG 與隔離產物只留於忽略的 `.build/validation/`。

**仍未接線**：direct／mailbox／delegated group／inbound shared runner 的 channel publication、canonical external-publication transcript 及 delivery failure model follow-up；原 inbound 一次純文字回覆不變。live Slack／Discord／OAuth、真人／VoiceOver／最低 macOS、release／公證仍未驗收，AGENT-02／整體 partial 和 48 分類範圍不變。未 push、啟動或重啟使用者 App／Xcode，未改真實帳號／群組／聊天。

## SendMessage 的前景群組頻道文字核准

2026-10-05 接續 `86d9a3b`，reference 仍為 `a9f633e09d49a85829b8236331b9e21f7e612634`。這批將 host queue API 接上 `AgentChannelPublicationTransaction`、bound SendMessage schema／adapter 及真正 AppModel 的前景 saved-group 文字 publication。下節 foundation 的「schema／UI 未接線」保留為該 commit 的歷史階段，由本節限定取代；不是全 route／附件／canonical transcript 或外部服務完成。

channel 只接受 `type:text + content` 或有 opt-in captured source capability 的 `type:attachment + url/alt`，strictly reject legacy text、widget、secret、cloud-agent、host image IDs、model account／agent／connection IDs 及 mixed fields。address 解析後由服務選 host account／agent 的唯一 enabled Slack／Discord 連線，未擁有／歧義／外帳號／disabled／未註冊拒絕，source approval 不能代替 destination authority。只有 exact conversation／sender 綁定可宣告 capability；native 前景入口只有 text，不廣告或悄悄讀取附件／HTTPS。conditional schema 的非 channel 分支完整保留原 schema；source opt-in 不擴張本地 gallery／attachment 權限，另以 sorted JSON 完整比對回歸。

core 的 source preparation 與 install closures 必須成對提供，HTTPS 另需 host opt-in；本批 fixtures 用 immutable captured bytes，不作真實 download。image 用真正 image decoder 驗證 MIME／bytes，installer 必須回 exact SHA-256／basename／MIME／length。文字 images 只選第一個 URL，文字為 caption，完整 intent 與 ignored occurrences 保留在 review；獨立附件 alt 為 caption。所有 source／publication／queue await 之間重驗 scope，關閉中途操作不觸及 queue；已裝入但 queue 失敗可能留下 unreferenced CAS blob，尚非跨 store 原子交易。

外部和本地 publications 共用兩筆額度及 call ID；同 ID 改 payload／kind 或失敗後自動重播不取得新送件權限。exact cached result 只證明 original durable enqueue，不證明目前 status 或 remote delivered；after-save 不再用 late cancellation 把成功寫成失敗。local `reply_to` 必須解析原 bounded directory，只供 review quotation，從不當 external thread；queue ID 不加入本地 reply directory。底層 persistent revision、credential write retirement、restart／retry validation 與原值 rollback 延用 foundation。

AppModel 逐次等待人類決定，完整 payload、connection display name、platform:chat 和 queued／Stop disclosure 保留在 `agentMessage`，不受 summary 的 2,000-character bound 截斷。自動審核開關不略過這步。session parent lifetime 在 Stop／account transition 的第一次 await 前關閉，child turn 關閉不退休 siblings；成員修改先停止原工作，connector 即使 descriptor 相同重新註冊也使舊 proposal 失效。為 native integration 注入 ChannelService／connectors，production defaults 不變；fixtures 完全取代 REST，普通 delivery observer 也不能碰真實 Keychain／HTTP。

有效 adapter baseline `channel-message-adapter-red-v1.log` exit 1：2 tests／1 suite／7 issues，在新 transaction 已存在但 adapter 尚未接線時重現未宣告 channel、文字／附件被拒、沒有 source／review／queue。這是 adapter runtime red，不冒充尚無 transaction 的 baseline。較早權限審核容量失敗沒有執行測試，原請求經重試獲准；focused-v1 的 nonescaping closure、v2 optional descriptor description、v3 Sendable fixture／API spelling、v4 missing constructor argument、v5 inaccessible private setter 編譯失敗，以及 v6 fixture credential reference 缺少必要 prefix、v7 subpixel width 使用不當 exact equality 的失敗，皆保留日誌，不當產品紅燈。

最後 source `channel-message-focused-final-v9.log` exit 0：59 tests／7 suites（core 29／4、channels 14／1、App 16／2）。core 測試涵蓋 identity／receipt／shared budget／mixed fields／first image／own route／保存失敗／parent-child／approval、source 和 install retirement；App 測試覆蓋真正 tool loop 的 fresh human review、Stop／account／members／connection／connector、unavailable routes／不回退。完整訊息核准與 lifecycle 共 14 cases，自動審核開／關都不能代替人類決定；五種 unavailable cases 不降級成本地 publication。

七語 × 340／620 points × 明暗，共 28 張真正 pending-review 的 unshown NSHostingView PNG，存於 `ChannelMessageCards/`；每張另以英文 payload 的 OCR 首尾 markers／destination 檢查完整內容。主線重新檢視最後 v9 的 14 張，覆蓋全部七語的明暗與兩種寬度：全文、目的地、queued／Stop disclosure、核准／拒絕按鈕沒有截斷或重疊。較早 v8 雖通過，視覺抽查另發現韓文 Channel 既有翻譯尾端冒號與新 label 重複，修正後重新產生 v9 全套；七語 `channel-message-localization-final-v3.log` 各 1,809 keys／0 missing。這不是 full transcript viewport 捲動、真人 button gesture／keyboard focus 或 VoiceOver 驗收，不冒充已測原生點擊；核准／拒絕行為由 App API integration 另驗證。

最後 source 完整串行 `channel-message-full-final-v1.log` exit 0：135 XCTest＋2,030 Swift Testing／240 suites，按 17 targets 的單數及複數摘要彙總，沒有失敗（核心 997／109、App 730／93、channels 43／3）。兩項 opt-in live Codex tests 略過，不當真實模型或外部服務驗收；既有 CoreData／colorspace 診斷仍出現，相關 tests 通過，不宣稱由本批修好。最後 authored diff whitespace check 通過。

`channel-message-native-final-v1.log` BUILD SUCCEEDED；`channel-message-native-verify-final-v1.log` 與 `channel-message-package-final-v1.log` 均 exit 0，驗證 offline KaTeX／Mermaid resources、四個 executables、app／XPC entitlements 與 deep strict 簽章。原生建置只按既有 `--xcode-debug` 規則允許 debugger exception；standalone 為 Debug／ad-hoc `.build/validation/ChannelMessagePackage/Filicon.app`，不是 release／公證。首次 native 請求因權限審查服務容量不足未執行；重試同一審核請求後獲准，沒有繞過 sandbox。未執行 script 列印的 launch smoke；日誌、PNG 與隔離產物只留在忽略的 `.build/validation/`。

Swift 測試／CustomDump 技能用於精確 identity 與完整快照，SwiftUI 技能檢查真實核准卡及七語布局，SPM 技能只補測試 target 的 explicit dependency，文件技能保留來源、有效紅燈與未接線邊界。

**仍未接線**：App channel 附件／HTTPS source services、direct／mailbox／delegated group／inbound shared runner、canonical external-publication message 與 delivery failure 的 model follow-up。原有一次 inbound 純文字回覆未改；tool activity 加 durable queue 不冒充原版本地 transcript 契約。live Slack／Discord／OAuth、真人 VoiceOver／最低 macOS、release／公證、exactly-once／cross-process CAS 亦未驗收。AGENT-02／整體仍 partial，48 分類不縮減；未 push、啟動或重啟使用者 App／Xcode、改真實帳號／群組／聊天。

## 外部頻道的核准送件佇列基礎

2026-10-05 接續 `703df89`，核對 reference `a9f633e09d49a85829b8236331b9e21f7e612634` 的 `source/host/runner/tools/send-message-schema.ts`、`source/shared/channel-messaging.ts` 及 `source/host/extensions/transcript/{turn-runtime,background-wakes,transcript-manager}.ts`。原版 `SendMessage` 有 optional `channel: platform:chat`，限文字／附件；文字帶圖片時 outbound helper 取第一張並以文字為 caption，standalone attachment 使用 URL／alt。turn runtime 呼叫頻道 delivery，也保存本地 transcript；失敗另建提醒及 hidden failure wake。recovered source 只有 `setChannelDelivery` 宣告，未找到 production 呼叫，預設 delivery 丟出未註冊錯誤；這是工具／路由契約，不是原版 live 平台可用的證明。

native 原有 REST transports／人工送件不等於模型 `SendMessage channel` 接線。這批新增 `ChannelPublication`、`ChannelDeliveryAuthorization` 及 `ChannelPublicationLifetime` 的 host API，**尚未接入模型 schema、App 核准卡、canonical transcript 或 inbound shared runner**。現有 `respondToScheduledChannel` 的一次純文字回覆亦未改成這條核准路徑；外部 channel 的 AGENT-02 缺口仍 partial，其他 48 分類及外部／release 邊界不縮減。

preparation 無網路／寫入，只能選該 account／agent 的唯一 enabled Slack／Discord 連線，不借用 peer、receive-only 或外帳號；歧義及未註冊介面拒絕。proposal 公開 JSON／debug mirror 不含 credential reference、profile 或內部 fences。host 日後必須取得涵蓋精確目的地、thread、內容及所有附件 metadata 的人類同意，再使用 scoped enqueue；proposal 本身不是同意，這批沒有自動核准。Stop／account／dispatch retirement 要由尚待接線的 host 關閉 lifetime。

提交前重驗 issuer、configuration／process／registered-connector generation 與完整 descriptor；即使 descriptor 相同，替換介面也退休未提交 proposal。metadata／owner／agent／enabled／profile／remove-recreate／ABA 修改均失效；inbound cursor／activity 不誤撤銷核准。scoped queue 保存無憑證的 owner／agent／persistent configuration revision，每次 transport attempt 重驗；重開後的修改、憑證寫入嘗試（含 no-op／失敗）及 ABA 不讓待送件跟隨另一身分。若有 scoped pending rows，revision 必須先落盤才可呼叫 credential writer；保存失敗不執行 writer。沒有 pending rows 時仍先退休 process-local proposals／profile requests。legacy 人工 rows 的 optional authorization 維持 absent，不憑空授權給 agent。

同一 idempotency key 只能對應完全相同的 connection、normalized address／payload／authorization；不同內容、目的地、thread、檔案或人工／scoped 身分衝突拒絕。queue 與首次 legacy revision 在同一 atomic envelope 保存；失敗不保留 receipt 或新 authority，legacy collision 不污染記憶體或下一次保存。8,000 characters、512-byte IDs、64 files、每檔 25 MiB／總計 100 MiB、basename／MIME／lowercase SHA-256 metadata 有界；queue 只檢 metadata，既有 REST transport 讀出 bytes 後仍驗長度／SHA-256，保留 pinned HTTPS origins／redirect policy，不授予模型 URL／path 讀取權。

queued receipt 只證明已落盤，不冒充 delivered。flush／retry 保留同一地址、內容及 key，final failure 保留 durable wake。lifetime 關閉不召回已入列訊息，也不能撤回已開始的 remote request；retry 不宣稱 exactly-once、cross-process CAS 或跨 transcript／queue 原子交易。真人 App／VoiceOver、live Slack／Discord／OAuth、release／公證仍未驗收。

有效 baseline `channel-publication-baseline-red-v3.log` exit 1：2 tests／19 issues，重現五種 idempotency 替換及七種 invalid metadata 被錯誤接受。v1 compiler cache 拒寫及 v2 async assertion 編譯錯誤不是產品紅燈，紀錄保留。最後 source 聚焦 `channel-publication-focused-final-v4.log` exit 0：81 tests／7 suites（core credential／disconnect 29／3、channels 43／3、既有 secure card 9／1）。新增 14 個方法／55 cases，使用固定商業時間／delivery IDs、隔離 stores、受控 writer／transport 及 CustomDump 完整值比較；包含保存 rollback、重開、credential failure／no-op、legacy decode／collision、proposal 異動、輸入上下界、介面能力及 retry，不操作真實 Keychain／remote send。

最後 source 完整串行 `channel-publication-full-final-v1.log` exit 0：135 XCTest＋2,012 Swift Testing／238 suites，17 targets 全部跑完且沒有失敗（核心 982／108、App 727／92、channels 43／3）；兩項 opt-in live Codex tests 略過，不作外部驗收。七語 `channel-publication-localization-final-v1.log` 各 1,806 keys／0 missing，authored diff whitespace check 通過。較早 focused-v2 的 immutable fixture assignment 編譯錯誤保留，v1／v3 的成功不代替最後 v4；沒有新增 UI／dependency／scheme 或降低最低 OS。

`channel-publication-native-final-v1.log` BUILD SUCCEEDED；`channel-publication-native-verify-final-v1.log` 及 `channel-publication-package-final-v1.log` 的 standalone Debug／ad-hoc 封裝，均通過 offline KaTeX／Mermaid resources、四個 executables、app／XPC entitlements 與 deep strict 簽章。standalone 只在 `.build/validation/ChannelPublicationPackage/Filicon.app`，未執行列印的 launch smoke，不是 release／公證；原生建置的 debugger exception 只按既有 `--xcode-debug` 規則驗證。既有 compiler／CoreData 診斷不宣稱由本批修復。

Swift 測試／CustomDump 技能用於隔離失效與完整快照，SPM 技能保留既有 package target，文件技能分清工具契約、queue foundation 與未接線項目。沒有刪除 cache、改產品權限或停用 compiler sandbox；未 push、啟動或重啟使用者 App／Xcode、改真實帳號／群組／聊天。完整工具 adapter／UI／shared channel runner 仍為下一步，不因這批 gate 通過而上調整體 partial。

## Mermaid 十二類圖表及濾鏡驗證

2026-10-05 接續 `1c21bf0` 的真正聊天與預覽接線，新增 journey、timeline、quadrant、requirement 四類 fixed public-engine fixtures，與原八類合計十二類。reference 仍是 `a9f633e09d49a85829b8236331b9e21f7e612634`，執行的是已驗證公開 11.16.0 engine；官方 rolling syntax docs 只供語法參照，不當作 pinned engine 的輸出 oracle。原 opaque bytes／精確 geometry、完整語法、真人／最低 macOS／external／release 等價仍未證明；`UI-04` 及整體維持 partial，48 分類不縮減。詳見 [Offline-mermaid.md](Offline-mermaid.md)。下節八類 UI 紀錄保留為前一批證據。

`mermaid-grammar-families-red-v1.log` exit 1，在真正 engine 的兩種 appearance 重現 journey／timeline 被 output gate 拒絕（1 test／4 issues）；`mermaid-grammar-svg-red-v1.log` exit 1，以獨立 SVG fixtures 重現 inert journey 標籤與五種正常 brightness 的誤拒（8 tests／6 issues）。journey 的 static `switch`／enumerated overflow 現在可通過，缺少 namespace 的 plain `foreignObject` label root 明確正規化為 XHTML。namespace override、HTML 在 label 外、active child／event／external resource 仍拒絕；序列化重驗保持 idempotent，不將 raw engine output 直接顯示。

timeline 的 brightness 限單一有限值 0–2 或 0–200%。新增此函式時，額外拒絕測試抓到既有 shadow prefix 可夾帶 brightness，及 URL prefix／SVG attribute 的檢查差異：`mermaid-grammar-filter-composite-red.log` exit 1（1 test／2 issues），`mermaid-grammar-filter-attribute-red.log` exit 1（9 tests／8 issues）。最後 SVG filter attribute 與 CSS 共用檢查；URL 開頭的 filter 必須是完整單一 local reference，brightness 不得藏在 shadow／URL 的組合值後。超量／非有限數字／resource cycle 仍拒絕，既有 source、output、node、depth、attribute、geometry、queue、cache 與 deadline bounds 不變，沒有新增 network、file、script 或 tool authority。

最後 source 聚焦 `mermaid-grammar-all-focused-final-v2.log` exit 0：60 tests／11 suites（backend 26／4、App 34／7），包含真正十二類明暗 engine、73 個 unsafe-output 拒絕案例、queue／cancel／resources、既有 native click／keyboard／lifecycle／七語 figure／viewer 回歸。真正 direct／group route 是 26 個 English fixture cases，每個測兩種 appearance，合計 48 個正常 diagram render 與 4 個 unsafe 原文 fallback；journey 另要求非空 HTML labels 全部具有正確 XHTML namespace。不是以空集合通過 namespace 斷言，也沒有把測試文字自動翻譯成 UI 語言。窗口皆 unshown，原 messages 不改寫。

新增四類的 380-point figure／540×420 viewer 共 16 張 native controls 加 actual WebKit snapshot 已檢視，另檢查八張 actual-route SVG crop，覆蓋四類的 direct light 與 group dark。最終 V2 相較 V1 有十二張 composite PNG 的 SHA-256 相同；四張 requirement PNG 不同，已逐張重新檢查 V2，沒有把差異當作 pixel-identical 保證。標籤及 fit bounds 正常、dark canvas 無白邊；DOM／OCR／native expand-button bounds 為獨立檢查，不以空白 host bitmap 冒充 render。這仍不是真人 VoiceOver、OS full-screen 或最低 macOS 驗收。

最後 source 完整串行 `mermaid-grammar-full-final-v1.log` exit 0：135 XCTest＋1,998 Swift Testing／237 suites，17 targets 全部跑完且沒有失敗（核心 982／108、App 727／92）；兩項 opt-in live Codex tests 略過，不作外部驗收。`mermaid-grammar-localization-final-v2.log` 七語各 1,806 keys／0 missing，`mermaid-grammar-resources-final-v1.log` 驗證 75 個 Mermaid resources，authored diff whitespace check 通過。較早 localization-v1 呼叫不存在的 script，屬命令錯誤而不是產品紅燈，失敗日誌保留。

`mermaid-grammar-native-final-v1.log` BUILD SUCCEEDED；native verify 及 `mermaid-grammar-package-final-v3.log` standalone Debug／ad-hoc 封裝均通過 offline KaTeX／Mermaid resources、四個 executables、app／XPC entitlements 與 deep strict 簽章。standalone 只在 `.build/validation/MermaidGrammarPackage/Filicon.app`，未執行列印的 launch smoke，不是 release／公證。package-v1 的 compiler cache 寫入拒絕、v2 的 nested `sandbox-exec` 拒絕保留；把 module cache 指向專案內目錄後，經建置權限審核的 v3 成功，沒有停用 compiler sandbox 或改產品權限。既有 compiler／CoreData 診斷不宣稱由本批修復。

低磁碟空間時，先按舊成功日誌與實際路徑確認，只移除五份自有隔離 DerivedData（`LocalGalleryFormatsNative`、`GalleryRepeatNative`、`GalleryCardinalityNative`、`MixedGalleryNative`、`GalleryAnimationNative`）各自的 `SDKExplicitPrecompiledModules` 及 `Index.noindex`，共十個可重建快取目錄；保留 Products、sources、logs、screenshots、repository metadata 與使用者資料。沒有刪除正在建置所用的 cache，或以其他目錄代替失敗的刪除目標。

本批沿用 Swift 測試／CustomDump 的隔離 fixtures 與完整值比較、SPM 技能的既有 targets／dependencies／最低 OS 邊界；文件技能將新增正常語法、安全紅燈與最後 gates 分開記錄。不新增 dependency、改 scheme 或降低安全 bounds。未 push、啟動或重啟使用者 App／Xcode、改真實帳號／群組／聊天。

## 公開 Mermaid 圖表的聊天與預覽接線

2026-10-05 接續 `f662371` 的離線後端，真正 `TranscriptMessageView`／`GroupMessageBubble` 現在以 `OfflineMermaidView` 顯示 independently validated public-engine SVG，不再只顯示三種 native parser 的圖表。已核對的八類是 flowchart、sequence、state、pie、class、entity relationship、Gantt、mindmap；不將這些 fixtures 外推為完整語法、原版 opaque bytes／精確 geometry 或全功能完成。reference 仍是 `a9f633e09d49a85829b8236331b9e21f7e612634`，公開 11.16.0 的來源與 output gate 邊界不變，詳見 [Offline-mermaid.md](Offline-mermaid.md)。下節 backend-only 的「UI 尚未接線」保留為前一批歷史紀錄，由本節取代。

等待時有七語 progress label 與可選取原文；invalid／unsafe／unavailable 或 static display failure 都回退原始 source，不載入 raw engine SVG／error HTML。source／appearance／移除／取消按 exact request 及 revision 撤銷；同 source 消失後重現也有新的 lifetime，舊 click／failure／child close 不能開啟或關閉新 preview。whole-figure 與 native expand button 支援 click、focused Return／Space；重複開啟沿用同一 viewer／transform，parent 移除與關閉清理自己的 child window。

獨立 `MermaidSVGWebView` 只顯示已通過 native gate 的 static SVG，不載入 Mermaid engine。nonpersistent、page JavaScript disabled、CSP offline fonts only、navigation／downloads／popups／dialogs 拒絕；native isolated-world operation 只等待 fonts 後設定有界 viewport transform 與 appearance。geometry ticket 在 JavaScript 的 await 後再次檢查，native callback 另核對 document／view／revision，防止晚到 transform 改寫新畫面。十秒 display deadline 與 process failure 回退原文；仍不是 hard process termination 或 CPU／memory ceiling。native viewer 保留 pointer zoom／drag／fit／keyboard，20,000-point logical SVG 的 8× zoom 仍使用 viewport-sized surface。resize 按 reference 保留已選 scale，實際 F 鍵／fit 重新置中。canvas 明暗可在同 surface 更新，不 reload SVG 或丟失 transform。failure 時撤除 pan／zoom input overlay、停用無作用的縮放按鈕，原文選取與雙向捲動不再被攔截。

有效紅燈包括 actual-route advanced families 缺少 expand action（`mermaid-ui-advanced-route-red-v2.log`）、same-source lifetime 的舊 callback 改壞新 figure（`mermaid-ui-same-source-failure-red.log`）、七語 dark WebKit corner 實際仍白色（`mermaid-ui-dark-canvas-red-v1.log`）與 failed viewer 殘留 input overlay（`mermaid-ui-fallback-input-red-v1.log`）；修正 production 邏輯後均通過。較早 helper 編譯／簽章失敗不是產品 baseline；v5 重用 figure model 建立第二窗口、v7 預期 resize 自動 fit 都是 fixture 錯誤，已核對 reference 再修正 oracle，沒有放寬 SVG bounds。v6 host／WebKit composite 的 HiDPI 與 copy blending 錯誤已修正，不能把那批圖片當視覺驗收。

最後聚焦 `mermaid-ui-all-focused-final-v9.log` exit 0：33 tests／7 suites，含十八個真正 direct／group route cases（八類正常圖表及 unsafe output 原文 fallback）、native click／Return／Space、七語明暗、source/theme／cancel/removal／同源新 lifetime、display deadline／WebKit process／old document／geometry/font callback、page script 與外部 navigation 拒絕。所有窗口 unshown，使用隔離 App fixture；原 messages 未被改寫。實際 WebKit snapshots 與 native controls 合成的二十八張 380-point figure／540×420 viewer（v8）已逐張檢查，標籤沒有裁切、dark canvas 沒有白邊；v9 這二十八張 PNG 的 SHA-256 全部相同，並重新檢查繁中 light figure 與法文 dark viewer。八個不同 family 的 route SVG crop 另有人工檢查。OCR／actual fitted DOM bounds／dark corner pixels 為獨立斷言，沒有拿只有 host bitmap 的空白 surface 冒充 render。這仍不是真人 VoiceOver、OS full-screen 或最低 macOS 驗收。

最後 source 完整串行 `mermaid-ui-full-final-v2.log` exit 0：135 XCTest＋1,994 Swift Testing／237 suites，全部 17 targets 通過（核心 982／108、App 726／92）；兩項 opt-in live Codex tests 略過，不作外部驗收。較早 full-v1 同樣通過，但在 failure input overlay 修正之前，不能代替這份最終結果。七語各 1,806 keys／0 missing、authored diff whitespace check 與 75 個 Mermaid resources verification 通過。`mermaid-ui-native-final-v1.log` BUILD SUCCEEDED，native verify 與 `mermaid-ui-package-final-v1.log` 的 standalone Debug／ad-hoc 封裝均驗證 offline KaTeX／Mermaid resources、四個 executables、app／XPC entitlements 與 deep strict 簽章；standalone 產物只在 `.build/validation/MermaidUIIntegrationPackage/Filicon.app`。沒有執行列印的 launch smoke，不是 release／公證。既有 CoreData NSXPC 診斷與 compiler warnings 不宣稱由本批修復。

早期低磁碟空間的 build／codesign 失敗保留，沒有把環境失敗當產品紅燈或改寫日誌。按舊 log 確認後，只移除 `.build/validation/markdown-prose.SDrQnO` 下四個自有可重建 build/cache 子目錄：`spm/out`、`native/Build`、`native/Index.noindex`、`native/SDKExplicitPrecompiledModules`，保留 sources、checkouts、screenshots 與 logs；沒有刪使用者 App／資料或 repository metadata。不因空間回復而宣稱所有簽章錯誤只有單一原因。

本批用 SwiftUI／observable-models 技能將 async lifecycle 留在可測 model，testing／CustomDump 技能控制晚到 callbacks 與完整值，SPM／Xcode 技能只新增兩個 source 的八筆 project membership，不改最低 OS／dependencies／scheme。文件技能將實際 UI 證據與完整語法／opaque geometry／真人／最低 macOS／hard containment／external／release 邊界分開。未 push、啟動或重啟使用者 App／Xcode、改真實帳號／群組／聊天；`UI-04` 及整體仍 partial，48 分類範圍不縮減。

## 公開 Mermaid 引擎的離線後端與 SVG 驗證

2026-10-05 接續公開資源批次，新增 `OfflineMermaidRenderer` 與獨立 `MermaidSVG` output gate。這是後端增量，尚未取代真正 transcript／viewer 的三種 native diagram；不能把八類引擎 fixtures 當成新增可見 UI 能力。reference 來源與公開 11.16.0 候選／opaque asset 的界線不變，詳見 [Offline-mermaid.md](Offline-mermaid.md)。

非持久離屏 WebKit 只在 native isolated content world 評估已驗證 engine，page JavaScript 關閉；source 以函式參數傳入，沒有 message handler／host tools／opener。CSP 禁止 script、網路、圖片、frame、worker、form；只有已驗證的 offline math fonts 可使用 data resources。每次重設 strict、明暗主題、deterministic IDs、65,536-byte source／1,000 lines／512 edges，secure config 不讓 frontmatter 覆寫；只 parse／render，不呼叫 `bindFunctions`。navigation／downloads／popups／dialogs 均拒絕。

strict 的實際 output 仍可能包含外部 `img`，因此所有輸出在交給 consumer 前另經 XML／SVG／XHTML／MathML／CSS 白名單、local fragment 與有限 geometry 檢查。scripts／events／images／links／frames／forms／editable elements／SVG animation elements／外部資源／CSS escapes 或 imports／entities 拒絕；2 MiB output、16,384 nodes、128 depth、65,536 bytes per attribute 及有限正 viewBox／numeric geometry／shadow bounds 保留。direct attribute／inline style 的 fragments 必須有 target，resource definition 不允許 recursive references；stylesheet 可有未使用的 local fragment，但不得 external。public engine 的 later duplicate IDs 去除、bare `undefined` inline CSS statements 移除，只保留 first-target semantics 與無效 no-op，不加入新 resource。output 重驗 idempotent；CSS keyframes 仍屬接受子集，不宣稱所有動畫已移除。

單一 FIFO active render、最多 32 requests、source/theme LRU 最多 64 entries／8 MiB（含 source）及 20-second soft client deadline。queued duplicate 可借用已完成快取；invalid／unsafe deterministic result 可 cache，timeout／cancel／transient failure 不 cache。active cancellation、deadline 或 process termination 退休自己的 surface，queued cancellation 不取消其他 request；request ID／surface identity／revision fence 拒絕晚到 callbacks，後續可重建 surface。沒有以 deprecated `WKProcessPool` 偽稱 separate process；public WebKit API 不提供 uncooperative process 的 hard kill 或 hard CPU／memory limit。

最後聚焦 `mermaid-engine-focused-final-v1.log` exit 0：23 tests／4 suites，含既有 resources 與新 SVG／queue／actual WebKit suites。八種 diagram families × 明暗共十六個 actual-engine outputs 均通過 geometry 與 idempotent gate；frontmatter／external image fixture 拒絕、isolated-world config 保留 strict／512 edges／empty theme CSS，獨立查 `.page` 沒有注入執行。實際 cancel／fresh-surface recovery 與 old process callback、FIFO／duplicate/theme isolation／count＋byte eviction／overflow／shutdown／stale deadline／unsafe output／budgets 另有測試。早期 access／async assertion compile failures 不當成產品 baseline；v2 的安全 gate 不接受正常 shadow／selector、fixture mindmap indentation，以及 v3 的 inert engine artifacts／inactive local stylesheet rules 造成的 failures 留存，按真實 output 修正並保留 active-resource 拒絕，沒有直接接受所有 raw SVG。

最後 source 完整串行 `mermaid-engine-full-final-v1.log` exit 0：135 XCTest＋1,976 Swift Testing／234 suites，全部 17 targets 通過（核心 982／108、App 708／89）；兩項 opt-in live Codex tests 略過，不當作外部服務驗收。Ruby 2.6 不支援 `filter_map` 的彙總命令失敗另行修正，沒有改寫原日誌或測試結果；統計含單數 `suite`。七語各 1,805 keys／0 missing、authored diff whitespace check 及 75 個 Mermaid resources verification 通過。`mermaid-engine-native-final-v1.log` BUILD SUCCEEDED；native verify 與 `mermaid-engine-package-final-v1.log` standalone Debug／ad-hoc 封裝均驗證 KaTeX／Mermaid resources、四個 executables、app／XPC entitlements 與 deep strict 簽章。standalone 產物只在 `.build/validation/MermaidEnginePackage/Filicon.app`，未執行列印的 launch smoke，不是 release／公證。既有 CoreData NSXPC 診斷仍保留，不宣稱由本批修復。

本批使用測試／CustomDump 技能檢查完整值、固定商業 IDs 與隔離 fixtures，文件技能區分後端證據和 UI 未完成。未 push、啟動或重啟使用者 App／Xcode、改真實帳號／群組／聊天。async figure、原文 fallback、static SVG surface、viewer 及 actual UI lifecycle 尚未接線；完整語法／opaque geometry／真人／最低 macOS／hard runtime containment／外部／release 仍待驗收，`UI-04` 及整體 partial，48 分類範圍不縮減。下節是前一批 resource-only 的歷史紀錄。

## 公開 Mermaid 的離線資源與授權告示基礎

2026-10-05 再核對 reference `a9f633e09d49a85829b8236331b9e21f7e612634` 的 `mermaid.tsx`：它以 strict runtime 做 `initialize`／`parse`／`render`，但 opaque `mermaid.core-CYC_FcEu.js` 不在 recovered checkout。根 lockfile 沒有 Mermaid dependency tree；recovered contract 的 `^11.16.0` 只讓公開 11.16.0 成為替代候選，不證明原 shipped version／bytes／layout。

本批保留目前三種 native diagram parser／viewer，不新增 UI 語法能力。從 pinned public archive 匯入未修改的 IIFE engine／MIT notice；source map 顯示 59 個外層 package/version identities，pre-bundled parser 再包含 12 個。其 32 個 parser source entries 與公開 `@mermaid-js/parser` 1.2.0 archive 逐 byte 相符，連 parser 本身告示共 72 個 component notices。patched／peer suffix 保留原 source identity，沒有把它們冒充 registry code 等價；每個依賴 archive 只讀 original license document，不 install 或執行其程式。完整來源與限制見 [Offline-mermaid.md](Offline-mermaid.md)。

importer 在任何 vendor write 前驗證全部 archive SHA-512、locked entry bytes／SHA-256 和每層 destination，拒絕 missing／changed input、duplicate entry、symlink 和未知既存檔案。runtime／封裝 verifier 固定 manifest，再驗 engine／MIT／72 notices；runtime 有 manifest／per-file／total bounds，整個 bundle 缺失不呼叫 trapping `Bundle.module`，damaged preferred bundle 不借用另一安裝。取得 verified string 不等於執行 script，更不提供網路、導航或 host tools。

`mermaid-assets-focused-v1.log` exit 0：19 tests／3 suites；五個新方法涵蓋全部 75 個檔案的 modified／missing、五種 identical-byte symlink、root／兩層 notices directory、whole-bundle missing／damaged preferred。提供 pinned local inputs 的 `mermaid-resources-final-v2.log` 為 9 runs／420 assertions／0 failures／0 errors／0 skips，包含全部檔案重複 byte-preserving 再匯入及 late invalid input 不部分覆寫。新增 repository attributes 對兩個 offline vendor folders 關閉 text conversion／filters／ident expansion；獨立 Git index／export fixture 在 `core.autocrlf=true` 下仍逐一保留全部 Mermaid bytes，不 commit 或執行 user hooks。前一版 8／342 的日誌保留。既有 resource-signing 為 7／84；七語各 1,805 keys／0 missing。原生 `mermaid-assets-native-v1.log` BUILD SUCCEEDED，`mermaid-assets-native-verify-v1.log` 的 Mermaid／KaTeX resources、四個 executables、app／XPC entitlements 與 deep strict 簽章通過。

第一輪完整 `mermaid-assets-full-v1.log` exit 1，包含大量 protected-file Cocoa 257／POSIX 1 及其他 downstream issues，不能算通過，也不把每項語意失敗一律歸因鎖定。解鎖後獨立 protected-profile probe 通過；`mermaid-assets-full-unlocked-v2.log` 的 17 targets 跑完仍 exit 1，唯一 issue 是既有 memory-history fixture 的 Cocoa 640／POSIX 28（磁碟不足），App 的 708 tests／89 suites 通過。console-before 是 unlocked；沒有改測試或降低 file protection。以各自 build log 確認後，只移除五份舊隔離 DerivedData 的 `Intermediates.noIndex`／`ModuleCache.noindex` 可重建快取，保留 sources、logs、Products 與封裝。

最後 source 完整串行 `mermaid-assets-full-final-v3.log` exit 0：135 XCTest＋1,958 Swift Testing／231 suites（核心 982／108、App 708／89），全部 17 target summaries 通過；console-before／after 均 unlocked。兩項 opt-in live Codex tests 略過，不作外部服務或真人模型證據。`mermaid-assets-package-final-v1.log` 的 standalone Debug／ad-hoc 封裝亦通過 Mermaid／KaTeX resources、四個 executables、app／XPC entitlements 與 deep strict 簽章，產物只在 `.build/validation/MermaidAssetsPackage/Filicon.app`；沒有執行列印的 launch smoke，也不是 release／公證。既有 CoreData NSXPC 診斷和 compiler warnings 不因本批而宣稱修好。authored staged diff check 通過；原 engine 空白、Chevrotain-allstar notice 的 CRLF 及 DOMPurify notice 的末尾空行按 upstream 原 bytes 保留，不改寫授權文件來消除 whitespace 診斷。另直接比較 Git index，全部 75 resources 與 verified working bytes 相同。

獨立非持久離屏 WebKit probe 使用 verified engine、isolated native content world、page JavaScript disabled 與 CSP，沒有 user App launch、message handler 或 host tool。八種正常 graph 與一種 frontmatter injection fixture 均 parse／render 成功且 config 仍 strict；v3／v4 直接查 `.page` world，原 page script／event injection 均未執行。較早 v1 的 engine 最後回傳 JS object 不可 bridge、v2 查 isolated world 的錯誤安全 oracle 保留，不當成產品安全驗收。strict output 仍保留 frontmatter fixture 的外部 `img src`；這正是下一階段必須做 native SVG resource／active-content gate 的證據，不代表安全 UI 已接線。probe 輸出不是 full App screenshot、完整語法或真人事件驗收。

本批使用 SPM／Xcode 技能保留原 target／最低 OS／dependencies，測試與 CustomDump 技能驗證完整值及隔離檔案，文件技能記錄來源及未完成邊界。未 push、啟動或重啟使用者 App／Xcode、改真實帳號／群組／聊天；inputs、logs、probe outputs 和隔離產品留在忽略的暫存／`.build/validation/`。完整 public-engine renderer、serialized／cancelled lifecycle、safe SVG、transcript／viewer integration 尚未完成，opaque bytes／精確 geometry、真人／最低 macOS／external／release 缺口不變；`UI-04` 與整體仍 partial，全部 48 分類不縮減。

## 段落與表格的行內公式

2026-10-05 再核對 reference `a9f633e09d49a85829b8236331b9e21f7e612634` 的 `transcript.tsx` 與 `math.tsx`：inline formula 是 paragraph／heading／list／quote／table cell 的子節點，不是獨立 transcript block；single-dollar math 不啟用。有效 baseline `inline-math-baseline-red.log` exit 1 重現原生將兩個 inline formula 拆成五個垂直 block，連帶破壞外層 Markdown。native 現只把 display formula 拆出，inline 保留完整段落；比 recovered 簡單 delimiter pattern 更廣的 TeX 指令支援不當作原 opaque asset 的等價證明。

`MarkdownInlineMath` 使用原文中不存在的 deterministic token，在 Foundation 解析整個 Markdown 前保護 TeX。`RichMarkdownInlineMath.swift` 從已解析的文字 attributes 產生 escaped host HTML，插入經驗證的 static KaTeX HTML／MathML；保留標題階層、粗斜體／code／刪除線、清單／quote prefix、唯讀 task 狀態及 host 明確解析的 message reference。公式表格使用同一個靜態 renderer；沒有公式的表格保留 native Grid。使用者原訊息不修改，數學或一般訊息文字不因 UI 語言翻譯。

escaped marker、inline code、Markdown destination、reference-definition 地址與 autolink／HTML tag attributes 不變成公式；TeX 不進 Markdown link／escape parser，也不觸發 metadata requests。inline preparation 受 262,144 bytes／128 formulas 限制，表格另有 2,048 cells／合計 262,144 source bytes，generated HTML 不超過 2 MiB。preparation 拒絕時保留整個 exact literal source；HTML 超量時走 native fallback，在 protected Markdown 解析後才恢復原 formula contents，不漏出 token 或重新啟用 TeX 內的連結。

nonpersistent WebKit 的 page JavaScript 與外部連線仍禁止，只有 verified offline fonts。所有 WebKit navigation／download 取消；只有 user activation 的 exact host-generated link 才交給原 host，HTTP(S) policy 或 deleted message target 在 host 再驗。table 沒有 message navigation 權限。舊 source／superseded width-query 的量測不回寫，新寬度會重新換行；dismantle 撤銷 links、height callback、resize、navigation 與 document references，不留舊 host authority。

追加的 `inline-math-reference-newline-red.log` exit 1 在 LF 通過、CRLF／CR 兩個 cases 漏掉 reference definition 下一行的公式；已改用 Character newline 判斷，三種換行均通過。相同 source 的 isolated scanner 計時另發現未閉合 `<` 的重複 suffix search：2,000／8,000 chars 原為約 0.032／0.482 秒。記住該 suffix 不存在 closer 後，相同 cases 為約 0.001／0.004 秒，200,000 chars 為約 0.113 秒；large inline／display／no-formula fixture 均保留正確結果。

`inline-math-marker-scan-baseline.log` 亦重現不同長度 code markers 與 formula token 名稱碰撞時的重複掃描。code runs 現一次建索引、以二分搜尋選最近且完整同長的 closer；salt 現一次盤點 canonical marker prefixes，不逐個 salt 重掃原文。相同 120／240 runs 的約 0.040／0.480 秒降至 0.0008／0.0019 秒；4,000 個碰撞名稱的約 6.005 秒降至 0.059 秒。新增 600 runs／8,000 名稱分別約 0.011／0.111 秒，均保留一個正確公式；escaped code boundaries、最近 closer、前導零／Unicode／overflow salts 與 TeX 內的碰撞另有功能回歸。計時見 `inline-math-marker-scan-after.log`，這些只是本機小型計時與回歸，不是跨平台 wall-clock deadline 或全面效能保證。

`inline-math-generated-token-red.log` exit 1：實際 KaTeX macro 可生成下一個 formula 的 token-looking text，舊替換順序重新掃描 generated HTML，破壞第一個公式（1 method／4 issues，prose／table 均重現）。現只定位 protected original run 的 tokens，不再掃描 engine output；新回歸檢查原公式 HTML 完整保留、恰有兩個 inline formula，兩個呈現路徑均通過。

`inline-math-focused-final-v8.log` exit 0：112 tests／12 suites（rich content 66／8、App 46／4）。涵蓋 rejected input、各層 source／formula／cell／HTML bounds、unsafe HTML／TeX URL／images、macro-generated marker collision、cross-mode delimiter、安全 fallback、原 host link／deleted target／download／dismantle、兩條真正 transcript route 的同一行 geometry、實際 fixture-window 460→290 縮窄與不裁切 auto-height。之前 table header 被誤當 baseline、過量內容誤設為必須拒絕、只縮 content view 被 AppKit 恢復原寬，以及缺少 test import 的編譯失敗均修正測試 oracle／設定；未以這些失敗當產品 baseline，也未手動觸發 production measurement 來取得綠燈。

七語 × direct／group × 明暗，各保存 prose、table、窄幅 prose 三張 WebKit crop，共 84 張 `InlineMathReviewFinal/inline-*.png`。主線重新人工檢視最後 source 的 18 張，覆蓋七語明暗、兩條 route、表格與縮窄排版；不是全 transcript screenshot、真人 link gesture／keyboard focus 或 VoiceOver 驗收。七語各 1,805 keys／0 missing；pinned local archive 的 resource Ruby tests 為 6 tests／127 assertions／0 skips，resource-signing 為 7／84，皆通過。`inline-math-native-final-v5.log` BUILD SUCCEEDED；`inline-math-native-verify-final-v5.log` 檢查 engine／fonts、四個 executables、app／XPC entitlements 與 deep strict 簽章通過。

最後 source 完整串行 `inline-math-full-final-v5.log` exit 0：135 XCTest＋1,953 Swift Testing／230 suites（核心 982／108、App 708／89），按全部 17 個 target 的單數及複數 summary 彙總。兩項 opt-in live Codex tests 略過，不當作真實模型或外部服務驗收；既有 CoreData NSXPC 診斷仍出現，相關 tests 通過，不宣稱已修好。`inline-math-package-final-v5.log` 的 standalone Debug／ad-hoc 封裝亦通過 engine／fonts、四個 executables、app／XPC entitlements 與 deep strict 簽章，隔離產物為 `.build/validation/InlineMathPackage/Filicon.app`，不是 release／公證。沒有執行列印的 launch smoke；日誌、PNG 及隔離封裝只留在忽略的 `.build/validation/`。

本批以 SwiftUI／SPM 技能分離 static presentation 與原 host actions，測試技能使用固定商業 IDs／日期、隔離 store 與 CustomDump value diff，文件技能保留來源、實際證據與剩餘邊界。未 push、啟動或重啟使用者 App／Xcode、改真實帳號／群組／聊天。此節取代歷史 prose baseline／table inline math 缺口，不關閉 opaque asset bytes、精確 typography／diagram geometry、完整 strict Mermaid、真人／最低 macOS／外部／release 等驗收；`UI-04` 及整體仍 partial，48 項範圍不縮減。

## 離線 KaTeX 公式排版

2026-10-05 核對 reference `a9f633e09d49a85829b8236331b9e21f7e612634` 的 `math.tsx` 與 root lockfile：它使用 KaTeX `renderToString`、inline／display mode、tolerant parse-error retry 和 escaped fallback，公開依賴固定為 0.16.45。recovered `katex-DHMw6HUq.js` opaque asset 在此 checkout 不存在；本批從相同版本公開套件匯入，不宣稱原 shipped bytes 等價或所有外掛 extension 已對齊。原生先前只有手寫 TeX 小子集，四種矩陣／aligned／math alphabets／annotated root fixture 的有效 baseline 紅燈見 `katex-engine-red-permitted.log` exit 1。

`FiliconRichContent` 現包含 pinned engine／CSS／20 WOFF2 fonts／MIT notice。匯入前驗證 archive SHA-512；manifest 及每個檔案 bytes／SHA-256 在 runtime 與 package verifier 再核對。只使用白名單檔案、拒絕 symlink，沒有 install 或執行 package scripts。JavaScriptCore 只評估經驗證引擎，TeX 是普通函式參數；serialized VM 與每次新的 macros 字典隔離並行訊息／global definitions／錯誤重試。`trust` 回報曾要求權限時，整條公式保留原文，不產生 links、外部 images 或 HTML attributes。

真正 direct／group 的 `OfflineMathWebView` 使用 static KaTeX HTML＋MathML、nonpersistent WebKit、禁止 page JavaScript 的設定與 CSP；只有 verified fonts 的 data URL，沒有網路或新模型工具權限。native isolated-world measurement 等待字型完成，按實際高度調整；六行公式不再被舊 96-point frame 截掉。1,024-point viewport 以上維持捲動；source revision／dismantle fences 拒絕舊回報並清理 references。missing whole bundle 不觸發 generated `Bundle.module` trap；缺失、改動或不可用引擎回退原文。

輸入 16,384 UTF-8 bytes、128 brace depth、1,000 macro expansions、20 em size、1 MiB output，以及 128／8 MiB 成功或失敗 cache bounds 保留。這些是 deliberate resource limits，並非 unbounded 原版或硬 wall-clock timeout；未使用 private JSC timeout API。來源及安全設計詳見 [Offline-math.md](Offline-math.md) 與其中 primary KaTeX documentation。

`katex-render-v3.log` 曾驗證早期 source。最後 `katex-focused-final.log` 是新增測試 closure 的編譯錯誤，`katex-focused-final-v2.log` 的兩項 issue 是 CustomDump 對 unchanged cache 使用差異斷言，不是產品語意紅燈；全部保留。最後 source `katex-focused-final-v3.log` exit 0：62 tests／7 suites（core 19／3、App 43／4）。包括 real JSC engine、15 種 missing／modified／symlink resource cases、整個 bundle 缺失、並行 macros／cache eviction、static page-script rejection、兩條 actual transcript route、多行 auto-height／超高捲動、舊 measurement／dismantle 與同步／非同步 render queue 回歸。

七語 × 明暗 14 張公式 PNG，另有兩張 actual-route WebKit crop，存於 `KaTeXReview/`；人工檢視覆蓋全部七語明暗和兩條 route。數學內容保持原文，不因 UI 語言翻譯。這些是未顯示 NSHostingView／WebKit 的 fixture 與實際 route bounds 檢查，不是 full transcript screenshot、真人 keyboard／focus 或 VoiceOver 驗收。`katex-resources-final.log` 為已提供 pinned local archive 的 6 個 Ruby tests／127 assertions／0 skips，所有 bytes-preserving 再匯入、missing／tamper／symlink／preflight 拒絕通過；另有既有 resource-signing 7 tests／84 assertions 通過。

最後 source `katex-full-final.log` 的完整 `swift test --no-parallel` exit 0：135 XCTest＋1,930 Swift Testing／228 suites（核心 982／108、App 697／88）。本次重新彙總已納入原先漏算的單數 `suite` 摘要（11 tests／1 suite），不重寫日誌或當作新增測試。兩項 opt-in live Codex tests 略過，不作外部服務證據。既有 CoreData NSXPC 診斷仍出現，相關 tests 通過，不宣稱已修好。七語各 1,805 keys／0 missing 與 `git diff --check` 通過。`katex-native-final.log` BUILD SUCCEEDED，`katex-native-package-final.log` 與 `katex-package-final.log` 都通過引擎／字型完整性、四個 executables、app／XPC entitlements 和 deep strict 簽章；standalone 隔離產物是 `.build/validation/KaTeXPackage/Filicon.app`，不是 release／公證。未執行列印的 launch smoke。

本批以 SwiftUI、SPM／Xcode 與測試技能分離靜態 renderer、使用完整 value diff 與固定商業 IDs／日期，文件技能保留來源／驗證／剩餘差異。未 push、啟動或重啟使用者 App／Xcode、改真實帳號／群組／聊天；日誌、圖片和封裝只在忽略的 `.build/validation/`。本節保留引擎批次的歷史驗收；後續 prose baseline／table inline math 已接線（見最上節），完整 strict Mermaid／精確幾何、真人／最低 macOS／external／release 或其餘分類仍保留。`UI-04` 及整體仍 partial，48 項範圍不縮減。

## 有界 Mermaid 圖表的原生放大檢視（2026-10-05）

重新核對 reference `a9f633e09d49a85829b8236331b9e21f7e612634` 的 `frontend/src/recovered/features/conversation/workspace/mermaid.tsx`：真正 figure／expand button 可用 click、Return／Space 開啟 portal viewer，支援 0.1…8 倍縮放、pointer-anchored wheel、4-point drag threshold、fit／double-click、鍵盤 +／−／F／0／Escape 及關閉清理。native 原本只有三種有界 diagram 呈現，沒有這個入口。

`MermaidDiagramViewer.swift` 現在由真正 `TranscriptMessageView`／`GroupMessageBubble` 的 `NativeMermaidView` 接上 figure click、具原生鍵盤焦點及可及性名稱的 expand button。獨立 `@Observable` model 保存 transform／drag／close state；0.1…8 倍限制、pointer anchor、精確／非精確 wheel、Control／Command 加速、magnify、拖曳、fit／double-click 和本視窗的鍵盤操作共用同一 bounded state。非法或非有限幾何／事件拒絕，關閉後的晚到事件不復活；沒有 global event monitor，也沒有修改聊天或模型執行權限。

原生 preview 是可調大小的獨立 NSWindow，初次使用所屬螢幕可見範圍，提供 full-screen control／`fullScreenPrimary`，不是 reference 的 DOM portal。再次開啟同一 figure 保留窗口與縮放；source 改變、anchor 移除或 parent 關閉時清理原 window／model。延後通知以 object identity 檢查，舊關閉不能關閉後來的新圖表。Canvas 始終以 viewport 大小繪製，對 logical diagram 做 context transform，不為放大後的巨大座標建立巨大 bitmap；256 nodes／512 edges 的 sequence 在 8 倍縮放仍有實際 viewport-sized render 測試。

保留既有三種有界 parser／native layout 與安全 fallback。unsupported／unsafe source 不新增 viewer／link／資源載入；圖表 labels 保留原文，不因 UI 語言翻譯。七個新控制／說明 keys 補齊七語。沒有 JavaScript、WebView、外部 runtime 或新 dependency；新 source 以最小四個 project references 納入 Xcode 原生 App target。

有效 baseline 紅燈 `mermaid-viewer-route-red-v2.log` exit 1：真正 direct／group × 三種 diagram 的六個 cases 都沒有 expand action，兩個 fallback cases 通過。`route-red`、`focused-final-v2` 是新增測試的 Swift macro 編譯問題，不算產品紅燈；`route-green-v1／v2` 是離屏 SwiftUI Button 沒有可查的 NSButton instrumentation，保留日誌，不冒充產品仍無入口。最終用真正原生 expand button 的 click／focused Return／Space 測試，另外從兩條 actual route 檢查 native control 與 OCR，不靠獨立 model 冒充接線。

最後 `mermaid-viewer-focused-final-v3.log` exit 0：101 tests／12 suites（rich content 37／5、App 64／7）；新增 15 個方法。包括 bounded state、原生 key／mouse／wheel、原 window lifecycle／stale callbacks、maximum sequence render、八個 actual transcript cases，以及既有 reply／reference／rich content 回歸。七語 × 三種 diagram × 明暗共 42 張 viewer PNG；英語六張另 OCR 驗證 header 與內容，人工檢視涵蓋全部七語明暗與三種 diagram。圖片為隔離 NSHostingView／未顯示 window，不是使用者 App 的真人操作或 VoiceOver 證據。

最後 source 完整 `swift test --no-parallel` 的 `mermaid-viewer-full-final.log` exit 0：135 XCTest＋1,904 Swift Testing／225 suites（App 688／87）。兩項 opt-in live Codex 測試略過，不當成真實模型／外部帳號驗收；既有 CoreData NSXPCConnection 診斷仍出現，相關 tests 通過，不宣稱已修好。`mermaid-viewer-localization-final.log` 七語各 1,805 keys／0 missing；`git diff --check` 通過。`mermaid-viewer-native-final.log` BUILD SUCCEEDED 並真正編譯新 viewer source；`mermaid-viewer-package-final.log` exit 0：四個執行檔、deep strict 簽章及 app／XPC entitlements 通過。隔離產物 `.build/validation/MermaidViewerPackage/Filicon.app` 為 Debug／ad-hoc gate，不是 release／公證；未執行列印的 launch smoke。完整回歸不替代真人／外部驗收。

本批使用 SwiftUI／observable-model 技能分離可驗證 state、Swift 測試／CustomDump 技能比對完整值與固定商業 ID／日期，以及 SPM／Xcode 整合技能保留現有 target／dependency。未 push、啟動或重啟使用者 App／Xcode、改真實帳號／群組／聊天；日誌、PNG 及封裝只存於忽略的 `.build/validation/`。

本節取代下節歷史「尚無 diagram viewer」，但不取代 reference 的 shipped strict Mermaid runtime／完整語法、精確 layout／shape／direction／arrow geometry、KaTeX／table inline math、真人 focus／手勢／VoiceOver、OS full-screen transition 或最低 macOS runtime 驗收。`UI-04` 保持 partial，全部 48 項及其餘 namespace／舊資料歸屬、外部服務／release 缺口不變。

## 聊天待辦勾選狀態與表格行內格式（2026-10-05）

重新核對 reference `a9f633e09d49a85829b8236331b9e21f7e612634` 的 `frontend/src/recovered/features/conversation/workspace/transcript.tsx`：`assistantTextBlocks` 辨認 list item 開頭的 `[ ]`／`[x]`／`[X]`；`AssistantTextBlock` 呈現 `aria-checked`、`aria-disabled` 的唯讀狀態。表格 header／cell 同樣使用 `renderAssistantInlineText`，不是直接顯示 Markdown 字元；真正 assistant transcript 呼叫此元件。native 原本由 Foundation 保留 task marker 原文，表格亦是 `Text(value)`。

native 現以 Foundation block intent 及原文 source position 辨認真正清單首段的 literal task marker，狀態與文字 attributes 分開。保留 ordered ordinal、nested／quote prefix、續段、hard break、Unicode 與 inline formatting；跳脫、程式碼、強調、連結 label、一般段落或續段中的 `[x]` 不變成 task。呈現使用 constant binding、disabled 原生 checkbox，沒有任務 action／保存權限，不改訊息原文。狀態名稱／完成值與唯讀說明補齊七語。

表格只做 inline Markdown，支援粗體、斜體、刪除線、行內程式碼及 HTTP(S) 連結，保留原 Grid／橫向捲動。非 HTTP、custom／file／mail／relative scheme 與帶 credentials 的 URL 只保留文字；點擊另外重驗現有 `TranscriptLinkPolicy` 才呼叫 opener。table 不繼承 host 的 `sand-msg` navigation，也不新增 metadata、遠端圖片、HTML／JavaScript 或其他資源載入。完整 inline math 與其他 reference runtime 能力仍不是本批已完成範圍。

有效紅燈 `markdown-task-table-red.log` exit 1：兩個方法／三個 cases 直接重現 task 原文沒有狀態呈現（3 issues）。`focused-v1` 是測試把動態 String 傳給只收 literal 的 `l10n` 的編譯問題，不當作產品紅燈；離屏 AX probes 發現 `NSHostingView.accessibilityChildren()` 為空、native button role 為 `AXUnknown`，另一次 probe 編譯失敗亦保留。最後改檢查真正原生 disabled controls 的三個 off／on／on 值、嘗試 click 不改值；localized status 另以七語投影比對。沒有把這項離屏 native control 檢查稱為真人 VoiceOver 驗收。

`markdown-task-table-focused-final.log` exit 0：95 tests／10 suites（rich content 37／5、App 58／5），包括既有 prose、reference navigation、群組 reply、math／Mermaid fallback 與安全 metadata 邊界。新增九個測試方法，真正 `TranscriptMessageView` 與 `GroupMessageBubble` 產生七語 × light／dark × direct／group 共 28 張隔離圖片，三個狀態及 native read-only controls 每張檢查；英語四張另以 OCR 確認格式後的文字及未漏出 `[x]`、`**`、`~~`／backtick。人工抽查 14 張，覆蓋全部七語明暗與兩條 route；內容未因 UI 語言被翻譯或改寫。

最後 source 完整 `swift test --no-parallel` 的 `markdown-task-table-full-final.log` exit 0：135 XCTest＋1,889 Swift Testing／222 suites（App 673／84）。兩項 opt-in live Codex 測試略過，不當作真實模型或外部帳號驗收；既有 CoreData NSXPCConnection 診斷仍出現，相關 tests 通過，不宣稱診斷已修好。`markdown-task-table-localization-final.log` 七語各 1,798 keys／0 missing；`git diff --check` 通過。`markdown-task-table-native-final.log` BUILD SUCCEEDED；`markdown-task-table-package-final.log` exit 0：四個執行檔、deep strict 簽章及 app／XPC entitlements 通過。隔離產物 `.build/validation/MarkdownTaskTablePackage/Filicon.app` 是 Debug／ad-hoc gate，不是 release／公證；未執行列印的 launch smoke。完整回歸包含本批 actual-route renders，不替代真人 VoiceOver／focus 或最低 macOS runtime 驗收。

技能使用現代 SwiftUI 的唯讀 constant binding／分離 presentation 與 Swift 測試的固定商業日期／ID、隔離 AppModel／store、CustomDump 狀態及注入 link callback；沒有新 dependency。未 push、啟動或重啟使用者 App／Xcode、改真實帳號／群組／聊天。日誌、PNG 與封裝只存於忽略的 `.build/validation/`。

同時修正歷史 `UI-04 complete` 標記為 partial，沒有縮小全部 48 項的驗收範圍。reference `math.tsx` 的 shipped KaTeX 與 `mermaid.tsx` 的 shipped strict runtime／full-screen viewer／zoom／drag／fit 是可達功能；此批完成當下 native 尚為有界 MathML 及三種 diagram parser，沒有該圖表 viewer（後續 viewer 增量見上節）。其餘完整 runtime、表格 inline math、真人 VoiceOver／焦點及精確排版差異均保留；帳號 namespace／舊資料歸屬選擇、外部服務與 release 等其餘差異不由本批關閉。

## 單獨聊天無變更查看不執行 read-state UPSERT（2026-10-05）

reference `a9f633e09d49a85829b8236331b9e21f7e612634` 的 `agent-db.ts:207` 在保留 manual-unread、或非 manual 的 view time 不前進時直接回傳，不寫 unread KV。native domain 已正確回傳無變更，但 direct-chat SQLite 層忽略 Bool，仍寫入原 row。本批只在 `markViewed` 真正變更時執行 UPSERT；finite date、原 commit／binding lease、canonical owner／read row 檢查仍先執行，observation publication transaction 不移除。沒有無 I/O 或跨 process CAS 保證，沒有新增權限。

有效紅燈 `direct-unread-view-noop-red.log` exit 1：隔離 trigger 只拒絕 read-state UPDATE，三種 no-op × 已綁定／未綁定共六種真正 UPDATE 錯誤（1 test／6 cases／6 issues），console unlocked。最後 source `direct-unread-view-noop-focused.log` exit 0：93 tests／5 suites（核心 53／3，App 40／2），新增兩個方法。覆蓋原 manual flag／同時間／較舊時間不變、owner 與另一 owner 的 live observation／content 保留、changed view／explicit read／unread 的 SQL 失敗與重試／重開，以及 close／rebind-away-and-back／wrong binding／rejected host／missing／invalid／deleted／三種非有限日期拒絕；群組 UI 及 hidden confirmation Stop 回歸亦通過。Swift 測試技能以既有固定商業時間／ID、隔離 SQLite 和 CustomDump 保存完整 state 比對，沒有新 dependency 或略過測試。

最後 source 完整 `swift test --no-parallel` 的 `direct-unread-view-noop-full-final.log` exit 0：135 XCTest＋1,880 Swift Testing（222 suites；核心 982／108、App 664／84）。兩項 opt-in live Codex 測試略過，不當成真實模型或外部帳號驗收；既有 CoreData NSXPCConnection 診斷仍出現，相關 tests 通過，不宣稱診斷已修好。`direct-unread-view-noop-localization-final.log` 七語各 1,795 keys／0 missing，`git diff --check` 通過。`direct-unread-view-noop-native-final.log` BUILD SUCCEEDED；`direct-unread-view-noop-package-final.log` exit 0：四個執行檔、deep strict 簽章及 app／XPC entitlements 通過。隔離產物 `.build/validation/DirectUnreadViewNoopPackage/Filicon.app` 是 Debug／ad-hoc gate，不是 release／公證；未執行列印的 launch smoke。

沒有新增 UI layout／文字，完整套件既有 render 斷言通過，不新增真人 UI／VoiceOver 證據。legacy fallback、完整 core 帳號 namespace／遷移、雲端 session、live／release 與全 48 分類仍保留，整體 partial 不上調。未 push、啟動或重啟使用者 App／Xcode、改真實帳號／群組／聊天資料；日誌和封裝只存於忽略的 `.build/validation/`。

## hidden activity confirmation 的原審核卡取消時序（2026-10-05）

解鎖後 `group-unread-ui-full-final-v2.log` 完整跑完但 exit 1：核心 980 tests／108 suites 通過，App 663／84 有一項既有 Stop/local assertion 失敗，durable review card 仍為 running 而不是 approved；console unlocked，不能歸因於鎖定或算整輪通過。追查發現 broker 核准與卡片最後 SQL 保存是不同非同步邊界，待審 UI 已移除時 native Stop 只收集 pending review IDs，會漏掉尚未保存完成的原卡。

有效紅燈 `activity-review-stop-red.log` exit 1：隔離 SQL trigger 只拒絕最後 approved-card 保存，真正 local confirmation 已出現，但停止後 canonical 卡仍 running、UI 卡卻 approved（1 test／2 issues）。現在 host 在原 acknowledgment/run 註冊審核時保留 exact IDs；停止只退休同 owner 的 unfinished waiting／running 卡，已完成或無關卡不變。native handler 同步捕捉原 execution，所有後續保存沿用同一 lease／binding，不在舊 execution 移除後退回無 fence 的 snapshot write；每個 await 邊界重新檢查撤銷，晚到 action 不改 UI。取消成功後僅投影 exact cancelled review cards，不把整份 canonical 聊天覆蓋新帳號 UI。

正常 provider 可以在 broker 核准／拒絕後先結束；final chat snapshot 現在等待已點擊的原 review action 完成保存，保持原 lease 到該動作結束。Stop／owner cycle 立即撤銷 scope 並解除等待，沒有延長工具 grant、重跑確認或自動同意 local write。既有 local Stop fixture 另明確等到 canonical approved 才檢查保留 completed approval；新增 SQL-save failure 與點擊後 Task 尚未開始即 Stop 的覆蓋，不將 running 接受為成功。

`activity-review-stop-focused-v1.log` 是修改時 Store facade 仍回傳 Void 的編譯錯誤，不當作產品紅燈；修正 facade 回傳原 canonical cleanup 結果後，v2 聚焦 46 tests／3 suites 通過。`group-unread-ui-focused-final-v2.log` 的混合聚焦另有兩個既有排程／question 方法失敗（3 issues）；`activity-review-stop-neighbor-recheck.log` 單獨重跑兩方法通過，沒有移除或跳過測試。最後 source 明確 `--no-parallel` 的 `activity-review-stop-focused-final.log` exit 0：65 tests／4 suites（核心 25／2，App 40／2），包含正常核准／拒絕的 canonical terminal 卡與非 streaming 回合、三種 Stop 邊界、SQL 故障、不執行取消寫入、原 owner SQL fence 及卡片 router。最後整套重跑亦通過，紀錄見下節；技能使用隔離資料／provider、既有固定商業時間及 CustomDump，不降低原存檔或權限檢查。

## 群組未讀側欄與 scoped 原生操作（2026-10-04）

本批接上下一節已驗證的 canonical group read store。真正 `FiliconSidebar` 的群組列顯示 durable unread count（超過 99 顯示 `99+`），並重用七語的可及性說明及「標示為已讀／未讀」選單；側欄點選是明確 human read。前景 arrival／window focus 則只在原群組仍可見、主視窗有焦點、沒有 onboarding／帳號／更新／工具核准／error 遮蓋、history 已載入且 message IDs 匹配原 canonical snapshot 時記 viewed，保留 manual-unread。不把 pending wakes、另一同名群組或載入失敗當作零未讀。

native handler 在建立 Task 前，從原 store／group／member／account lease 同步取得獨立可取消的 action；不在非同步執行時追隨最新選取或重獲權限。human choice 不被 focus 或 projection refresh 覆蓋；較新的 human choice 只撤銷原 pending choice。route／selection／失焦循環撤銷 automatic read，membership／移除恢復／account away-and-back 亦撤銷原 action。投影載入以 owner generation 及 epoch 拒絕晚到結果，真正 member saved callback 刷新 canonical count；保存失敗保留已知 count 及原始 bytes，不發布假的已讀。read action 不回答 question、重播工具或修改 history、排程、review／spend-guard cards。

有效紅燈 `group-unread-ui-red.log` exit 1：在 224-point 的真正群組側欄 OCR 能找到 room，但 canonical 123 arrivals 沒有 `99+`（1 test／1 issue），不是以獨立 badge 冒充接線。`group-unread-ui-focused-v1.log` 是新 fixture 的 callback member 路徑及 async assertion 編譯錯誤，修正測試後另重跑，不當作產品語意紅燈。`group-unread-ui-focused-final.log` exit 0：99 tests／5 suites（核心 18／1，App 81／4），包含新 10 個 App methods 及獨立 child lease 測試。隔離 fixtures 驗證原 human identity、六種 automatic 拒絕、四種 owner 循環、三種保存失敗、pending question 不被回答及真正 shared `SendMessage` saved callback。

reference `agent-db.ts` 的 `markViewed` 在保留 manual-unread 或相同／較舊查看時間時不寫入。native 原先仍保存整份群組 envelope；`group-unread-view-noop-red.log` exit 1 在隔離寫入故障重現三種無變更查看都拋保存錯誤（1 test／3 cases／3 issues），不是鎖定檔案的讀取拒絕。現在僅在 `markViewed` 真正改變 state 時保存，原 store／membership／host lease 及 original-record 檢查仍先執行，closed no-op 也拒絕；explicit read／unread 保存契約不變。`group-unread-view-noop-focused.log` exit 0：核心 19 tests／1 suite 與受保護檔案探針 1 test／1 suite 通過；沒有移除保護，探針通過時 console unlocked。

七語×明暗共 14 張真正 narrow sidebar render 斷言通過，另逐語檢視 selected row 的 `99+` 與 working spinner 無重疊；使用者 fixture 名稱／正文保留原文。最後 source 的 selected-render fixture 在完整測試中亦通過。UI 測試使用 offscreen `NSHostingView`，沒有啟動使用者 App 或操作真人視窗，不宣稱焦點、context-menu 點擊或 VoiceOver 已 live 驗收。七語各 1,795 keys／0 missing，沒有新增 UI keys。

完整 `group-unread-ui-full-final.log` 在途中再次鎖定 Mac，受保護 fixture 檔案出現 Cocoa 257／POSIX 1 拒絕；同時確認 `IOConsoleLocked=Yes`。核心 979 tests／108 suites 與本批 Group read UI suite 已通過，但其餘 App suites 未可靠完成，不能稱整輪綠燈。只停止 stdout／stderr 綁定該日誌的本任務 test helper 及其 swift-test parent，保留失敗日誌（exit 143）；沒有停止使用者 App／Xcode、略過測試或降低檔案保護。解鎖後 v2 的真實 Stop 失敗與修正見上一節。

最後 source 明確 `swift test --no-parallel` 的 `group-unread-ui-full-final-v3.log` exit 0：135 XCTest＋1,878 Swift Testing（222 suites；核心 980／108、App 664／84）。新 group UI suite、三種 Stop 邊界及先前混合聚焦失敗的兩個排程／question 方法均通過；兩項 opt-in live Codex 測試仍略過，不能當成外部模型／帳號驗收。`group-unread-ui-localization-final-v2.log` 七語各 1,795 keys／0 missing，`git diff --check` 通過。

群組 UI 的早期 `group-unread-ui-native-final.log` BUILD SUCCEEDED，`group-unread-ui-package-final.log` 四個執行檔、deep strict 簽章及 app／XPC entitlements 通過；這兩輪在後續 no-op／Stop 修正之前，不能冒充最後 source gate。最後 source 另以 `group-unread-ui-native-final-v2.log` BUILD SUCCEEDED 及 `group-unread-ui-package-final-v2.log` exit 0 驗證四個執行檔、deep strict 簽章與 app／XPC entitlements。最後隔離產物 `.build/validation/GroupUnreadUIFinalPackage/Filicon.app` 與保留的早期 `.build/validation/GroupUnreadUIPackage/Filicon.app` 均為 Debug／ad-hoc gate，不是 release／公證；未執行列印的 launch smoke。本批使用測試及現代 SwiftUI 技能，採隔離 store、controlled clock、同步捕捉 action identity 與 named handlers；日誌、PNG 及封裝只保留在忽略的 `.build/validation/`。

本節局部取代下一節歷史「群組側欄／manual／focused callback 尚未接線」，最後本機完整回歸已通過，但不取代真人 UI gate。legacy fallback、完整 core 帳號 namespace／遷移、雲端 session、live／release 及全 48 分類仍各自保留，整體 partial 不上調；atomic JSON 與原 lease 不是跨 instance／process CAS。未 push、重啟使用者 App／Xcode 或改真實帳號／群組／聊天資料。

## 群組聊天的 canonical 已讀／未讀儲存基礎（2026-10-04）

reference `a9f633e09d49a85829b8236331b9e21f7e612634` 的 `agent-db.ts` 提供 `getUnreadState`／`markActivity`／`markViewed`／`markRead`／`markUnread`；`session-summaries.ts` 的 `buildSummary` 在 `isGroup` 分支亦使用同一 unread state。`group-chat-glue.ts` 在非前景的群組公開訊息保存後呼叫 `markSessionActivity`；`session-runtime.ts` 在前景 arrival／focus 保留 manual-unread。native 原本只在 direct-chat SQLite 保存這些標記，群組的 `groups.json` 沒有對應資料。本批先補真正群組 store，而不是拿 direct chat 或 pending wakes 當近似來源。

`groupReadBookkeeping` 使用獨立 schema 1，保留每個精確 group ID 的四個 read fields 及 durable activity message IDs；既有 envelope schema 2、群組／訊息 ID 和短地址不變。公開文字、附件／圖片及問題／secret 卡與真正人類回覆才計 arrival；tool-only 更新、空 PASS／failure notice 與 host 的非人類 routine seed 不計。第一次真正公開的同一訊息可取得 receipt，其後編輯、反應、metadata／成員保存及歷史重播不重算；同名群組不共享標記。訊息與 receipts／count 在同一 atomic JSON envelope 保存成功後才發布到記憶體，不因舊 clock 或 replay 重複增加。

只在舊 envelope 缺少整個欄位時 seed 歷史 IDs，不把全部舊訊息當新未讀，也不在開啟時重寫來源；沒有宣稱還原 reference mtime 的歷史 activity timestamp。current bookkeeping 的 null、缺失／重複／孤立 record、非法 state／receipt 或未知版本會拒絕，原始 bytes 不覆寫，不默認空值／已讀。原生 read action 重用四個 domain 欄位的 monotonic timestamps／manual flag；只更新 read record，不回答 pending question、重新排程或改群組 history／permission。

non-Codable host lease 保留原 GroupService instance、group ID、member IDs、可撤銷生命期及選配 inherited host／account scope，到最後同步保存。membership-away-and-back、手動 close、host scope cycle 與換 instance 不能復活舊 action；失敗的 membership 保存不改成員或撤銷已有效的 lease。automatic view 另要求原 activity receipts／read state，不能清除較新的 arrival 或手動未讀；explicit read 可涵蓋當前 canonical 訊息。這是本機 read bookkeeping，不是 account namespace、model tool 或執行 grant。

有效紅燈 `group-unread-foundation-red.log`：真正公開訊息保存後缺少 bookkeeping（1 test／1 issue）。`group-unread-foundation-rollback-red.log` 另重現保存失敗後 reaction／speaker offset 仍留在記憶體（1 test／7 cases／2 issues）；這些未提交內容可能被下一次 read 保存帶入。GroupService 現在統一回滾整個失敗 envelope，移除只回滾部分 message array 的分散處理；模型／工具尚未開始時的失敗不執行 responder。native read 保存亦只在成功後發布。

最後 source 聚焦 `group-unread-foundation-focused-final.log` exit 0：69 tests／9 suites（核心 54／8，App 群組排程 15／1）；新增 17 個測試方法。涵蓋真正 member publication／tool updates、background seed、human question 不被 read 回答、manual／focus、同名 rooms、membership／host cycles、八種 atomic-save failure、八種 corrupt-data、legacy seed／reopen／replay／receipt tombstone、monotonic divider 及非有限日期。測試技能使用隔離 stores、固定商業時間與 controlled clock；不使用真實模型、帳號或群組。

完整 `group-unread-foundation-full-final.log` 跑完但 exit 1，既有 direct-session Stop fixture 在 pending UI 已發布、SQL 尚未完成時取消，卻要求原本不存在的 durable review card；`group-unread-stop-race-recheck.log` 單獨重現同一 nil-card 斷言。fixture 現先讀取 canonical store，等待真正 waiting card 落盤才取消，保留原 streaming／cancelled-or-approved／沒有寫檔與 schedule bytes 不變的斷言；production cancellation fence 不變，不在撤銷後補造卡片。`group-unread-foundation-focused-final-v5.log` exit 0：74 tests／5 suites（核心 30／3，App direct／group 44／2），包含修正後兩個 Stop phases。較早 `focused-final-v3`／`v4` 均在執行測試前遇到 ad-hoc Code Signing internal error，當時磁碟剩約 239 MB；只清理有本輪 build logs 證明的三份 ignored DerivedData（可重建），保留日誌與封裝後，原簽章設定重跑通過。沒有降低 protection／簽章檢查。

最後 source 完整串行 `group-unread-foundation-full-final-v2.log` exit 0：135 XCTest＋1,865 Swift Testing（221 suites；核心 978／108，App 653／83）。兩項 opt-in live Codex 測試略過，不當作真實模型／外部服務驗收。七語各 1,795 keys／0 missing。`group-unread-foundation-native-final.log` 在 SDK 預編譯遇到明確 `No space left on device`，不是 compile 語意紅燈；又清理五份有本任務 build logs 證明的 ignored DerivedData，保留日誌／封裝並可重建，不碰真實資料。

最後 `group-unread-foundation-native-final-v2.log` BUILD SUCCEEDED；`group-unread-foundation-package-final.log` 四個執行檔、deep strict 簽章及 app／XPC entitlements 通過。隔離產物 `.build/validation/GroupUnreadFoundationPackage/Filicon.app` 為 Debug／ad-hoc gate，不是 release／公證；未執行列印的 launch smoke。最後 source 只修改儲存層與上述 fixture，不新增 UI 文字／佈局；沒有真人／VoiceOver gate。日誌與封裝留在忽略的 `.build/validation/`。

本節只取代下面歷史「群組沒有 canonical read 儲存」的基礎部分。群組側欄 count／manual actions／focused visible callback／projection refresh 與真人／VoiceOver 尚未接線或驗收；不是完整 group unread UI parity。legacy fallback、完整 core 帳號遷移、雲端 session、live／release 及全 48 分類仍各自保留，整體 partial 不上調。atomic JSON 是單 store 保存，不宣稱跨 store、獨立 instance／process 的 CAS 或完整群組帳號隔離；未 push、重啟使用者 App／Xcode 或改真實資料。

## 回答活動卡片後的原聊天確認回合（2026-10-04）

再次核對 reference `a9f633e09d49a85829b8236331b9e21f7e612634`：`sand-automation-spend-guard.ts` 的 `renderSpendGuardAnswerAck` 要求一句短確認、不重編排程、不再次詢問；`widget-responses.ts` 在 host 已保存選擇後以 `appendUserMessage: false`／`awaitTurn: false` 將它交給原 agent，模型失敗不回滾已生效的選擇。

native 現在於真正 service outbox 回答及原聊天的 native system receipt 均落盤後，透過同一個 shared direct runner 排入一次 hidden acknowledgment。目標仍是原 account／agent／canonical chat，不跟隨畫面選取、不新增聊天；provider 不支援工具時拒絕，不降級 plain text。五種選擇只產生 ephemeral host reminder，要求短 `SendMessage` 確認；沒有假的持久 user row，也不重跑原任務或改排程。history 只來自原聊天，排除 host bookkeeping；attachments、saved facts、memory suggestions／episodes／synthesis 及 workflow library 不注入。原 persona 及 host 工具／peer 核准流程仍在，不增加任何 grant。

process-local FIFO 依實際 click order 而非可能倒退的回答時間；原聊天忙於回合／peer recovery／model sync，或正在等人類 question／secret 時保留排隊。待原工作結束才執行；最多 64 個 pending＋active confirmations，超出只略過模型確認，不回滾選擇或抹掉 native receipt。queue 不保存，重開／reload／重複 callback／receipt 補寫不 replay。每個確認另保留原 repository binding lease、account generation／scope 及原 provider／model／reasoning；重綁／隱藏／刪除／封存／帳號循環或 Stop 使其失效。最終訊息及 review-card SQL 保存仍用該原 lease，不能在 finalization 換成較寬的 account lease。

取消測試另外抓到 canonical streaming placeholder 未退休、Stop 顯示假儲存錯誤的問題。現以獨立 native cleanup 僅取消原 owner 的已知 run ID／pending review ID，不接收聊天 snapshot、不新增正文、復活模型 lease 或修改另一 owner；已完成行及無關訊息／卡片保留，SQL 失敗回滾。帳號切換亦可退休原 run 的未完成本機紀錄，這是取消收尾，不是舊帳號模型回合或 publication permission。晚到 provider 即使忽略 cancellation 仍不能發表；停止不永久留下等待卡片。

有效紅燈 `spend-guard-answer-ack-red-valid.log` 重現 Resume／Stay paused 保存後沒有模型確認（1 test／2 cases／4 issues）；`spend-guard-answer-ack-write-cancel-red-v2.log` 重現四種 active cancellation 留下 streaming row，Stop 另出現儲存錯誤（2 tests／5 issues，檔案核准測試已通過）。寫入測試較早使用了未選取原聊天的 UI intent、並誤以為 review denial 會返回普通 tool result；這些 fixture 失敗及 async assertion 編譯失敗各自保留，不當成產品核准 gate 缺失。`focused-final.log` 的一項失敗是 fixture 把原生 review 的 `approved` 誤寫成 `succeeded`；只修正既有契約的斷言。

最後 source 聚焦 `spend-guard-answer-ack-focused-final-v2.log` exit 0：172 tests／7 suites（核心 71／3，App／direct／group／router 101／4）。涵蓋五選項、真正 shared model／SendMessage、無假人類／私有 draft、FIFO、pending question 與真實 human reply、重開不 replay、保存／provider 故障、十五種最後 binding SQL fence、paged history 保留、八種 cancellation-only storage 邊界，以及真實雙重檔案核准／兩階段 Stop／晚到 provider 拒絕。

最後 source 完整串行 `spend-guard-answer-ack-full-final.log` exit 0：135 XCTest＋1,848 Swift Testing（220 suites；核心 961／107，App 653／83）。兩項 opt-in live Codex 測試略過，不當作真實模型或外部服務驗收。`spend-guard-answer-ack-native-final.log` BUILD SUCCEEDED；`spend-guard-answer-ack-package-final.log` 四個執行檔、deep strict 簽章及 app／XPC entitlements 通過。隔離產物 `.build/validation/SpendGuardAnswerAckPackage/Filicon.app` 為 Debug／ad-hoc 離線 gate，不是 release／公證；未執行列印的 launch smoke。七語各 1,795 keys／0 missing，`git diff --check` 通過；沒有新增 UI layout 或文字，不新增真人／VoiceOver 驗收。日誌及產物僅保留在忽略的 `.build/validation/`。

本節只取代下面歷史 canonical direct-chat branch 的「hidden model answer acknowledgment 尚未接線」。legacy unbound fallback、group read state、完整 core 帳號遷移、雲端 session、真人／VoiceOver、live／release 及全 48 分類仍各自保留，整體 partial 不上調。不宣稱模型一定遵循短句、跨 process lease 或跨 store 原子交易；失敗保留 native 已套用的確認，不 rollback／重送。未 push、啟動或重啟使用者 App／Xcode、改真實帳號／群組／聊天資料。

## 同一次檢查保留原卡片的回答選項（2026-10-04）

再次核對 reference `a9f633e09d49a85829b8236331b9e21f7e612634`：`automation-spend-guard-runtime.ts` 在 automatic pause 保留原 `cardEntryIds` 並新增 paused entry；`handleWidgetAnswer` 核對仍在 active set 的 host entry 與該 widget 的原選項，而不是要求每張卡都符合最新 stage。Keep／Never ask 可由未回答的原 nudge 恢復 guard-paused routines；Pause 保留檢查，Resume／Stay paused 只屬於 paused widget。檢查結束即退休其餘 sibling entries。

native 現在仍先核對當前 owner／cycle ID，再以原始 host outbox entry ID、immutable account／conversation、未回答狀態及該 entry 的選項決定是否接受。App 只由 service outbox 發出 retained nudge 的 live presentation，保留原 binding lease／account generation，不能以模型或匯入 metadata 取得權限。automatic stage change 可保留未回答 nudge 的原 lease；已回答、重綁／隱藏／帳號離開再回來及換 cycle 的回呼不復活。workspace／無 entry 的舊入口仍要求當前 stage，不把任意舊 prompt 當成 host entry。native system receipt／排程同筆保存和聊天 receipt 補寫的原契約保留，沒有 hidden model acknowledgment 或新模型回合。

同一 cycle 的新 stage 必須沿用第一張卡的原目的地；不能借 automatic pause 在另一帳號或聊天建立新的回答入口。schema 3 亦拒絕同一 owner／cycle 跨目的地的矛盾 outbox，保留原來源而不正規化重寫。沒有改 schema、修補真實資料或新增遷移權限。

有效紅燈 `spend-guard-retained-nudge-red.log`：core 的三種 nudge 選項在 auto-pause 後遭 staleCard 拒絕（1 test／5 cases／3 issues），實際 App 重開後原 nudge 沒有 live action（1 test／3 cases／3 issues）。`spend-guard-retained-destination-red.log` 重現新 stage 可被改投，以及矛盾目的地 outbox 未拒絕並改寫來源（2 tests／4 issues）。`spend-guard-retained-focused-final.log` 另是新增測試把 `#require` 巢狀放入另一 macro 的編譯錯誤，修正後另跑最終 gate，不當成產品語意紅燈。

最後 source 聚焦 `spend-guard-retained-focused-final-v2.log` exit 0：155 tests／6 suites（核心 64／2，App／direct／group／router 91／4）；含五種原選項、auto-pause／重開、原 callback／lease、錯選項／錯 stage／retired sibling、rebind／hidden／account cycles、假 entry、immutable destination 與 SQL receipt 故障復原。

最後 source 完整串行 `spend-guard-retained-full-final.log` exit 0：135 XCTest＋1,834 Swift Testing（220 suites；核心 957／107，App 643／83）。兩項 opt-in live Codex 測試略過，不當作真實模型或外部服務驗收。`spend-guard-retained-native-final.log` BUILD SUCCEEDED；`spend-guard-retained-package-final.log` 四個執行檔、deep strict 簽章及 app／XPC entitlements 通過。隔離產物 `.build/validation/SpendGuardRetainedPackage/Filicon.app` 為 Debug／ad-hoc 離線 gate，不是 release／公證；未執行列印的 launch smoke。七語各 1,795 keys／0 missing，`git diff --check` 通過。沒有新增 UI layout 或文字，不新增真人／VoiceOver 驗收；日誌及產物僅保留在忽略的 `.build/validation/`。

本節取代下面歷史「native 只接受當前 stage、retained 舊 nudge 是唯讀」的 canonical host-entry 部分；錯選項、已回答／退休的 entry、模型 metadata、無 canonical lease 與 ownership cycles 仍拒絕。legacy unbound fallback、hidden model answer acknowledgment、group read state、完整 core 帳號遷移、雲端 session、真人／VoiceOver、live／release 與全 48 分類仍各自保留，整體 partial 不上調。未 push、啟動或重啟使用者 App／Xcode、改真實帳號／群組／聊天資料。

## 背景回合的一次性活動提醒（2026-10-04）

再次核對 reference `a9f633e09d49a85829b8236331b9e21f7e612634`：`automation-spend-guard-runtime.ts` 的 nudge transition 保存 widget 後回傳 `renderSpendGuardNudgeReminder`；`automation-run-path.ts` 只為非群組的 background automation trigger 將提醒附於同一 wake。manual、group、awaiting-ack 與 pause 不重送，也不是額外的模型回合。

native 現以不可 Codable／無 public initializer 的 host nudge value 捕捉原 agent、card、canonical account／conversation、view time、unread／retained fires 和可撤銷來源。process-local pending transition 跨越 scheduler 的預先 evaluate，僅在一次成功 background admission 消耗；不保存 reminder queue、不在重開／後續 awaiting-ack／查看或回答後補發。host 必須先依原綁定 lease 將永久卡片保存到原聊天，才能讓模型說「App 已詢問」；沒有 canonical source 或 publication host 時不假稱已保存。排程 publication 失敗保留原 nudge 與尚未 claim 的到期任務可重試；不宣稱事件 ingress 可重送已去重的 event。

publication 的 await 後重新檢查 owner scope、當前 card／stage、definition revision／enabled、schedule snapshot、claim／busy 與 dispatch epoch，不能用舊候選覆蓋中途的新狀態。SQL publication 使用獨立的 tracked mutation lifetime，不在 repository publication lock 中取得來源 observation lock。直接對話的原 consent、工具／peer／saved-facts 權限不增加；未審核的 text-only branch 不取得 canonical history 或 tools。提醒僅進入既有 ephemeral wake，不變更任務正文／持久聊天，不偽造 user answer；期限在真正執行前讀目前時區，已審核 group 仍豁免。

有效紅燈分開保存：`spend-guard-reminder-red-valid.log` 在真實 App background fixture 重現缺少 hidden reminder 及 inference 前沒有永久卡片（1 test／3 issues）；`focused-final.log` 的 event fixture 重現 host value 被 native manual／group／peer request 重用（3 issues），request renderer 現也拒絕這些身分；`spend-guard-reminder-time-zone-red.log` 重現 scheduler 沿用啟動時時區（1 test／2 cases／1 issue）。早期測試 autoclosure／Equatable 編譯失敗另保留，不當作產品紅燈。

`spend-guard-reminder-focused-final-v3.log` 的核心 37 tests 通過，但 App 的受保護 `agents.json` 讀取遭 Cocoa 257／POSIX 1 拒絕，該輪不能算通過。其後 console unlocked 且 isolated protection probe 通過，沒有降低檔案保護。最後 source 聚焦 `spend-guard-reminder-focused-final-v4.log` exit 0：151 tests／6 suites（核心 63／2，App／direct／group／router 88／4）；含排程預先 evaluate、事件與去重、only-once、manual／group 排除、publication retry、answer／view／pause／scope／destination／closed source／queued edit／competing manual fences，以及真實 App 卡片-before-inference、未審核 plain history／tool 邊界和即時時區。

最後 source 完整串行 `spend-guard-reminder-full-final.log` exit 0：135 XCTest＋1,830 Swift Testing（220 suites；核心 956／107，App 640／83）。兩項 opt-in live Codex 測試略過，不當作真實模型或外部服務驗收。`spend-guard-reminder-native-final.log` BUILD SUCCEEDED；`spend-guard-reminder-package-final.log` 四個執行檔、deep strict 簽章及 app／XPC entitlements 通過。隔離產物 `.build/validation/SpendGuardReminderPackage/Filicon.app` 為 Debug／ad-hoc 離線 gate，不是 release／公證；未執行列印的 launch smoke。七語各 1,795 keys／0 missing，`git diff --check` 通過；沒有新增 UI layout 或文字，不新增真人／VoiceOver 驗收。日誌及產物僅保留在忽略的 `.build/validation/`。

這只取代較早「host nudge reminder 未接線」的 canonical direct-chat 分支，不是 hidden model answer acknowledgment turn，也未關閉 reference retained nudge entry 的多階段回答差異。無 canonical chat 的 legacy fallback、group read state、完整 core 帳號遷移、雲端 session、真人／VoiceOver、live／release 與全 48 分類驗收仍保留；整體 partial 不上調。未 push、啟動或重啟使用者 App／Xcode、改真實帳號／群組／聊天資料。

## 活動提醒的永久聊天紀錄與回答確認（2026-10-04）

reference `a9f633e09d49a85829b8236331b9e21f7e612634` 的 `automation-spend-guard-runtime.ts` 保存實際 `send-message` widget entries，nudge／paused 使用不同 entry ID；`handleWidgetAnswer` 核對 entry 與選項，`widget-responses.ts` 將回傳的 ack 作為 `modelPrompt` 呼叫 `sendPrompt`，設定 `appendUserMessage: false`／`awaitTurn: false`。本批補永久聊天 widget 與確定性的 native system 回答確認，不把 UI 投影或模型口頭宣稱當成已保存訊息，也不宣稱已接上原版 hidden model acknowledgment turn／host reminder。

automation schema 3 的 immutable outbox 保存原 account／agent／conversation、guard stage、prompt／ack ID 及回答日期；1／2 遷移為空 outbox，損壞／重複 entry 或錯階段回答拒絕且不重寫來源。nudge 與 paused 可共用 guard ID，但各有永久 entry／ack ID，舊階段不得回答。選擇與排程變更在 automation store 同筆保存；原始 generation／lifetime／binding lease 仍保留到最終同步提交。聊天另以完整 canonical history 保存 prompt 更新＋system ack，保留既有歷史、反應與短地址；ack 保存故障重開可按原目的地補寫，不再次套用排程選擇、不改投替代聊天／帳號。兩個 stores 並非原子交易，derived transcript reconciliation 也不是同筆 SQL。

新 host prompt 計一次 canonical arrival；更新、system ack 與 replay 不增加未讀。materialization 後更新 guard count，避免舊零值在另一 owner 的下一次 reload 才跳成一；已完成的 read receipt 在後續 prompt arrival 前結束，不因新卡片誤回報失敗，尚未提交的舊 read 仍撤銷。歷史／匯入卡沒有回答權限、generic retry／dismiss 或無限 spinner；模型輸入只排除 scoped host outbox 的非人類 ID，匯入 metadata 不可隱藏人類訊息。native summary／confirmation 與 in-chat search 使用七語 closed keys；global FTS 保存 canonical 英文摘要，不宣稱索引全部翻譯。

有效故障證據分開保留：owned test process 的 sample 證明持有 binding lease 時重新進入 public `save` 的 lease cleanup 死鎖，改用不能變動 owner／visibility 的 private storage commit，未改成遞迴鎖或放寬 fence。`spend-guard-transcript-fractional-red.log` 重現 4 種次毫秒日期中的 3 個 valid receipt 被拒，改以 millisecond 正規化後通過；`focused-v9` 重現上述 unread 投影／已完成 read 的 6 issues。`spend-guard-transcript-japanese-title-red.log` 實際 OCR 重現日文標題截斷（1 test／12 issues），共用 renderer 的 title／subtitle 現可換行。先前因受保護檔案拒絕、fixture readiness／零 intrinsic height 或測試 API 編譯錯誤造成的失敗另保留，不冒充產品語意紅燈。

解鎖後 `spend-guard-transcript-full-unlocked.log` 完整跑完但 exit 1：舊 direct-session fixture 把服務層的 Keep／Never ask 相容回答當成已 paused 原生卡片的選項，兩個 `nextRunAt` 斷言失敗；實際共用 UI 的 paused stage 只有 Resume／Stay paused。`spend-guard-transcript-full-final.log` 另重現 group-session fixture 的同一錯誤假設（2 issues）。兩條 fixture 現先證明錯階段回呼不改定義、審核或原始 outbox bytes，再以畫面真正提供的 Resume 驗證原審核與 shared runner 可繼續；原有 revision／nextRunAt／durable binding／實際 run ID 斷言保留。核心服務層原有三種 continuing 回答的相容測試保留且通過，不因本機 UI 契約移除。另以 `spend-guard-transcript-workspace-stage-red.log`（1 test／2 cases／6 issues）重現未綁定、無 outbox 的 native workspace 回呼仍接受錯階段回答；App 的共用入口現在先檢查當階段選項，與有 ledger 的聊天路徑一致，不放寬保存契約。修正後的最終完整回歸見下方，不用中間綠燈取代最後 source。

最後 source 聚焦 `spend-guard-transcript-focused-final-with-group.log` exit 0：144 tests／6 suites（核心 58／2，App／router／direct 與 group routine 86／4），包含五種回答、nudge→pause 雙 entry、原始身分失效、ack SQL rollback／重試／重開、不再次 reschedule、完整 history／FTS／reaction／unread 及日期 round trip。native 回呼有／無 outbox 均拒絕錯階段選項，真正 Resume 保留原審核並使用 shared runner；核心服務層的三種 continuing 相容回答仍保留。98 個 312-point 歷史卡 render 覆蓋 7 種卡片 × 七語 × 明暗，另有 28 個 live native、28 個 workspace、14 個未讀 badge 及實際永久 entry 的完整 `ChatDetailView` OCR／PNG；日文 14 個 variants 要求完整標題 OCR。人工檢視各語代表圖與修正後日文長標題，並非逐張人工檢視 98 張或 live／VoiceOver 驗收。七語各 1,795 keys／0 missing，`git diff --check` 通過。

最後 source 的 `spend-guard-transcript-native-final.log` BUILD SUCCEEDED；`spend-guard-transcript-package-final.log` 四個執行檔、deep strict 簽章及 app／XPC entitlements 通過。隔離產物 `.build/validation/SpendGuardTranscriptPackage/Filicon.app` 為 Debug／離線 gate，不是 release／公證；未執行列印的 launch smoke。日誌、PNG 及產物只留在忽略的 `.build/validation/`。

較早完整串行 `spend-guard-transcript-full.log` 途中 macOS 再次 `IOConsoleLocked=Yes`；核心 951 tests／107 suites 先通過，其後受保護 fixture 的 Cocoa 257／POSIX 1 及衍生失敗使該輪不能算完整通過。只停止有 log FD 證明的 owned swift-test／testing-helper（exit 143），保留日誌、未降低檔案保護。

最後 source 完整串行 `spend-guard-transcript-full-final-v2.log` exit 0：135 XCTest＋1,823 Swift Testing（220 suites；核心 951／107，App 638／83）。兩項 opt-in live Codex 測試略過，不當作真實模型／外部服務驗收；不拿前批 1,805 tests 或中間 fixture 失敗充作本批結果。最終 native／封裝使用上方 `-final` 日誌；之後只修正 group 測試契約及驗收紀錄，沒有再修改 production source。

本節局部取代下方歷史「只有 live projection、沒有永久 entries／回答確認」。reference 在 pause 後保留 nudge 與 paused 的 host entry IDs，仍可按各 widget 原選項回答；native 目前只接受當前 stage，舊 nudge 仍是唯讀紀錄，不能以本批雙 entry 保存宣稱完整多 entry 回答 parity。原版 hidden model acknowledgment／host reminder、group read state、legacy unbound fallback／完整 core 帳號遷移、雲端 session、真人 UI／VoiceOver、live／release 與全 48 分類仍各自保留，整體 partial 不上調。lease 僅 fence 同 repository，不宣稱 cross-process snapshot CAS 或跨 store 原子交易；未 push、啟動或重啟使用者 App／Xcode、改真實帳號／群組／聊天資料。

## 聊天內的原生活動提醒卡片（2026-10-03）

reference `a9f633e09d49a85829b8236331b9e21f7e612634` 的 `automation-spend-guard-runtime.ts` 以 `issueGuardCard` 在 active／background session 保存 host-issued `send-message` widget，`handleWidgetAnswer` 驗證 entry ID 與 widget 選項並回傳 acknowledgment；這不是模型說已產生按鈕。Filicon 本批先補實際 bound direct chat 的 native 操作入口，重用工作區的已保存 card ID、五種回答及既有核准／pause／resume 保存邏輯，不另建一套回答權限。

presentation 由當前 account／generation、未封存 owner、唯一 canonical binding 與原始 repository lease 建立，不按聊天標題／名稱推斷。hidden／unpaged 的第二綁定同樣造成拒絕，舊 callback 在重綁、移除、隱藏、封存、帳號離開再回來或 card phase 改變後不復活。最終同步 guard-store 保存仍持有原 lease；不在延遲回答時尋找新的 lease。較新 reload 的 epoch 防止舊投影覆蓋或關閉被重用的有效 lease。單純導航不撤銷已捕捉的人類回答，但它只作用於原 owner，不能改投目前選取的聊天。

查看、read／unread 及重新開啟不回答或解除 pause；原本持久化 card ID 重開後仍可解析。錯階段選項與模型／匯入 widget 沒有 native authority。寫入失敗保留未回答卡片及定義，清除 UI answering 狀態後可重試，不部分恢復；已審核 group 豁免、人工停用、peer／tool／background-memory 同意不放寬。這批不把卡片保存成假真人或模型訊息，不增加聊天 arrival／未讀計數。

有效紅燈 `spend-guard-chat-card-red.log` 的實際 `ChatDetailView` OCR 重現缺少 Resume／Stay paused 按鈕（1 test／1 semantic issue）。`focused-v2`／`focused-v3` 的新 fixture 沒有預先載入 canonical metadata、`focused-v4` 的 Keep／Never ask fixture 錯誤期待已啟用任務重新排程，各日誌保留而不當成新的產品紅燈。修正 fixture 後最後 `spend-guard-chat-card-focused-final.log` exit 0：126 tests／6 suites（核心 48／2、Automations 9／1、App 69／3），包含五種回答、十一種身分失效、同名不同 owner、重開、失敗重試、最終 lease 撤銷與 phase fence。七語×明暗×兩階段共 28 個 280-point native 卡片 render 通過實際按鈕 bounds／無重疊斷言，逐張檢視換行與內容，另有 640×900 完整聊天 OCR／PNG；這不是 live 點擊或 VoiceOver 驗收。

最後完整串行 `spend-guard-chat-card-full.log` exit 0：135 XCTest＋1,805 Swift Testing（220 suites；核心 941／107、App 630／83）；兩項 opt-in live Codex 測試略過，不當作 live 驗收。七語各 1,789 keys／0 missing。`spend-guard-chat-card-native.log` BUILD SUCCEEDED；`spend-guard-chat-card-package.log` 四個執行檔、deep strict 簽章及 app／XPC entitlements 通過，隔離產物 `.build/validation/SpendChatCardPackage/Filicon.app` 為 Debug／離線 gate，不是 release／公證，沒有執行列印的 launch smoke。日誌及 PNG 僅保留在忽略的 `.build/validation/`。

本節只取代「只有自動化工作區入口」；這仍是 live native projection，不是永久 transcript widget entries、搜尋／歷史中的多 entry ID 或回答確認，host reminder 尚待接線。group read state、legacy unbound fallback／完整帳號遷移、雲端 session、真人 UI／VoiceOver、live／release 及全 48 分類仍各自保留，整體 partial 不上調。lease 只 fence 同 repository，不宣稱獨立 repository／process 的 live fence、跨聊天 DB／automation store 原子交易或 arbitrary snapshot CAS。未 push、啟動或重啟使用者 App／Xcode、改真實帳號／群組／聊天資料。

## 活動提醒改讀 canonical 單獨聊天狀態（2026-10-03）

再次核對 reference `a9f633e09d49a85829b8236331b9e21f7e612634`：`automation-spend-guard-runtime.ts` 的 `evaluate` 直接讀 `session.db.getUnreadState()`，並以該 `lastViewedAt` 計算現存 definitions 的 retained runs；pause transition 亦重新評估。native 的 trusted host 現在為非 reviewed-group routine 解析目前 account／exact agent 的唯一 canonical bound direct chat，包含未載入側欄與 hidden histories。count 與 view time 不再由 pending wakes 或 routine 建立時間取代；有 canonical source 時不把 wakes 加進聊天 count。沒有 canonical bound chat 的明確 legacy／text-only host 才保留舊 fallback，歧義／缺失或損壞 read row 不 fallback、不按名稱或 prompt 猜 owner。

repository-owned live observation 跟隨同一 repository 的 content／read-state 成功提交更新，不把 reconcile 時的一次 snapshot 當成之後的真實 count。它以原 owner／conversation／hidden 狀態註冊，重綁、歧義、hide／delete 與 close 後不復活；同一 owner 重用 projection，weak registry 不因重新整理保留無用觀測。SQL transaction 先解析各 observation 下一值，COMMIT 成功後才發布；owner 不變的 activity／read 保存錯誤保留全部舊 projection。owner 變更的保存嘗試會保守先撤銷舊 observation，即使保存失敗也不復活。guard 同步決策與自己 store 的保存持有 read-publication fence；source 不是 Codable definition／model tool input，也不是新的檔案／工具／記憶 grant。原始 account generation／可撤銷 lifetime 仍限制批次；已審核 group 的豁免與人工停用不變。

activity 卡片的明確「標示為已讀」也會更新其 exact canonical chat，而非只改 automation timestamp；聊天 read／unread／view 不回答卡片、不自動恢復任務、不清除 pause ownership／snooze／opt-out。canonical reconcile 故障顯示錯誤並保留已有卡片，未發布猜測的新 activity。重啟後重新從 DB 解析 count／view，既有未回答 card ID 保留。

有效紅燈 `spend-guard-canonical-unread-red-valid.log` 重現 15 則 canonical 未讀但沒有 wakes 時，native count、view time 與 nudge 決策三項差異。`spend-guard-canonical-unread-red.log` 的 Array／Set 型別及 `spend-guard-canonical-unread-focused-v4.log` 的 fixture 修改唯讀 ID 編譯失敗保留，與產品語意紅燈分開。最後聚焦 `spend-guard-canonical-unread-focused-final.log` exit 0：172 tests／24 suites（核心 96／15、App 65／7、Automations 9／1、Agents 2／1）。新增 11 個測試方法，包括四種 queued batch、兩種 invalid source、兩種 owner lifetime、四種 observation revocation，以及 rollback、manual unread、重開、explicit activity read、15 wakes／20 runs 不能覆蓋 canonical read marker；固定日期、隔離 stores 與受控 gate 不用真實模型或服務。

最後 source 的完整串行 `spend-guard-canonical-unread-full.log` exit 0：135 XCTest＋1,795 Swift Testing（220 suites；核心 939／107、App 622／83），兩項 opt-in live Codex 測試略過，不冒充外部服務驗收。七語各 1,789 keys／0 missing；沒有新增 UI layout 或文字，完整套件的既有 render 斷言通過，不新增真人視覺／VoiceOver 驗收。

`spend-guard-canonical-unread-native.log` BUILD SUCCEEDED；`spend-guard-canonical-unread-package.log` 四個執行檔、deep strict 簽章及 app／XPC entitlements 通過。隔離產物 `.build/validation/SpendCanonicalUnreadPackage/Filicon.app` 為 Debug／離線 gate，不是 release／公證；未執行列印的 launch smoke。日誌及產物僅保留在忽略的 `.build/validation/`。

本節只取代下面歷史「guard canonical count 未接線」的 bound direct-chat 部分。group read state、聊天 widget／host reminder、legacy unbound fallback、真人 UI／VoiceOver、雲端 session、完整 core 帳號資料遷移、live／release 與全 48 分類仍各自保留，整體 partial 不上調。observation 僅 fence 同一 repository，不宣稱跨獨立 repository／process 的 live fence、跨聊天 DB／automation store 原子交易或任意 snapshot 的跨 process CAS；未 push、啟動或重啟使用者 App／Xcode、改真實帳號／群組／聊天資料。

## 單獨聊天的 canonical 未讀畫面接線（2026-10-03）

接續 `d1ced91` storage foundation：主工作區 focused／active／可見的當前單獨聊天會更新 canonical read state，不要求一定有 routine 或 agent binding；有 binding 時仍限當前帳號、未封存的 exact owner。manual unread 不因取得焦點或新訊息而清除，右鍵提供「標示為已讀／未讀」；人類明確點選側欄開啟聊天則走 read，對齊 reference `activateSession` 的 activation 與單純 focus 差別，不把任何程式呼叫 `selectRoute` 當成這份人工證據。側欄從 canonical count 顯示未讀數（大於 99 顯示 `99+`，可存取標籤仍保留完整數字）。七語提供動作與標籤；分頁載入、workspace reload 與訊息保存後重新查詢狀態，不按每個文字 delta 清除手動旗標。

原始 native action 在排入 Task 前同步捕捉 account／generation／exact binding／可撤銷 lifetime；換帳號再回來、換綁定再換回來、移除／封存、舊 action replay 與較新的 action 可使其失效。automatic view 另限原 window／route／selection／epoch／最新訊息 ID 及 delivery status；新訊息到達同步撤銷舊 bound activity receipt，不等待下一次 SwiftUI render。讀取 projection 在同筆 SQLite transaction 重驗 binding，refresh epoch 避免舊 reload 覆蓋新手動操作。失敗不發布假零值、不把缺失 state 當已讀；查看或手動 read／unread 不回答、清除或恢復 spend guard 卡片／任務／權限。已手動未讀的聊天不再因 focus 更新 automation 的 viewed time。

有效紅燈 `conversation-unread-ui-red.log` 重現 canonical count 未清除及 manual unread 誤更新 guard，共 3 issues；`conversation-unread-ui-arrival-race-red.log` 重現已解析的 bound receipt 在新訊息未 render 時仍清除未讀並更新 guard，共 3 issues；`conversation-unread-ui-human-action-race-red.log` 重現 focus 回呼撤銷排隊中的人類 read／unread，兩種情境共 7 issues。修正後 automatic view 不覆蓋待提交的人工動作。`conversation-unread-ui-focused-final-v2.log` 的單一失敗另屬 fixture 未註冊假 provider，造成不可用提示覆蓋聊天而正確拒絕 bound viewed time；只補 fixture 的離線模型目錄，不放寬 error-cover gate，不當成新的產品語意紅燈。

最後聚焦 `conversation-unread-ui-focused-final-v3.log` exit 0：173 tests／24 suites（核心 69／15、App 102／8、Agents 2／1），涵蓋無 routine／unbound、explicit activation、手動旗標持久化、原始帳號／binding／arrival witness、replay、較新 action 與保存失敗。最後完整串行 `conversation-unread-ui-full.log` exit 0：135 XCTest＋1,784 Swift Testing（220 suites；核心 935／107、App 615／83）；兩項 opt-in live Codex 測試略過，不當成 live 驗收。七語各 1,789 keys／0 missing；七語×明暗共 14 個 224-point 窄版 render 通過 bounds／OCR 斷言，並逐張檢視徽章、spinner 與長標題／預覽截斷，沒有重疊；這不是真人點擊或 VoiceOver 驗收。

`conversation-unread-ui-native.log` BUILD SUCCEEDED；`conversation-unread-ui-package.log` 四個執行檔、deep strict 簽章及 app／XPC entitlements 通過。隔離產物 `.build/validation/SpendUnreadUIPackage/Filicon.app` 為 Debug／離線 gate，不是 release／公證；未執行其 launch smoke。日誌與 PNG 僅保留於忽略的 `.build/validation/`。本批使用受控 AppModel 與離屏 render，不啟動或重啟使用者 App／Xcode、不改真實群組或聊天。

本節只取代下面歷史「manual／automatic direct-chat UI 尚未接線」的部分。guard canonical unread counter、group read state、聊天 widget／host reminder、真人 UI／VoiceOver、雲端 session、完整 core 帳號資料遷移、live／release 及全 48 分類仍保留。unbound chats 的舊 core 資料仍不宣稱完整帳號隔離；聊天與 automation viewed time 是兩個 store，不宣稱跨 store 原子交易或任意 snapshot 的跨 process CAS。整體 partial 不上調，未 push。

## 聊天資料庫未讀／手動未讀基礎（2026-10-03）

reference `a9f633e09d49a85829b8236331b9e21f7e612634` 的 `source/host/extensions/session/agent-db.ts` 保存 `lastActivityAt`／`lastViewedAt`／`isManuallyUnread`／`unreadCount`，`source/host/extensions/transcript/session-runtime.ts` 對 message／send-message／user-attachment 記錄活動，排除 `fromAgent` 的 incoming peer；`automation-spend-guard-runtime.ts` 使用這份 DB 狀態而非結果 wake 數。本批先補 native canonical storage，並未完成後兩者的 UI／guard 接線。

SQLite schema 17 加入每單獨聊天的 read state 及 message-ID activity receipts，與訊息保存同筆交易。read state 不放進 `Conversation` JSON／舊畫面快照；串流成功只計一次，編輯／反應／刪除後還原不重算，receipts 只隨整個聊天刪除。純工具／系統／未完成／失敗／incoming peer 不計；native 綁定且屬於該聊天的空正文 secret-request 卡片算已發表活動，不存憑證值。較舊／相同活動時間不倒退或重計，批次新發表的多訊息可一次計數，溢位飽和。

自動 viewed 可保留 manual unread，explicit read 清除旗標且時間不倒退；讀寫需 exact canonical binding（包括明確 unbound），最後同步 host commit guard 可取消，SQLite transaction 內重驗 binding。重綁 account／agent 會重設狀態並 seed 舊 ID，不把舊 owner 的未讀帶給新 owner。兩個 repository 實例的 read time 只前進，舊 content save 不覆蓋 read marker；這不代表 arbitrary snapshot 的跨 process CAS、完整 core 帳號隔離或 UI 生命周期已驗收。寫入 API 回傳 SQLite 已落盤的日期精度值。

schema 16 遷移／受信任舊 JSON import seed 歷史已發表 ID，不把整批聊天算成新未讀；尚未發表的串流 draft 在匯入後完成仍可成為新 arrival。普通 content save／read action 遇到缺失或損壞 read row 明確失敗，不自行補零。recovery 保存原始資料庫／WAL 隔離證據與報告；valid 手動未讀及已刪除／被拒絕訊息的 receipts 可保留，無法恢復的 read state 保守標成需注意，不宣稱人類讀過。損壞 receipt 若連對應歷史訊息也不存在，不能捏造其已計數 ID。

有效紅燈：`conversation-unread-storage-red-valid.log` 的未接線計數／重綁／回滾共 10 issues；`conversation-unread-recovery-red.log` 的缺失 row／空正文 secret 卡片／匯入未完成 draft 共 7 issues；`conversation-unread-storage-focused-final-v2.log` 重現兩 repository 的回傳日期與 SQL 精度不一致一項差異。`conversation-unread-storage-red.log` 及 `conversation-unread-storage-focused-unlocked.log` 是 fixture 的 await autoclosure／可變值 async-let 編譯錯誤，不當成產品紅燈。第一次擴大聚焦 `conversation-unread-storage-focused-final.log` 的既有 agents／policy／workflow 讀取 EPERM 與一項 mailbox cancellation 保留；不把 cancellation 本身當成鎖定證明，也不降低 `.completeFileProtectionUnlessOpen`。解鎖後最後 `conversation-unread-storage-focused-final-v3.log` exit 0：88 tests／23 suites，18 個新增測試涵蓋持久化／恢復／部分歷史／exact owner／原子回滾／多實例，其中損壞 row 另有兩種參數情境。

最後完整串行 gate `conversation-unread-storage-full.log` exit 0：135 XCTest＋1,771 Swift Testing（220 suites；核心 935／107、App 602／83），兩項 opt-in live Codex 測試略過，不當成 live 服務驗收。`conversation-unread-storage-native.log` BUILD SUCCEEDED；`conversation-unread-storage-package.log` 四個執行檔、deep strict 簽章及 app／XPC entitlements 通過，七語各 1,787 keys／0 missing。隔離產物 `.build/validation/SpendUnreadStoragePackage/Filicon.app` 為 Debug／離線 gate，不是 release／公證；本批未改 UI layout，完整套件中的既有 render 斷言通過，沒有新增真人視覺／互動驗收。日誌與產物只保留於忽略的 `.build/validation/`。

本批是 storage foundation，不是聊天未讀整套完成。既有 visible-chat 路徑仍只接 automation 查看時間，manual read／unread UI、guard canonical unread counter、group chat read state、聊天 widget／host reminder 均尚未接；真人點擊／VoiceOver、雲端 session、完整 persisted account migration、live／release 與全 48 分類仍需各自驗收，整體 partial 不上調。沒有 push、啟動或重啟使用者 App／Xcode 或改真實帳號／群組／聊天。

## 綁定單獨聊天的可見活動時間（2026-10-03）

reference `a9f633e09d49a85829b8236331b9e21f7e612634` 的 `source/host/extensions/transcript/session-runtime.ts` 將 focused active session 的活動、取得焦點與啟用聊天接到 `markSessionViewed`；`source/host/extensions/session/agent-db.ts` 的查看與回答 spend guard 是兩條不同流程。Filicon 本批接上主工作區的真實 active／key／visible／非最小化／occlusion 狀態，設定視窗取得焦點不當成聊天已讀。首次 window attach、選取聊天、最新訊息 ID／delivery status 變化及 account generation 均重新解析；不按每個串流文字 delta 更新。

只接受目前 route＋selection、已載入最新訊息、未被 onboarding／feedback／強制更新／entitlement／工具核准／error 覆蓋、當前帳號未封存 owner 且有排程的明確 binding。canonical lookup 涵蓋未分頁／hidden histories，歧義不猜名稱；await 前註冊原始 generation／lifetime，取得 lease 後再核對 canonical profile 與畫面身分。route、selection、失焦、切帳號、封存、移除畫面或 binding 變化撤銷工作；即使工作尚未開始，換綁定再換回來也不能復活舊 epoch。新 receipt 不被晚到舊 receipt 的清理取消。最終同步提交以 lifetime＋binding lease 保護，lease 只保護同一 repository 的 mutation，不宣稱跨 repository／process 原子 CAS。

viewedAt 在畫面事件時捕捉；service 只接受比既有時間新的值，較舊／相同 callback 不倒退或重新計入舊 fires。原子保存失敗或 host commit 被拒絕不發布記憶中狀態。只更新該 owner，不回答或清除未回答卡片、snooze／opt-out／pause ownership，不恢復排程、不修改 definition／revision／工具核准。這是查看時間接線，不是人類批准無人值守執行。

有效紅燈保留於 `spend-guard-chat-view-monotonic-red.log`（舊回呼使查看時間／執行計數倒退）及 `spend-guard-chat-view-queued-rebind-red.log`（排隊前換綁定與換回原 owner 共兩種舊工作誤接受）；最初 `spend-guard-chat-view-focused.log` 是兩處 fixture upsert 缺少參數的編譯錯誤，不當成產品缺陷證據。最後聚焦 `spend-guard-chat-view-focused-post-rebind.log` exit 0：43 tests／3 suites，包含 service 時間順序／提交拒絕及 App 的 owner 隔離、replay、八種晚到取消、七種 lookup／queued 拒絕、新 receipt 仍可完成與 durable 重開。UI 焦點由受控 AppModel fixture 驗證，沒有啟動或操作使用者 App。

排隊換綁定修正後重新跑最後 source：`spend-guard-chat-view-full-post-rebind.log` exit 0，135 XCTest＋1,753 Swift Testing（219 suites；核心 917／106、App 602／83，兩項 opt-in live Codex 測試略過）；先前 full／native 日誌亦保留，但不替代最後 gate。七語各 1,787 keys／0 missing；七語×明暗×nudge／paused 共 28 個窄版 render 斷言通過，逐語檢視既有卡片換行／無重疊，這批沒有新增卡片 layout 或文字。`spend-guard-chat-view-native-post-rebind.log` BUILD SUCCEEDED；`spend-guard-chat-view-package.log` 四個執行檔、deep strict 簽章及 app／XPC entitlements 通過。隔離產物 `.build/validation/SpendGuardChatViewPackage/Filicon.app` 為 Debug／離線 gate，不是 release／公證或 live 焦點驗收；日誌與 PNG 只保留在忽略的 `.build/validation/`。

真正 transcript unread／manual-unread 仍未完成：reference `automation-spend-guard-runtime.ts` 讀取聊天 DB 的 `getUnreadState()`；native 仍由 pending result wakes 與 retained runs 近似計數。沒有新增每聊天 unread DB、手動未讀旗標、聊天 widget／host reminder；未綁定聊天不靠名稱推斷 owner，仍保留明確已讀入口。真人焦點／VoiceOver、雲端 metadata／session、完整 persisted account migration、live／release 及全 48 分類仍待各自驗收，整體 partial 不上調。下方較早「對話查看未接線」由本節局部取代，其他歷史 gate 不作最後 source 的證明。未 push、未重啟使用者 App／Xcode、未改真實帳號／群組／聊天資料。

## 經審核群組排程的活動保護豁免（2026-10-03）

本批補上下一節仍保留的群組差異：reference `automation-run-path.ts` 只對 `!isGroup && backgroundTrigger` 套用 guard。Filicon 現在於定時／事件批次及 scheduler 檢查前，由 trusted executor 解析 canonical human group binding、account、完整任務 digest、群組／成員及 direct binding 衝突；只對仍有效的已審核 group session 豁免。分類不進入 Codable definition、匯入或模型工具參數，模型文字／事件 `group`／`spend_guard_exempt` 提示不能指定豁免，text-only executor 也不能冒充 session executor。

同一 owner 的單人排程仍保護，已審核群組排程不因其逾期提醒、owner pause epoch 或卡片回答而被停用；真正人工停用及 definition revision 檢查不放寬。批次捕捉 group binding ID 及 host lifetime，帳號切換、封存與 routine／consent 撤銷同步撤銷舊分類。executor 必須再次匹配原 binding ID；失去或換了 binding 不可轉投其他 group／direct／plain 路徑。舊版已被 guard 暫停的群組不自動重啟，仍由人類回覆恢復；不是重新授予工具或背景記憶權限。

group runs 不計入單人 fires／pending wakes。新結果保存 optional `automationID` 關聯，歷史裁至最近 20 次仍不把群組結果誤算成單人未讀；重啟中斷結果亦保留關聯。舊 wake 缺少關聯時只利用仍保留的真實 run 解析；若兩者都沒有且 owner 同時有單人排程，保留保守計數、不捏造來源。這仍不是 reference transcript DB unread，未知舊資料與聊天查看／widget 接線仍保留驗收差異。

有效紅燈 `spend-guard-group-exemption-red.log` exit 1：實際 App 已審核群組因過期提醒被停用、沒有 schedule run，共兩項語意失敗。修正後聚焦 `spend-guard-group-exemption-focused-final.log` exit 0：177 tests／12 suites；涵蓋同 owner 混合排程、40 個 group wakes／20 筆 retained history、舊事件分類撤銷、真人綁定的六種失效情境及真實 group runner／run UUID／grant 保持。最終 source 另加 text-only 分類拒絕及七語明示豁免說明，最後完整串行 `spend-guard-group-exemption-full.log` exit 0：135 XCTest＋1,747 Swift Testing（219 suites，核心 915／106、App 598／83，兩項 opt-in live Codex 測試略過）。既有 CoreData NSXPC 診斷不是測試失敗，也不冒充 live 服務驗收。

最後 source 的七語各 1,787 keys／0 missing；七語×明暗×nudge／paused 共 28 個窄版原生 render 通過並逐語檢視 group 豁免說明、長名稱及按鈕換行／無重疊。`spend-guard-group-exemption-native.log` BUILD SUCCEEDED；`spend-guard-group-exemption-package.log` 四個執行檔、deep strict 簽章及 app／XPC entitlements 通過。隔離產物為 `.build/validation/SpendGuardGroupPackage/Filicon.app`；這是 Debug／離線 fixtures，不是 release／公證或啟動使用者 App。日誌與 PNG 只保留於忽略的 `.build/validation/`。

這只補本機已審核 group routine 分支，不宣稱雲端 group session／metadata、真實 transcript unread／對話查看、聊天 widget／host reminder、完整帳號資料遷移、真人 UI／VoiceOver、live 平台、release 或全 48 分類已驗收。既有 AGENT-01／02／04、AUTO-03 整體仍 partial；未 push、未重啟使用者 App／Xcode、未改真實帳號／群組／聊天資料。

## 擁有者隔離的自動化活動提醒與安全恢復（2026-10-03）

reference `a9f633e09d49a85829b8236331b9e21f7e612634` 的 `source/host/extensions/transcript/automation-spend-guard-runtime.ts` 與 `sand-automation-spend-guard.ts` 已核對：狀態、提醒、暫停及 opt-out 限各 session／agent；閒置三天且未讀至少 15 或執行至少 20 次才提醒，三天未答才暫停。Keep／Resume 只恢復 guard 暫停的定義並延後下一次檢查 30 天；Never ask 亦恢復 guard 暫停項目，但只關閉此擁有者的活動檢查；不補跑錯過的定時或事件，不授予新工具權限。查看對話不是回答提醒，也不隱式解除暫停。此為活動保護，不是精確金額預算。

Filicon 舊全域狀態已改為 schema 2 的 per-agent 狀態，schema 1 遷移只將已存在的定義、保留的 started runs 及 pending wakes 歸回各擁有者；舊 pause IDs 取該擁有者交集、提醒重新發卡，後來新增的代理人不繼承舊 opt-out。不支援的 schema／損壞的新版必須拒絕且不覆寫原檔。活動 counters 依目前保留資料計算，刪除定義及讀取後不再計入；不把晚到完成當成新的 started run。定時、事件及 scheduler 均在 admission 前檢查已逾期提醒；手動執行豁免。提醒回答、查看、暫停及恢復先計算完整候選再原子寫入，計算／磁碟失敗不部分發布、關卡或啟用。

App 卡片綁定確切 owner／persisted card ID／account／generation；舊卡、錯 owner、重播、帳號離開再回到原帳號與封存拒絕。切帳號及封存同步取消 mutation lifetime，再由 service 最後同步提交 fence 核對；舊回呼不重新發布新帳號投影。打開共用「自動化」頁不再把所有代理人當成已讀；各排程內的「標示為已讀」限該 owner，仍保留未回答提醒與 pause ownership。

自動 guard 暫停／恢復是 admission 狀態，不是任務定義修改，現在保留 definition revision，不能使原本已審核的 direct／group grant 無故失效。owner dispatch epoch 另行封閉暫停前已擷取但未 admission 的事件／定時 batch；恢復後舊事件及 coalesced 後續批次不能補跑，其他 owner 不受影響，寫入失敗也不提前推進 epoch。已 admission 的執行不在本批中取消，也不回滾完成效果；真正人工定義修改仍須重新審核。

有效紅燈包含 `spend-guard-parity-red.log` 的 8 個語意問題、`spend-guard-account-cycle-red.log` 的 2 個 stale-generation 問題、`spend-guard-binding-red-valid.log` 的 24 個 direct／group 授權與 shared runner 問題，以及 `spend-guard-dispatch-red.log` 的 4 個舊事件重啟問題。編譯、未完成的 headless event harness 與不透明 render 修正日誌另保留，不當作產品缺陷的紅燈證據。最後聚焦 `spend-guard-focused-final-7.log` exit 0：156 tests／11 suites（核心 113／7、App 43／4），實際 App 驗證 Keep／Resume／Never ask 後兩種既有對話仍走經審核 runner、真實 run UUID 及 durable grant 不變。

七語各 1,787 keys／0 missing，七語×明暗×nudge／paused 共 28 個窄版原生 render 通過並逐語檢視；長名稱、原生按鈕實際 frame／無重疊及水平不足時垂直排列均有斷言。修正法／西／日／韓語原有 Keep／Pause／Never ask／Resume／Stay paused 語意誤譯，另有七語逐項文字斷言。沒有以 headless AX 空集合宣稱 VoiceOver 或真人點擊已驗收。

第一次 `spend-guard-full.log` 未明確指定 `--no-parallel` 並與重型原生建置重疊，出現既有期限／UI 核准等待失敗；保留日誌，不歸咎已解鎖的檔案保護，也不略過失敗測試。最後單獨串行 `spend-guard-full-final.log` exit 0：135 XCTest＋1,741 Swift Testing（219 suites；核心 911／106、App 596／83），包含先前失敗的期限與圖庫案例；兩項 opt-in live Codex 測試略過。最新 `spend-guard-native-final.log` BUILD SUCCEEDED；`spend-guard-package.log` 四個執行檔、deep strict 簽章及 app／XPC entitlements 通過。這是隔離 Debug／離線 fixture gate，不是 release／公證或 live 驗收；日誌及 PNG 位於 `.build/validation/`，不提交產物。

尚未閉合的 reference 差異：`automation-run-path.ts` 明確以 `!isGroup && backgroundTrigger` 套用 guard，群組 session 豁免；本批 native per-agent 保守規則仍涵蓋經審核 group-bound routines。pending result wakes＋明確 owner 已讀不等同原版 transcript DB unread／lastViewedAt；本機卡片位於自動化工作區，未接原版聊天 widget／host reminder，單 card ID 也非原版多 widget entry ID。account generation fence 不代表已新增完整 persisted per-account core migration。上述均保留，不能以本批恢復測試、七語 render 或回歸綠燈關閉 AGENT-01／02／04、AUTO-03 或全 48 分類驗收。未 push、未重啟使用者 App／Xcode、未改真實帳號／群組／聊天資料。

## 回合用量歸屬與原版費用契約核對（2026-10-03）

本批修正一般直接對話收尾的實際競態：原先於收尾讀取目前 conversation provider，並於非同步 settings 保存時讀取目前 account；已接收的用量可能因此歸到後來選取的帳號／供應商。現在沿用推論 admission 捕捉的 account＋provider，只更新已持久化的 `usageByAccount` 投影，不把舊 settings snapshot 蓋回畫面偏好。成功與收到 usage 後 transport 失敗均保留原始歸屬；不代表刪除／所有取消分支或群組／peer 用量已完整彙整。

隔離測試走實際 App `send`／provider stream／收尾／SettingsStore 保存，使用受控 gate 確認先收到 usage，再變更 account、provider 或兩者，成功／失敗共六種情境。`usage-attribution-red-canonical.log` exit 1 有 16 個真實歸屬斷言失敗；先前 fixture 未準備好與 private setter 編譯失敗的日誌另保留，不當作缺陷重現證據。修正後最後 `usage-attribution-focused-final.log` exit 0：33 tests／3 suites，涵蓋 routine／workflow direct session 回歸及六種歸屬情境；並驗證獨立、尚未落盤的 theme 不被 usage 寫入覆蓋。

reference `a9f633e09d49a85829b8236331b9e21f7e612634` 的來源界線：

- `source/host/automations/automation.ts` 的 `AutomationRun` 與 `source/host/extensions/transcript/automation-run-path.ts` 的 `finishAutomationRun` 只記 run 身分、時間、狀態及 detail／event，未見每次 routine 的 token／price／cost 欄位或全群組／peer 成本彙整。
- `source/host/runner/turn-usage.ts` 有獨立 turn token 契約；`source/host/extensions/transcript/run-lifecycle.ts/reportTurnUsage` 依真正 session ID、request IDs 與 source 向 telemetry 回報。這證明回合用量設計，不證明每次排程已產生完整帳單。
- `source/host/extensions/transcript/sand-automation-spend-guard.ts` 依閒置三天、未讀至少 15 或執行至少 20 次提醒，再依未回覆時間暫停；不是精確金額預算。`source/shared/usage.ts` 的 weekly／on-demand 帳號投影來自外部服務契約，不是本機 per-routine 算價器。

因此以下歷史段落的「完整成本彙整尚缺」保留為 Filicon 的已知統計限制／驗收邊界，不逕列為 reconstructed 原版已確認卻尚未補齊的使用者功能。provider `costMicros` 與隔離 fixture 數值不是核對過的帳單；automation 的未知成本仍保留 nil，不補零或虛構價格。live account／billing、群組／peer 完整統計及所有取消／刪除路徑仍需各自驗收。

最後完整串行 `usage-attribution-full.log` exit 0：135 XCTest＋1,715 Swift Testing（217 suites；核心 893／105、App 588／82），兩項 opt-in live Codex 測試略過；既有 CoreData NSXPC 診斷不是測試失敗。`usage-attribution-native.log` BUILD SUCCEEDED；`usage-attribution-package.log` 四個執行檔、deep strict 簽章及 app／XPC entitlements 通過。七語各 1,782 keys／0 missing。這是隔離 Debug／離線 fixture 驗證，不是 release／公證或 live 帳單驗收；本機日誌不提交，未 push、未重啟使用者 App／Xcode、未改真實帳號／群組／聊天。

## Workflow 既有對話接線與無損編輯（2026-10-03）

經人類審核的 workflow prompt steps 已接入既有 bound direct conversation 的 shared runner。入口為「自動化 → 工作流程 → 展開流程 → 審核工作流程對話」；審核涵蓋整份定義及已解析的引用，不借用 routine grant，也不把 workflow 偽裝成已保存的 automation。manual／scheduled／verified event／replay 均保留真正 runtime run ID。背景 saved facts 另行 opt-in，peer 不繼承；工具仍需原有核准，typed action steps 仍全部拒絕。問題卡片使用 `waitingForReply` 停止後續步驟，人類回覆不自動恢復整條 pipeline。這是經隔離 App fixtures 驗證的本機接線，不是 live 外部服務或整體 parity 完成證據。

`workflow-review-race-focused.log` exit 0：65 tests／9 suites（核心 24／3、App 39／5、step context 2／1）。實際 App 路徑驗證指定歷史、memory off/on、無假真人訊息、private assistant 不發表、持久 SendMessage／peer／question、雙層本機寫入核准、四條 dispatch、真實 run UUID、忙碌／silence／provider 降級拒絕、六類晚到取消及跨帳號 grant 不能取代／撤銷。reference 變更撤銷整條多步驟流程；批准的模型 workflow 刪除亦取消依賴它的 runtime，保留取消歷史而不回滾已完成效果。

編輯器不再 flatten 多個 prompt 或丟失 action／source／停用狀態；保留完整原始定義、順序與建立時間，逐步新增／移動／移除並執行完整 bounds validation。固定底部使用 macOS 原生按鈕，Return／Esc 與 saving／invalid 狀態皆有實際行為斷言；捲動至底部仍可保存／取消。七語×明暗的審核及編輯器各 28 張頂部／底部 render 通過，並逐語視覺檢查；fixture 正文／action 名稱不是 UI 翻譯。修正繁中／簡中／法文誤譯的 `@every` 語法並補七語語意斷言。七語各 1,782 keys／0 missing。

歷史紅燈保留：`workflow-final-full.log` exit 1，既有刪除測試仍預期 captured run 成功，與本批取消政策衝突，已改為斷言取消、無晚到 outputs 及 durable cancelled history。該回歸亦重現一次 visible conversation identity 在 admission await 期間被 queued canonical snapshot 覆蓋，舊審核竟獲准；workflow／routine save 現在第一個 await 前即拒絕已不相符的投影，並於 await 後再驗 canonical／projection。新增受控 queued-restore 案例，未略過失敗。另一批大量 agents 讀取失敗伴隨 `IOConsoleLocked = Yes`／Cocoa 257／EPERM；未降低 `.completeFileProtectionUnlessOpen`，不將其他語意失敗一律歸為鎖定。解鎖後最後完整串行 `workflow-review-race-full.log` exit 0：135 XCTest＋1,714 Swift Testing（217 suites；核心 893／105、App 587／82），上述刪除、過期審核、圖片圖庫及 MCP 多帳號測試均通過；兩項 opt-in live Codex 測試略過，不冒充 live 驗收。

`workflow-review-race-native.log` BUILD SUCCEEDED，`workflow-review-race-package.log` 四個執行檔、deep strict 簽章及 app／XPC entitlements 通過；這是隔離 Debug 驗證，不是 release／公證。日誌與 PNG 位於 `.build/validation/`，不提交產物。本批未 push，未啟動或重啟使用者 App／Xcode、未改真實帳號／群組／聊天。

剩餘邊界：typed action handlers／逐 payload 人類權限、原版遠端 background session／cloud group metadata、完整成本彙整、外部平台與全部分類獨立驗收仍保留。Filicon 的多步驟／action enum 是 native 擴充，不是 reconstructed 原版已存在同名模型的證據；無損編輯通過不代表這些 action 已可執行，也不把 native 擴充逕列為已確認原版功能缺口。以下有日期的 routine／text-only 段落保留當批歷史狀態，由本節的 workflow 接線取代其「workflow 全為 text-only」描述。

2026-10-03 一般代理人排程接線增量：routine 現可經人類審核綁定至既有單獨聊天，走真正 shared runner、持久 publication／問題／委派及原有工具核准，使用 service 的實際 run ID。暫時 wake 不偽造人類訊息，舊附件不自動送往 provider；saved facts 另有預設關閉的獨立同意。過期身分、忙碌／問題等待、撤銷與晚到寫入均拒絕，普通／群組 grant 不可默默互換。以下「經審核 routine 的既有單獨聊天」記錄本批證據；未綁定 routine／workflow prompt 仍是 text-only，workflow action／完整費用彙整／外部平台／全 48 分類仍須補齊或驗收。

本批最後串行 gate `routine-direct-session-full-post-translation.log` exit 0：135 XCTest＋1,682 Swift Testing（210 suites，核心 887／103、App 563／78；兩項 opt-in live Codex 測試略過）。原生建置／封裝簽章、七語各 1,754 keys／0 missing 與 14 個明暗 render 通過；最後日文／韓文既有 Conversation 誤譯修正亦由此 gate 覆蓋。不以隔離測試取代 live 外部服務驗收。

2026-10-03 排程群組接線增量（前一批）：人類可將既有 routine 明確綁定至既有群組；手動、定時與已驗證事件使用同一個真正群組 runner／持久對話，不再只是獨立 persona＋prompt 回應。背景已保存記憶另有預設關閉的獨立同意，不能借用原本 direct／group／mailbox 同意。下方「經審核 routine 的既有群組 session」記錄當批範圍及證據；一般代理人本機分支由上方新批次補上。舊段落的「automation 全為 text-only」是此前狀態，未綁定 routine 與 workflow prompt 仍維持 text-only；完整 workflow、外部平台與全 48 分類仍須補齊／驗收。

前一批群組最終串行回歸 exit 0：135 XCTest＋1,660 Swift Testing（核心 882／101 suites、App 546／76 suites；兩項 opt-in live Codex 測試略過）。原生建置、四個執行檔的封裝／deep strict 簽章及 entitlements、七語各 1,740 keys／0 missing 通過。既有 CoreData NSXPC 診斷不視為測試失敗，也不冒充 live 外部服務驗收。

2026-10-03 共用 runner 增量：工具批次、互動 callback 及 plain coordinator 已接上嚴格 provider-response 完成判定，Gemini 保留真正失敗原因；124 項聚焦回歸／9 suites、完整串行回歸 exit 0：135 XCTest＋1,640 Swift Testing（兩項 opt-in live Codex 測試略過）、原生建置、封裝和七語檢查通過。以下專節保留本批證據與尚未接線的完整背景 session／記憶 audience／外部驗收；不以安全修正關閉整體 partial。

2026-10-03 背景純文字增量：workflow／automation 的結果收集現在要求明確完成，拒絕遺失結尾、截斷、工具事件及晚到錯誤，並有累計 UTF-8 上限；明確空白 stop 和完成後 usage 仍接受。最後聚焦 41 tests／4 suites、完整串行回歸 exit 0：135 XCTest＋1,632 Swift Testing（兩項 opt-in live Codex 測試略過），原生建置／封裝簽章及七語檢查通過。這是既有 text-only 路徑的結果修正，不以此關閉背景 runner、記憶 audience、外部服務或全 48 分類驗收。

2026-10-03 workflow 生命週期增量：帳號切換現在同步撤銷整體 workflow 執行範圍，再取消 runtime 與共用代理人排程器；手動、已驗證事件、定時及重播四條入口均保留原始 dispatch fence。晚到核准／模型結果、同批後續 workflow 與舊 UI reload 不得跨越撤銷，成功歷史及 UI 投影使用同步提交 fence。43 項最終聚焦測試、原生建置／封裝簽章及七語檢查通過；最後完整回歸 exit 0：135 XCTest＋1,622 Swift Testing（兩項 opt-in live Codex 測試略過）。以下專節保留背景執行器與記憶授權的實際差異，不將本批取消修正寫成全背景 runtime 對等。

2026-10-03 最新圖片增量：第七十七／七十八階段補齊十一格式獨立傳檔 MIME、一般 AVIF／ICO／SVG 預覽判定與已驗證圖片快照／有界 PNG 縮圖，原始 CAS bytes 不替換。46 項聚焦測試、77 個新增 canonical App 案例及十四個七語預覽 render 通過。歷史中止／EPERM 日誌保留；受保護探針恢復後，最後全專案串行 gate exit 0：135 XCTest＋1,609 Swift Testing（核心 859／98 suites、App 527／74 suites；兩項 opt-in live Codex 測試略過），原生建置／封裝簽章與七語各 1,724 keys／0 missing 通過。未移除保護、未重啟使用者 App／Xcode。完整格式變體、AV／Quick Look URL 邊界、其他分類及外部驗收仍保留，不能以本批通過宣稱所有 48 分類完成。詳見 [傳檔第七十七／七十八階段](Send-message-files-parity.md)。

2026-10-03 最新 SVG 增量：第七十六階段已接入安全驗證器支援的靜態自包含 SVG，保留原檔並僅將顯示畫面轉為有界 PNG。53 項聚焦測試、56 個七語卡片與全部 436 個 canonical App 案例通過，既有頭像 SVG 回歸未受影響。最後全專案串行 gate exit 0：135 XCTest＋1,593 Swift Testing（核心 853、App 517）；原生建置／封裝簽章、七語各 1,724 keys／0 missing 通過。完整瀏覽器 SVG、真實 HEIF、其他變體、獨立傳檔 MIME 及其他分類驗收仍保留，不將本批靜態子集寫為全部對等。詳見 [傳檔第七十六階段](Send-message-files-parity.md)。

2026-10-03 最新增量：第七十五階段補上真正 AVIF／ICO 的經審核圖庫及共用預覽，保留原始 bytes／完整核准與 strict incoming／SendToAgent 邊界；八格式 viewer、42 個七語卡片與全部 386 個 canonical App 案例通過。最新全專案串行 gate exit 0：135 XCTest＋1,587 Swift Testing（核心 847、App 517）；原生建置／封裝簽章及七語各 1,724 keys／0 missing 通過。SVG、真實 HEIF、未覆蓋變體、獨立傳檔 MIME 與完整 lifecycle／外部驗收仍保留。以下日期段落是歷史進度，不能將當時 AVIF／ICO 尚缺當成目前狀態。詳見 [傳檔第七十五階段](Send-message-files-parity.md)。

2026-10-03 增量：經審核本機圖庫已接入 GIF／APNG／WebP 動畫及 TIFF／BMP／HEIC，原始 CAS bytes 與完整核准不變，strict incoming／SendToAgent 仍限唯一單幀 PNG／JPEG。核心 27、App 12 項聚焦測試（含全部 366 個 canonical publication 案例）通過。完整回歸首輪途中鎖定而中止，保留失敗日誌；受保護探針恢復後，最後完整串行 gate exit 0：135 XCTest＋1,586 Swift Testing（核心 846、App 517），原生建置／封裝簽章及七語各 1,724 keys／0 missing 通過。其他格式、真實 HEIF、獨立傳檔 MIME、快取及完整 lifecycle／外部服務驗收仍保留；原版不索引 text gallery 的別名，因此該 Filicon 限制不是已確認原版功能缺口。詳見 [傳檔第七十四階段](Send-message-files-parity.md)。

2026-10-02 增量：本機獨立傳檔、HTTPS 附件 locator 及文字內 local／HTTPS 混合圖片集已接入 direct、前景／背景群組、mailbox 與 direct peer；有完整核准、配額、重開及撤銷隔離測試。第七十一階段新增 GIF／APNG／WebP 有界內嵌播放；第七十二階段移除經審核圖庫的四張限制與 viewer 前 50 張截斷，新增有界本機縮圖；第七十三階段支援重複來源的獨立位置與說明，並修正直接對話 transcript 副本仍拒絕重複附件的實際缺陷。受保護儲存探針恢復正常後，最新全專案串行測試 exit 0（135 XCTest＋1,577 Swift Testing）；原生建置、封裝簽章／entitlements、七語各 1,723 keys／0 missing 通過。canonical App 路徑的原有 116、增加大量圖片 30、重複圖片 40 案例及 group／mailbox GIF／APNG 保存重開均通過；未移除檔案保護、未重啟 App／Xcode、未修改真實帳號或群組。模型輸入／SendToAgent 四張、本機 5／12 MiB 與工具參數預算不變。下方日期段落是歷史進度，不能以「尚未接線」覆蓋後續實作；最新媒體證據與本機格式、大檔、alias 搜尋、快取、完整 crash／UI lifecycle 等邊界見 [傳檔第六十九至七十三階段](Send-message-files-parity.md)。所有 48 分類仍須逐項驗收，不以本批回歸綠燈宣稱全功能對等。

本檔不取代使用者要求或縮小 parity 範圍。基準 Filicon `a7ca268`、reference `a9f633e09d49a85829b8236331b9e21f7e612634`；工作樹檢查為乾淨。沒有啟動 App、使用外部帳號或重新驗證 release。

## Matrix 不是完成證明

`PARITY.md` 有 48 個 ID；2026-10-05 因確認 `UI-04` 尚缺 reference 的完整 math／diagram runtime 與 viewer，將該歷史 complete 修正為 partial。其後三種有界 diagram viewer、公開 pinned KaTeX、prose／table inline math 已接線（見本文件最上方各節），但 opaque asset bytes、完整 strict Mermaid runtime／語法／精確幾何及必要 runtime 驗收仍保留。矩陣現為 42 個歷史 complete、5 個 partial（UI-04、AGENT-01／02／04、AUTO-03）、1 個 NA（UPD-04）。complete 必須逐項連到當前可達流程、對應測試及必要 runtime 驗收；「final gates passed」本身不能證明全功能對等。近期完整 Swift 測試／原生 build／package verifier 是回歸與封裝證據，不替代外部帳號、權限 UI 或 release 驗收；更早日期段落的 43／4／1 是當時紀錄。

以下保留全部驗收範圍：UI-01…04、CONV-01…04、ATT-01…04、PROV-01…04、MCP-01…04、AGENT-01…04、AUTO-01…04、COMP-01…04、ACCT-01…04、NOTIF-01…04、PERS-01…04、UPD-01…04。尚未逐項重驗者標記為未重驗，不推論缺失，也不視為已完成。

## 自身側欄可見性：基準缺口與實作驗收

以下依提交順序保留歷史進度；最新 App 接線狀態見本節末的「模型入口」。不以中間階段的「尚未接線」當成目前結論，也不以此單一功能取代其餘 48 項驗收。

- reference `runner/tools/sand-state-tool.ts` 的 settings schema／dispatch 接受 optional boolean `hidden_from_sidebar` 與 `notify_on_updates`，只更新提供欄位；`extensions/memory/agent-state.ts/updateSettings` 寫入設定後回報成功，空修改拒絕。
- reference session summary 讀 settings.hiddenFromSidebar 並投影為 isHiddenFromSidebar；工具描述明示隱藏不封存、不停止任務，仍可搜尋與由 Hidden chats 恢復。
- 注意 production composition 的 createAgentState options 未提供這個函式要求的 writeSettings。上述是已確認的 schema／實作／UI 設計，不宣稱該 reconstructed production 工具路徑已跑通。
- Filicon `AgentSettingsChange` 只有通知布林值，`AgentManagementSession` 明確拒絕 hidden_from_sidebar，測試也固定為拒絕；人工 `setConversationHidden` 只改 conversation.hiddenAt，先變更記憶體再 Task persist。模型工具不能直接呼叫此 fire-and-forget setter 並立即回報保存成功。

補齊的驗收要求：

1. Host 依 account＋自身 agent binding 選唯一聊天，不能依標題、任意 conversation ID 或群組發話位置猜測目標；不存在／歧義不得隱藏他人聊天。
2. 明確 before/after 核准，partial fields 保留，通知與可見性不可互相覆寫。若合併修改，成功回報必須反映真正已持久化結果，不以部分保存冒充原子成功。
3. Stop／切帳號／封存／聊天刪除或重新綁定／stale approval 均重驗；失敗不產生不可恢復的 UI 隱藏，不捏造成功。
4. 隱藏不刪歷史、不撤銷工作、不移出群組；搜尋／Hidden chats 可恢復，重開保留。同一 action 的重播不得重複變更。
5. 七語核准與狀態、fixture App 接線測試、儲存失敗／重開及帳號隔離測試、完整回歸和原生封裝驗證；不得操作真實群組或聊天。

### 儲存基礎進度（2026-09-27）

已新增 host-owned `AgentSidebarVisibility`，以 account／agent／conversation 三者精確綁定並保留 revision；舊資料缺少此欄位時預設空陣列。`AgentSettingsChange` 可攜帶此變更，與通知設定在同一次 agents state 原子寫入中提交；失敗一併回滾，快照串流包含已保存的可見性資料。隔離測試涵蓋混合提交、重開、帳號隔離、過期提案、取消及磁碟失敗。

這只是儲存基礎，不列完整功能完成：AgentService 不持有聊天資料庫，不能自行證明 conversation binding 有效；仍需 host 唯一聊天解析、提交前綁定重驗、七語核准、UI 投影及人工隱藏／恢復使用相同來源。模型 schema／執行器仍明確拒絕 `hidden_from_sidebar`，不會提前啟用。

驗證：`AgentSettingsChangeTests` 9 tests 通過、完整 nonparallel Swift tests exit 0、原生 Debug build exit 0、verify-package deep/strict codesign 通過。日誌位於 `.build/validation/sidebar-settings-{focused,full,native}.log`（不提交產物）。沒有啟動 App 或修改真實資料。

### 精確聊天查找（2026-09-27）

`ConversationStore.uniqueBoundConversation` 透過 repository 單次、無 suspension 的 metadata 掃描解析 account＋agent 綁定；不讀訊息、不依標題、不受 UI 分頁或 hiddenAt 過濾影響。不存在回傳 nil，兩個以上相同綁定明確拒絕，空帳號拒絕。測試包含超過 50 筆的未載入頁、隱藏聊天、同名未綁定、外部帳號／另一代理人、重開、重新綁定及刪除後再次查找。

此查找只證明查詢當時唯一，**不是跨 actor 提交鎖**。模型入口仍關閉；host 接線仍須在核准後重新查找並以生命週期 fence 防止查詢與 agents state 提交間的刪除／重新綁定。UI、搜尋索引、人工恢復與權限卡片尚未共用新的可見性來源，不能列為完成。

驗證：`BoundConversationLookupTests` 通過、完整 nonparallel Swift tests exit 0、原生 Debug build exit 0、verify-package deep/strict codesign 通過。日誌 `.build/validation/sidebar-binding-{focused,full,native}.log` 不提交。

### 工具 adapter 進度（2026-09-27）

AgentManagementSession 在 host 同時提供 sidebar preparer 與 custom settings committer 時，才宣告並接受 optional `hidden_from_sidebar`。支援只改隱藏、只改通知、兩者一起改；省略欄位保留、嚴格 JSON boolean、四次共用預算、核准前後取消檢查及相同 call 的重播仍受控。preparer 必須回傳此帳號／此代理人／要求值；模型不能指定目標聊天。沒有完整 adapter 時沿用通知限定 schema，preparer 單獨注入不能啟用。新增 effective previousHidden 供 legacy hiddenAt 的核准展示，不把「沒有 override」誤當成可見。

隔離 adapter 測試已涵蓋單獨／合併變更、保存前狀態、重播、不同 payload 同 call 拒絕、缺 commit、缺核准、外部帳號、取消及非布林值。錯誤訊息補齊七語。**原生 App 尚未注入 preparer，功能仍未啟用**；核准卡片、binding fence、搜尋／UI 投影與人工恢復仍須實作並驗證，不能把 adapter 測試當成 App 端到端通過。

驗證：設定定向測試 11 項通過；最後 source 的完整 nonparallel Swift tests、原生 Debug build 均 exit 0，verify-package deep/strict 通過。`.build/validation/sidebar-adapter-{focused,full,native}.log` 為本機日誌，不提交。未啟動 App，未操作真實帳號資料。

### 核准卡片（2026-09-27）

App 的設定核准 metadata 現由共用 presentation builder 產生。可見性提案在建立核准卡片前，依 account＋agent 再查唯一聊天並核對 ID，不以來源群組或聊天標題代替目標。卡片分開列出通知與側欄的前後值、聊天名稱及完整 ID，避免在合併修改時仍宣稱「visibility unchanged」。legacy 沒有 override 時使用 host 捕捉的 effective previousHidden。原本 notification-only 卡片保持原流程。

新增七語文案；隔離渲染覆蓋七語、深淺色、隱藏／恢復兩方向的 380 pt 寬度。檢視繁中淺色與法文深色圖片無文字裁切或重疊。卡片 metadata 不含 account ID 或私有 instructions。此批仍未啟用原生 preparer；提交時的 binding fence、sidebar／搜尋投影及人工恢復還未接妥，不宣稱可見性端到端已完成。

驗證：通知核准生命週期及兩組七語渲染定向測試通過，完整 nonparallel Swift tests／原生 Debug build 均 exit 0，verify-package deep/strict 通過。日誌 `.build/validation/sidebar-approval-{focused,full,native}.log`，渲染 `.build/validation/sidebar-approval-renders/` 不提交。未啟動使用者 App。

### 可見性搜尋投影（2026-09-27）

新增 Domain `ConversationVisibilityOverride`，只對相符的 conversation＋account／agent binding 生效，否則保留 legacy hiddenAt。repository 在訊息 FTS、媒體、備援掃描與聊天搜尋排名／上限前套用 override；備援的聊天掃描上限也在可見性過濾之後。串流 live input 與 persisted hit 使用相同、經資料庫 binding 驗證的可見性，避免已恢復的舊 hiddenAt 聊天仍不可搜尋。includeHidden 保留既有含隱藏搜尋用途；不改寫歷史或 legacy 欄位。測試以 56 個命中驗證排除／恢復、limit=1、三種搜尋、備援、串流，以及重新綁定後舊 override 不再生效。

此 API 尚待 App 將已保存的 agent visibility snapshot 傳入，並與側欄列表、人工隱藏／恢復及 lifecycle fence 一起接線；不視為使用者端功能已完成。

驗證：定向搜尋測試通過；包含最終串流與備援規則的完整 nonparallel Swift tests exit 0，原生 Debug build exit 0，verify-package deep/strict 通過。日誌 `.build/validation/sidebar-search-{focused,full,native}.log` 不提交。

### App 可見性與人工恢復（2026-09-27）

App 現在於啟動、重新載入及 agent snapshot 更新時讀取已保存的側欄設定；側欄、隱藏聊天、預設選取與三種搜尋共用精確 binding 的 effective visibility。使用 snapshot revision 防止較舊的串流事件覆蓋人工操作剛取得的新狀態，設定更新也會使搜尋結果失效並重新查詢。

已綁定成員的聊天由人工隱藏／恢復時，先驗證目前帳號及 durable conversation binding，再保存 override，成功後才改畫面；磁碟失敗保留原狀。刪除聊天及切換帳號會關閉待提交 lifetime。人工可恢復已封存成員的聊天，但不解除封存、不改通知、不改寫聊天歷史。未綁定聊天仍沿用 legacy hiddenAt 路徑。本批的隔離 App 測試涵蓋保存／重開／搜尋、磁碟失敗、外部帳號、封存後恢復及舊快照拒絕。

模型 preparer 仍未注入。接續須完成模型核准後的唯一 binding 重驗及生命週期提交 fence、可見性 quota 記帳，再做模型端到端測試；本批不代表原版設定工具已完整啟用。

驗證：定向測試通過；含最終 revision 防護的完整 nonparallel Swift tests 與原生 Debug build 均 exit 0，verify-package deep/strict 通過。日誌 `.build/validation/sidebar-app-{focused,full,native}.log` 不提交。未啟動 App 或修改真實資料。

### 唯一 binding 提交憑證（2026-09-27）

新增短期 `ConversationBindingLease`。repository 在同一次無 suspension 的操作中查找唯一綁定並登記憑證；保存聊天集合前，若目標被刪除、重新綁定或新增第二個相同 account／agent 綁定，先同步撤銷。改名及新增訊息不撤銷。`AgentService.applyBoundSettingsChange` 檢查精確 account／agent／conversation，依「binding lease → settings lifetime → 同步磁碟保存」順序持鎖，讓撤銷和設定保存有明確先後；未保存不產生 receipt，通知與可見性仍同時提交。

隔離測試涵蓋改名／訊息成功、刪除／重綁／重複／手動撤銷取消、錯誤目標拒絕及重開後兩欄位一致；模糊 binding 也不能取得憑證。此憑證只保護透過核發它的 repository 執行的寫入，**不是跨程序或不同 repository instance 的資料庫鎖**。

App 尚未啟用模型 preparer；還要將憑證取得、finally 撤銷、來源生命週期、quota 及保存後畫面接線並完成 App 測試。來源查找確認目前 AppModel 建立一個 ConversationStore，該 store 快取一個 repository；若新增不同 repository instance 的寫入路徑，必須先統一或擴充 fence，不能直接宣稱端到端已完成。

驗證：定向 13 項測試通過，含最終精確錯誤斷言的完整 nonparallel Swift tests／原生 Debug build 均 exit 0，verify-package deep/strict 通過。日誌 `.build/validation/sidebar-lease-{focused,full,native}.log` 不提交；未啟動使用者 App，未改真實資料。

### 模型入口（2026-09-27）

App 已注入 sidebar preparer。模型可提出 optional `hidden_from_sidebar`／`notify_on_updates`，至少一項；host 依當前帳號和自身 agent 查唯一 direct chat，模型無法指定目標 ID。核准卡列出兩個設定的 before/after 及聊天 ID。核准後重新取得 repository lease；聊天刪除或帳號切換會同步撤銷 App 登記的 lease，原有 session lifetime 保護 Stop。legacy hiddenAt 變更也撤銷 lease，避免核准舊狀態後覆蓋人工操作。通知與側欄各自先保留 quota，兩者由同一次 agents state 保存；保存後才更新共用 snapshot。晚到的 quota 記帳錯誤保留 durable receipt，不謊稱資料回滾。

App fixture 覆蓋隱藏／恢復、合併修改及單改可見性保留通知、核准前未變更、拒絕／停止／切帳號／刪除／重複綁定／封存／磁碟失敗／人工版本衝突、重開保留與不影響群組成員及他人通知。缺少或歧義聊天在核准前拒絕。服務／repository 測試另涵蓋重新綁定、舊 hiddenAt 變更、嚴格 boolean、重播、保存失敗及精確帳號投影。

驗證：runtime 最終 source 的完整 nonparallel Swift tests／原生 Debug build exit 0，verify-package deep/strict 通過；最後新增的人工版本衝突及 legacy hiddenAt 測試再定向通過（App 20＋2 cases，repository 8 cases＋查找測試）。日誌 `.build/validation/sidebar-host-{focused,full,native,final-focused}.log` 不提交。

原生 App 採單一 ConversationStore／repository；憑證仍不是跨程序 CAS。未做真實帳號操作、沒有啟動使用者 App；整體 parity 仍須下列其他分類的當前證據，不能標記全部完成。

## 必須保留的其他分類

- 圖片頭像：模型主機／box 來源、獨立讀取與圖片預覽核准、提交、direct／mailbox／remote fixture，以及人工匯入前配額已接線（截至 `549f96f`）。見 [Avatar-image-parity.md](Avatar-image-parity.md) 第七至十階段；CAS 回收／崩潰復原、完整 SVG 範圍、最低 macOS 與真實遠端服務驗收仍保留，不能標為整體完成。
- 檔案／媒體：`SendMessage` 的本機獨立檔案、HTTPS locator 與本機／遠端文字圖片集已接入上述五條 App 路徑，隔離測試不等同真實服務驗收。遠端有界動畫、四張以上的經審核圖庫、重複來源、真正 AVIF／ICO、安全驗證器支援的靜態自包含 SVG、十一格式獨立傳檔 MIME 及一般圖片驗證快照已實作；第七十八階段最後完整串行 gate 通過。大檔、更廣 SVG、真實 HEIF、未覆蓋格式變體、快取、AV／Quick Look URL 與完整 crash／UI lifecycle 邊界仍保留。text-gallery 別名索引不列為原版缺失功能，見 [Send-message-files-parity.md](Send-message-files-parity.md)。reference composition 未注入 box resolver，不能把可選介面當成遠端端到端證據；保存 HTTPS locator 也不是授予下載權限。

- 記憶：最新保存／搜尋／synthesis／episode／project recall 證據見 `Memory-archive-parity.md`；跨 epoch snapshot 是未接線參考設計，見 `Memory-snapshot-audit.md`，不能自行換成永久 cache。
- 協作／訊息：AGENT-02／04 的歷史缺項需與 `Agent-collaboration-parity.md` 後續進度及 current source 逐項對照；不能用舊行的「缺」覆蓋已完成的接線，也不能以有 UI 就宣稱工具／背景路徑完成。
- 平台事件：AUTO-03 的 Teams 使用者驗證、GitHub CI-completed 後端契約、Slack 名稱／自身身分映射等仍有差異，詳見下節再核對。reference 未提供 checks 彙整演算法，不因 generic matcher 通過而放寬驗證政策。
- 發佈／外部能力：UPD-03 的既有 release 是歷史證據，本目標禁止 push／真實帳號修改；不能擅自發新版本、連接帳號、安裝插件或替使用者授權。最終報告須明列尚需哪些外部驗收與決策，不把它們藏在 complete 標籤後。

## 平台觸發：當前契約與後端邊界再核對（2026-10-03）

Filicon `aa3a59c`，reference HEAD 仍為 `a9f633e09d49a85829b8236331b9e21f7e612634`。本節是實際 source 呼叫鏈及本批既有隔離測試結果核對，不是連線平台或執行 reconstructed App；未取得真實憑證、未連接帳號、未安裝 webhook、未改使用者資料。

reference `source/host/extensions/automations/extension.ts` 的 production composition 建立 `AutomationsService` backend client、`SandAutomationCloudSync`、`createBackendRelaySources` 和 fire consumer，皆由 reference auth／backend URL 提供權限。這不是可直接移植的無帳號本機平台 runtime。`backend-relay-source.ts` 透過 `/sand/listener-subscriptions` 及 `/sand/listener-events/poll` 的 bearer-authenticated 後端取得事件／scope 狀態，再交 local hub；Filicon 不具備或借用該產品私有 backend／登入。

| 分類／能力 | reference 的已確認契約 | Filicon 當前邊界與下一個必要條件 |
| --- | --- | --- |
| AUTO-03／GitHub CI | `sand-automation-cloud-sync.ts` 將 repo、branch、SUCCESS／FAILURE／ANY 編成 `GitCICompletedEvent`，後端 relay 交付已分類的 `ci-passed`／`ci-failed` | 本機 normalizer 只承認同 repo 的 completed push `workflow_run`；不是等同後端 CI-completed 契約。該 source 呼叫鏈沒有 all-checks 查詢／彙整演算法，proto 也僅有欄位，不能把歷史「checks 彙整」用語當成已讀過的完整實作。若補此能力，須先定義 CI 完成範圍、可信事件／查詢來源、branch／commit／重跑身分及 pending／取消語意，不能因單一 workflow success 就回報所有 checks 通過。 |
| AUTO-03／Slack 名稱與自身反應 | relay 訂閱 channel 文字，後端回報 unresolved／bot membership；wire event 的 channelName／channelId 與 isSelf 由後端供應，cloud trigger 使用 onlyOwnerReactions | Routine 編輯器可透過目前 Filicon 帳號下的啟用 Slack 連線查詢 `#頻道名`，核對 token 工作區並儲存唯一的 conversation ID。仍可直接填 ID 或 `*`。自身反應需要可信的人類授權及撤銷機制，`bySelf` 目前拒絕寫入。真實 Slack 工作區待驗收。 |
| AUTO-03／Teams 已登入使用者限制 | cloud trigger 傳 tenant／team／channel、literal／regex 及 blockUnauthenticatedTeamsUsers；reference matcher 在 platformMatched 邊界依賴後端驗證 | 已新增 Filicon 帳號與 Microsoft Graph 使用者的短效連結，並在簽章入口、持久佇列及執行交接檢查同一租用戶、發送者與登入世代。未連結、到期、撤銷或不相符時仍拒絕受限條件；不信任 payload 自稱的 authenticated。尚未以真實 Microsoft 帳號、應用程式註冊及正式簽署版本驗證，亦不提供即時遠端撤銷通知或 Graph 訂閱。 |

`native-image-preview-unlocked-full.log` 中 `GitHub routine event boundaries`、`Slack routine event boundaries`、`Teams outgoing event boundaries` 三個現存 suite 均通過；包含九種 workflow conclusion、偽 self 拒絕，以及 signed webhook／AAD 不代表 application-user authentication。這些證明目前有限契約與 fail-closed 行為，不證明新平台能力已補齊。完整回歸及封裝證據見本檔最新圖片段落，沒有因 documentation 再核對修改 production 政策或重新執行 live 測試。

AUTO-03 維持 partial，不能因通用 HMAC／matcher 已有就改為 complete；也不能僅見外部 proto 就聲稱原版後端實作已在 reconstructed 倉庫。此核對只涵蓋三條平台流程，其餘 48 分類、人類互動、release／最低 macOS 及真實外部驗收繼續保留，不將平台邊界縮小為圖片工作。

## 背景執行流程：workflow 帳號撤銷與未補齊邊界（2026-10-03）

reference HEAD 仍為 `a9f633e09d49a85829b8236331b9e21f7e612634`。`source/host/extensions/transcript/automation-run-path.ts` 先 `resolveBackgroundSession`，再進同一 session 的 exclusive run；一般代理人呼叫既有 `runner.run`（hidden／automationWake），群組則進 `runGroupAutomation`。這是已確認的背景 session／runner 接線，不是獨立的 persona＋prompt 查詢。另一方面 `host-runner-composition.ts` 的 production context dependencies 仍將 memoryStore／memorySnapshots／userMemory／projectMemory 回傳 null，不能據此宣稱 reconstructed production 已證明所有背景記憶注入。

此生命週期修正當時，Filicon `AppAutomationExecutor` 與 `AppWorkflowPromptExecutor` 都只使用 profile instructions、提示詞及後者的 prior outputs 呼叫普通 provider stream。後續兩批已接入經人類獨立審核的本機 routine 群組及單獨聊天 runner，詳見下方專節；未綁定 routine／workflow prompt 仍是 text-only，workflow action 的 App handler 仍全部拒絕。共用 agent lane 本身不等於共用聊天／mailbox、記憶或完整背景 runtime，AGENT-01／02／04 與 AUTO-03 整體不改為 complete。

既有共享事實 consent 明確只涵蓋 bound direct chats、group chats 與 mailbox turns（`en.lproj/Localizable.strings` 的 Shared facts 文案）。本批沒有自動把已核准事實送往無人值守 automation／workflow，也沒有賦予新的工具或帳號權限。後續 routine 背景記憶使用新的獨立 opt-in，不借用該既有 consent，也不把共用 scheduler 當成同意；workflow 背景記憶尚未接入。

本批修正先前可直接重現的生命週期缺口：原 App 切帳號只取消排程器，沒有取消多步驟／批次 workflow 的整個 runtime。

- 新增 process-local `AgentWorkflowExecutionScope`，在切帳號第一個 await 之前同步 suspend。每次 suspend／invalidate 都永久撤銷舊 lease；重疊切換須全部 resume 後才能接受新 dispatch，不會重新啟用舊 lease。lease 不持久化，不是 tool permission。
- Service 與 runtime 各自捕捉 scope，繼承的 host lease 只補充、不取代自身撤銷；即使上游使用另一個獨立 scope，runtime cancelAll 仍阻止同批下一個 workflow。每一步、核准返回後、進入 agent lane 後、模型每個事件及空串流結束後均重驗。已撤銷時晚到一般錯誤／deadline 仍記為 cancelled，不冒充失敗後可接續或成功。
- 最終成功歷史／磁碟寫入及 UI 投影持有全部相依 scope 的鎖，依 ObjectIdentifier 排序、同一 scope 去重；同步保存與撤銷有明確先後，不以 preflight check 代替提交 fence。這不新增磁碟交易格式；保存本身失敗仍回報失敗，不捏造已落盤回條。
- 四條 App dispatch 在跨 actor 之前捕捉原始 lease；service 的 store 查找後及 runtime admission 再重驗，舊 dispatch 不能取消相同 ID 的新流程。舊 schedule tick 不推進下次時間，run／replay／event 的 UI reload 在 await 後重驗，不覆蓋新狀態。
- cancelAll 不清空定義、刪除歷史或提前釋放仍未 unwound 的 active agent lane。新流程在原 operation 收尾後可正常執行。這是合作式取消與結果隔離，不是回滾已完成的外部動作，也不能強制停止忽略取消、永不返回的第三方 executor。

隔離測試使用固定日期／識別與受控 gate、CustomDump 狀態斷言，涵蓋四條入口、八種 runtime／上游 scope 組合、晚到錯誤與核准、相同 ID 新舊 dispatch、實際 App 切帳號排隊、文字／空串流、UI reload、新流程及 service 重開，以及同步保存／撤銷順序與繼承 scope 去重。早期兩輪測試編譯問題（async autoclosure／非 Equatable request）與時間精度 fixture 的紅燈日誌保留；`workflow-account-scope-focused-commit-fence.log` exit 0：43 tests／4 suites。最後完整串行回歸 `workflow-account-scope-full-final.log` exit 0：135 XCTest＋1,622 Swift Testing（核心 860／98 suites、App 531／74 suites；兩項 opt-in live Codex 測試略過）。`workflow-account-scope-native-final.log` BUILD SUCCEEDED，`workflow-account-scope-package-final.log` deep／strict 簽章、四個執行檔及 app／XPC entitlements 核對通過；七語各 1,724 keys／0 missing，受保護儲存探針成功。第一輪完整回歸也是 exit 0，但發生於最後同步提交修正之前，不作為最終 gate。日誌在 `.build/validation/`，不提交產物。沒有 push、啟動／重啟使用者 App／Xcode、操作真實模型／帳號／群組或改變檔案保護。

## 背景純文字完成：不能將未完成的模型串流當成任務成功（2026-10-03）

沿用上節 reference automation 的 existing runner／group orchestration 證據，這輪另外修正 Filicon 的兩個簡化 executor：原程式僅收集 textDelta，在串流結束後就回傳結果，沒有檢查 finish reason，也會忽略未執行的工具事件。`AutomationService` 會將該回傳值記為 ok，workflow 則可能繼續下一步並保存 succeeded，不能把這種收集結果當成完成證據。

`TextOnlyInference` 現在共用於兩條 App 路徑，只接受單一明確 stop 且正常 stream end；明確空白 stop 是允許的 silence，不是 missing completion。未知／缺失 completion、length、重複 stop、所有 tool-call／arguments／result，以及 stop 後的 text／reasoning／response-start 都失敗；cancelled 為 CancellationError。usage 在 stop 前後均可接收，符合既有 OpenAI-compatible parser 的完成後用量事件；不保存 reasoning。每個事件、結尾及 thrown error 路徑重驗 Task／host validation，帳號撤銷仍由上一批 lease 保護。晚到 transport error 不被先前 stop 吞掉；沒有自動 retry 或重跑已開始的推論。

單一回應累計最多 100,000 UTF-8 bytes，以剩餘 bytes 比較防整數相加溢位，Unicode 與跨 chunk 逐筆計算；超限整次失敗而非把截斷草稿當成功。automation 原先無回應累計上限，持久 history 仍只保存既有 300-character 摘要與成功用量。workflow 另保留整個 run 各步合計上限、歷史／定義格式及既有 deadline。這是 collector 的正文上限，不是任意 provider buffer／CPU／永不返回串流的完整資源保證。

隔離 collector 與實際 App workflow／automation 雙入口案例使用固定日期、temp store、受控 validate 與 CustomDump，核對正常／silence、缺失結尾、length／cancelled／unknown／tool-use、各種工具事件、Unicode／跨 chunk 上限、完成後正文、late error、Stop／revocation、未執行下一步、未存 PRIVATE_DRAFT／偽造工具成功及成功 usage。實際 App 雙入口有 26 組 completion 案例；第一輪 NormalizedToolCall fixture 建構缺少 try 的編譯失敗日誌 `background-text-completion-focused.log` 保留。修正後最後聚焦 `background-text-completion-focused-repair.log` exit 0：41 tests／4 suites。

最後完整串行回歸 `background-text-completion-full.log` exit 0：135 XCTest＋1,632 Swift Testing（核心 869／99 suites、App 532／74 suites；兩項 opt-in live Codex 測試略過）。`background-text-completion-native.log` BUILD SUCCEEDED；`background-text-completion-package.log` 四個執行檔、deep／strict 簽章及 app／XPC entitlements 核對通過。七語各 1,724 keys／0 missing。日誌位於 `.build/validation/`，不提交產物；略過的兩項 live 測試不算真實 Codex／外部服務驗收證據。

沒有增加或實際執行工具、傳送已同意事實到背景、修改真實帳號／群組、push 或啟動／重啟使用者 App／Xcode。本批成功只證明 text-only 推論完成，不證明模型所聲稱的網站、登入或外部動作真的完成；原版完整 background session／management／group runner、需新 audience 同意的背景記憶、平台後端及其他分類驗收仍保留，不能上調整體 partial 或宣稱全 48 分類完成。

## 經審核 routine 的既有單獨聊天（2026-10-03）

對照同一 reference `a9f633e09d49a85829b8236331b9e21f7e612634` 的 `source/host/extensions/transcript/automation-run-path.ts` 109–237 行：一般代理人先解析 background session，再取既有 runner、exclusive run，以 hidden／允許 silence／automationWake 執行。Filicon 現在接上經人類審核的本機既有 bound direct conversation，不將 reference 的遠端 session 或雲端帳號服務當作已還原。

入口為「自動化 → 展開排程 → 背景代理人對話」。人類審閱完整 task、代理人及 provider／model，選擇該 account／agent 已綁定的既有對話，再按「核准代理人對話」。背景 saved facts 另以預設關閉的 toggle 獨立同意；取消不保存。若已綁另一 session 類型須先撤銷；跨帳號 grant 明示須在原帳號撤銷，不誤標為 text-only。

- Host-only `automation-direct-sessions.json` 保留 account／automation owner、不可變定義摘要及 conversation／persona／provider／model／reasoning 摘要。save／revoke 使用 CAS、私有檔案權限及同步 lease commit，routine import／模型定義不能產生 grant。審核後定義、身分或綁定變更會要求重新審核，不 fallback 至普通推論；canonical 與 UI projection 都重驗。一般／群組 grant 的互斥是同一 App admission 保護，不宣稱跨 process transaction。
- manual／scheduled／verified event 由同一 executor callback 接入既有 `startTurn`／`TurnCoordinator`／AgentMessagingSession，工具 context 使用 service 已保存的實際 run UUID。手動沿 user lane、定時／事件沿 background lane，180 秒為合作式期限。只讀指定對話歷史、不讀別的對話；臨時 wake 不寫成 `.user`，歷史附件／remote image metadata 不自動送出或下載。host timeline 保存實際 run、routine 名稱及狀態。
- SendMessage 發表真正對話回覆，普通 assistant 文字保持私有，silence／PASS 仍可完成；host 的 generic run finished 不冒充外部任務完成。問題卡片保存於實際對話，run 收尾後可由人類選項接回新的 supervised turn；未回答的問題／secret、忙碌及同步中的對話不被新 wake 打斷或自動重試。
- 背景記憶關閉時無 recall／SearchMemory／mutation；開啟時僅該已審核 agent 依原私人、共享 user、joined project 邊界使用 saved facts。SendToAgent 仍先取得真實 recipient／payload 核准，peer 不繼承記憶 grant；不自動收集 routine wake 的 suggestions、episodes 或 synthesis。檔案、連線與其他工具保留原本核准，不因排程同意而升權。
- Stop、撤銷／替換、切帳號、routine 改動／停用／刪除、persona／model／binding 變更與聊天刪除撤銷舊執行。推論及 publication 重驗 child lease；最後 `ConversationRepository.upsert` 在 SQLite 同步保存處持有 lease，重驗 canonical binding／provider／model／reasoning，避免 quota await 後的晚到寫回與已刪聊天復活。取消收尾僅可在原 account lease 有效時保存終態。這不是跨 process 訊息版號 CAS、任意 provider 的強制終止，亦不能回滾已完成外部效果。

聚焦四個新增 suites 共 22 tests 通過，包含無 grant 保持 text-only、memory off/on、持久重開／scheduled tick、六類 stale review／busy／pending question、六類過期審核視窗、問題的人類續接、peer 允許／拒絕及私有事實隔離、歷史附件不轉送、silence、provider 不可降級、實際雙層本機寫入核准／拒絕、五類晚到核准取消及兩種 history 完整性／六類最終 canonical write fence。實際 run UUID、primary usage、沒有假真人訊息及私人草稿不發表均有斷言。測試使用隔離 fixtures、fake provider、固定日期、受控 gates 及 CustomDump，不使用真實帳號或模型。

初始語意紅燈及中間定位日誌保留：最初 runner 將 ephemeral wake 誤當成已保存真人圖片來源，沒有圖片的 routine 也在準備 SendToAgent 時取消，已將兩個 image source 設為 nil。測試中另修正 selected conversation、核准 target 欄位、拒絕工具但 owner 正常完成的結果分類，以及歷史附件 fixture 的 canonical／projection 一致性；不把這些 fixture 修正寫成新的 production 保證。曾中止僅由本輪啟動的兩個測試 process，未停止使用者 App 或 Xcode。

`routine-direct-session-focused-final.log` exit 0（核心 5／2 suites、App 17／2 suites）；第一輪完整 `routine-direct-session-full-final.log` 亦 exit 0，但最後語意核對才發現既有日文 Conversation 誤譯為 conversion、韓文誤譯為 field of research。已修正並加入正確語意斷言，重新渲染及檢視兩語畫面。最後 `routine-direct-session-full-post-translation.log` exit 0：135 XCTest＋1,682 Swift Testing（210 suites，核心 887／103、App 563／78；兩項 opt-in live Codex 測試略過）。略過的測試不算真實模型驗收。

最後 `routine-direct-session-native-post-translation.log` BUILD SUCCEEDED，`routine-direct-session-package-post-translation.log` 四個執行檔、deep／strict 簽章及 app／XPC entitlements 通過，七語各 1,754 keys／0 missing。14 個七語明暗核准畫面 render 通過，並逐語檢查長說明、選項與按鈕換行。日誌及 PNG 位於 `.build/validation/`，不提交產物；未更改 xcode-select、未啟動／重啟使用者 App／Xcode、未 push、未更動真實帳號／群組／聊天。

剩餘邊界：primary 成功回應 input／output tokens 已記錄，但 peer／全群組／價格／預算並未完整彙總；不把 unknown 算成零成本。workflow shared runner／action、原版雲端 background session／group metadata、外部平台、release／公證／最低 macOS、live provider 及全 48 分類獨立驗收仍保留，AGENT-01／02／04、AUTO-03 整體不改為 complete。

續核對的 workflow 入口：reference `workflow-commands.ts` 的 `runAgentWorkflowNow` 在 `workflowToAutomation` 有排程 projection 時呼叫 `fireAutomation`，否則呼叫 `sendPrompt` 並附上 workflow rich-text reference；`expandWorkflowReferences` 將有界 recipe 交給同一對話 runner。Filicon `AppWorkflowPromptExecutor` 仍是獨立 text-only，`AppWorkflowNoAuthorityActionHandler` 全拒絕。下一批須處理這個實際執行差異及明確人類授權；Filicon 自身的多步驟／action enum 不是所核對原版同名模型的證據，不自行建立未經核對的廣泛 action 權限。

## 經審核 routine 的既有群組 session（2026-10-03）

reference `a9f633e09d49a85829b8236331b9e21f7e612634` 的 `source/host/extensions/transcript/automation-run-path.ts` 68–105 行會將 group automation seed 寫入群組 session，再交給 background／automation `GroupChatOrchestrator`；109–239 行另保留一般代理人的 existing runner、exclusive run、真正 run ID 及 event wake。Filicon 本批接上經人類審核的本機既有群組分支，不聲稱 reconstructed production 的外部後端或背景記憶已實際驗收。

入口是「自動化 → 展開排程 → 背景群組會話」，選擇包含該排程擁有者的既有群組後，審閱完整排程本文、目標群組、成員及群組目標，再按「核准群組會話」。可從同一處開啟群組或撤銷綁定。背景已保存記憶預設關閉，須在這個視窗另行同意；取消不保存 grant。七語文案、明暗外觀與長說明換行均有隔離 render。

- `AutomationRunExecutor` 接收 service 已保存的 running record，而非隨機另建 run ID；手動／定時／事件使用相同 dispatch。host-only `automation-group-sessions.json` 不屬於 routine import／`update_state` schema。grant 精確綁 account、routine owner／definition digest／revision、group name／goal／member IDs，CAS 寫入、私有檔案權限及最終 lease commit 保護保存。變更後必須重新審核；存在但失效的 grant 拒絕執行，不默默退回另一模型呼叫。不存在 grant 的 routine 保持有界、嚴格完成的 text-only 路徑。
- seed 具有實際 automation／run ID、host name 及外部事件標記，寫入真正群組紀錄並顯示排程標記。事件本文與 `@` mention 是不可信任務資料，不能縮小／擴大已審核的整群 audience，也不是檔案、瀏覽器、連線或動作權限。
- 透過既有 `GroupConversationResponder`／`TurnCoordinator`，使用各成員的目前 persona／模型、SendMessage／SendToAgent／管理工具、真正 publication、PASS 及 tool receipts；每位成員各自取得共用 scheduler lane，不在持有擁有者 lane 時再等待自己的 lane。手動使用 user lane，定時／事件使用 background lane 與既有 180 秒合作式期限。
- 背景記憶同意獨立且限已審核成員；原本 account、私人 owner、共享事實及 joined-project 限制仍有效。關閉時不 recall、不暴露 SearchMemory，偽造 memory mutation 仍拒絕。群組外委派不能繼承該 memory grant。routine seed 不自動收集 suggestions／episodes／synthesis；這不是允許發布無關私人事實，也不擴充 provider／file／browser 授權。
- 忙碌、停止中或正在等待人類回答問題的群組拒絕新的 wake，不打斷現有工作、不自動重試。問題保留在實際群組，正常人類選擇可續接原發問者；回傳的 generic run finished 摘要不宣稱整個外部任務完成。
- Stop、撤銷／替換 grant、切帳號、人工修改／停用／刪除 routine 同步撤銷舊 run scope；已核准模型修改在定義真正保存後撤銷。推論開始、每個 event、委派 publication 與收尾均重驗。排隊的取消清理只作用於原 run lease，不可停止同群組較新的人工工作。晚到核准不得產生檔案；已完成的外部效果不能回滾。

聚焦隔離測試 `RoutineGroupSessionTests`、`RoutineGroupSessionRenderTests`、`AutomationGroupBindingTests`、`AutomationRunContextTests` 與既有 group approval／background execution 回歸通過，含工程師／設計師共同發話、memory off/on／peer 隔離、持久重開、三條 dispatch、事件 mention、過期定義／目標／成員／帳號、實際雙層本機寫入核准、拒絕、五種晚到核准取消、問題續接與忙碌排斥。初始 `routine-group-session-red.log` 保留 13 個語意失敗斷言；曾實際重現舊 executor 走 plain、缺少群組 seed 及 stale grant 仍成功。第一輪原生建置 `routine-group-session-native.log` 發現新 SwiftUI source 未加入 Xcode 清單，已補 `project.pbxproj`，保留失敗日誌，不以 SwiftPM 綠燈取代原生建置。

最後檢查另補上群組紀錄讀取返回後的 account generation 重驗：seed UI 投影有同步 lease commit，取消後的 canonical tool statuses 只在原帳號／原 run 身分仍相符時更新，舊讀取不可覆蓋新帳號畫面。第一輪完整回歸 `routine-group-session-full.log` exit 0：135 XCTest＋1,660 Swift Testing（核心 882／101 suites、App 546／76 suites），但發生於此最後修正之前，不作最終 gate。修正後 `routine-group-session-native-final.log` BUILD SUCCEEDED，`routine-group-session-package-final.log` 四個執行檔、deep／strict 簽章及 app／XPC entitlements 通過。七語各 1,740 keys／0 missing；14 個明暗 render 及逐語視覺檢查完成。日誌／PNG 位於 `.build/validation/`，不提交產物；Xcode 請開啟 `Filicon.xcworkspace` 並使用 `Filicon App` scheme。

最後完整串行 gate `routine-group-session-full-final.log` exit 0：135 XCTest＋1,660 Swift Testing（206 suites，核心 882／101、App 546／76）；兩項 opt-in live Codex 測試略過，不算真實模型驗收。先前聚焦 `routine-group-session-focused.log` 共 53 tests／6 suites 通過；最後 UI 投影修正另由完整 gate 覆蓋。未移除系統保護，未更改 xcode-select，未啟動使用者 App／Xcode。

當批剩餘邊界：只綁本機既有群組，當時尚缺的一般 solo agent 本機既有對話分支由上方專節補上；workflow shared runner／action handlers 及原版 cloud group 成員 metadata 仍未完整還原。群組 token／cost 尚未彙整至 automation history；未知維持 nil，不當作零費用，核准畫面明示沒有價格或全群組預算保證。fixture 的本機寫入使用真實 permission receipt／host 執行，但不是 packaged XPC／live provider／真實外部帳號驗收；release、公證、最低 macOS、平台後端及其餘分類仍保留。未 push、未啟動／重啟使用者 App／Xcode、未更動真實帳號／群組／聊天。

## 共用 runner 完成：未完成的工具回應不得觸發 host 效果（2026-10-03）

本輪持續核對 reference `a9f633e09d49a85829b8236331b9e21f7e612634` 的 `automation-run-path.ts`：真正 background session 走相同 session 的 exclusive run，並區分一般 runner 與 group orchestrator。接線前，新隔離測試重現 Filicon 已使用的 ToolLoop／TurnCoordinator 漏洞；這不是 reference 已執行通過的聲明，也不能以修正該漏洞替代完整背景執行器。

- 新增內部 `InferenceResponseCompletion`，只判定一個 provider response，不誤把 multi-step ToolLoop 的每個 toolUse 當成整個 turn 的 final stop。普通批次每一步要求一次明確完成，toolUse 對應非空、完整且有效的呼叫；最終無呼叫只能 stop。缺少完成、length、unknown、cancelled、矛盾 stop、重複完成、完成後正文／推理／start／工具及 provider 偽造 result 均拒絕。取消維持 CancellationError，length 維持 truncated；完成後 usage 仍允許。
- 普通批次等串流正常 EOF、再次檢查 Task 及完成狀態後，才解析 executor／schema、開始效果及交易記錄。late transport error 不因先收到 toolUse 被吞掉。既有 pending argument 型別錯誤、八步限制、parallel-safe／順序批次、問題 suspension、事件 acknowledgement 與 lane cleanup 保留。三個舊 multi-call fixture 原先每個呼叫都附 completion，已修正為每批一次，不放寬 runtime 來配合錯誤 fixture。
- 互動 provider 的工具仍只透過 host callback 執行／持久化／回傳。外層只接受明確 stop，並在傳送 stop 給 consumer 前關閉新 callback；還有 active callback 時不報成功，收尾仍等待已接受呼叫。provider 的工具事件不能偽造執行。這不回滾 stop 前已完成的工具，也不宣稱能強制中斷不合作的 executor、任意 buffer 或永不返回的串流。
- plain TurnCoordinator 與 TextOnlyInference 使用相同完成判定，plain 路徑不得靠 EOF 或工具宣稱成功；text-only 的 100,000 UTF-8 bytes、usage／reasoning 與 host lease 檢查維持原義。沒有新增權限或默認背景工具。
- Gemini 原先只要 hadTools 就把任何完成理由改成 toolUse，新 HTTP fixture 確認 length／unknown／cancelled 都會錯誤執行一次。現在只把有效 stop＋工具轉為 toolUse，其他完成原因保留。測試使用 URLProtocol 封閉的假回應與 fixture key，不呼叫 Gemini 帳號或網路。

依測試技能使用固定 conversation ID、受控 gate、假 provider／executor／transaction hook 與 CustomDump。`shared-runner-completion-red.log` 為新 6 項測試函式、49 初始案例的 56 個失敗斷言；另 `shared-runner-gemini-red.log` 為 2 項函式／7 案例的 9 個失敗斷言，包含 host effect 實際被執行的探針。修正後 runner completion 有 58 案例，Gemini 7 案例；實際 App 群組／mailbox／現有 background 入口、排程、Stop／切帳號、核准、provider contract、工具順序與舊批次回歸共 124 tests／9 suites 在 `shared-runner-completion-focused-final.log` 通過。早期普通 `xcodebuild` 因系統選用 CommandLineTools 無法啟動；指定完整 Xcode 的 `shared-runner-completion-native-final.log` BUILD SUCCEEDED，未變更 xcode-select 或使用者 Xcode 狀態。`shared-runner-completion-package.log` 四個執行檔、deep／strict 簽章與 app／XPC entitlements 通過，七語各 1,724 keys／0 missing。

最後完整串行回歸 `shared-runner-completion-full.log` exit 0：135 XCTest＋1,640 Swift Testing（核心 877／100 suites、App 532／74 suites；兩項 opt-in live Codex 測試略過）。略過測試不算真實 Codex／外部服務驗收。日誌在 `.build/validation/`，不提交產物。本批未 push、未啟動／重啟使用者 App／Xcode、未修改真實帳號／群組／連線、未延伸 direct／group／mailbox 的記憶 consent。真正 automation／workflow background session、management／group runner、獨立工具與記憶授權及外部平台／其他分類驗收仍保留。

## 2024 HTTP＋SSE 的客戶端取消通知（2026-11-10）

依 [MCP 2024-11-05 cancellation 規格](https://modelcontextprotocol.io/specification/2024-11-05/basic/utilities/cancellation)，只取消已送出且仍可能執行的請求，初始化不可取消；伺服器可以忽略通知。前一批舊 SSE 支援所記錄的「尚未送出客戶端取消通知」由本節補上。

- 共享串流的請求在 POST 確認 2xx、尚未觀察到相符最終回覆後，如遭取消或逾時，最多嘗試一次 `notifications/cancelled`，使用實際 wire ID；授權重試使用重試後的 ID。POST 尚未確認、初始化、已觀察到最終回覆均不發通知。
- 在串流接收 callback 同步撤銷回覆 fence，避免 actor 事件佇列延遲使已完成請求被取消。通知使用原已驗證的同源 endpoint 和該 POST 的認證標頭，不另做憑證解析或更新；實際交付由 session 與回覆 fence 共同保護，關閉連線或已收到回覆可阻止尚未交付的通知。
- 通知最多等待一秒，之後撤銷共用連線；不合作的載入器不能使呼叫無限等待，且連線撤銷後不能晚送。通知是盡力而為，不能保證伺服器中止、撤回已交付的封包或回滾已完成的遠端效果。
- 隔離測試涵蓋已接受與尚未確認的 POST、初始化、逾時、重試 ID、最終回覆與關閉連線搶先、卡住的通知及 URLSession 載入器；不使用真實帳號或外部服務。最初紅燈記錄於 `/tmp/filicon-http-plus-sse-cancel-red.log`，修正後 31 項聚焦測試於 `/tmp/filicon-http-plus-sse-cancel-target3.log` 通過。

最後完整串行回歸 `/tmp/filicon-http-plus-sse-cancel-full.log` exit 0，Swift Testing 共 3,041 項（其中 7 項略過），無失敗；測試含隔離 fixture，不能代替第三方服務與正式發布驗收。原版平台後端、live provider、簽署公證及先前 audit 記錄的其他未完成項仍須處理，本批不宣稱已可正式上線。

本批完整回歸另有 530 項 XCTest 通過；需安裝或連接 Codex 的測試有略過，不計為 live 驗收。`/tmp/filicon-http-plus-sse-cancel-release.log` Release 建置成功；`/tmp/filicon-http-plus-sse-cancel-native.log` 使用完整 Xcode、關閉簽署的 Debug scheme 建置成功。31 項舊 SSE 聚焦測試另完整重跑五次皆通過（`/tmp/filicon-http-plus-sse-cancel-repeat-1.log` 至 `-5.log`）。未啟動使用者 App、未 push／部署，亦未修改真實帳號或憑證。

## MCP 提示範本瀏覽與取得（2026-11-10）

依 [MCP 提示範本規格](https://modelcontextprotocol.io/specification/2025-11-25/server/prompts)，提示應由使用者選取，`prompts/list` 支援分頁，`prompts/get` 可帶具名字串參數與多個角色／內容；[2026 多輪請求](https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/mrtr)允許取得提示時要求互動輸入。先前「尚未實作 prompts/get」由本節補充。

設定帳號提供「瀏覽提示範本」入口，也可在資源與提示之間切換；使用者選擇範本、填入多行參數，再主動取得及檢視結果。必填參數允許空字串，未填的可選參數不送出。可複製單則文字或完整 JSON（保留角色與內容）；內容不自動寫入或傳送至對話。編輯參數會清除先前結果，避免將舊輸出誤認為新輸入產生。文字、圖片、音訊、資源連結與嵌入資源保留結構及資料；不支援或不合法的內容明確失敗，不靜默丟棄。

使用與資源瀏覽相同的帳號、設定版本、視窗及請求圍欄；伺服器表單仍由使用者在該視窗決定。新版 `input_required` 保留原名稱、參數及 opaque state，以新 ID 重試，且每次交接重驗權限。舊版 stdio 表單沿現有推定關聯機制；2024 共用 SSE 不宣告表單。列舉有頁數、項目及總大小上限，拒絕重複名稱及游標循環。伺服器若宣告能力但未包含 prompts，提示請求不送出；若宣告能力但沒有 tools，允許只提供提示的伺服器連線，不要求它實作 `tools/list`。已發送資料及已發生的伺服器效果不能撤回。

`filicon-mcp-prompts-red.log` 是 API 尚未存在時的編譯紅燈；`filicon-mcp-prompts-related-v2.log` 的 351 項 MCP XCTest、24 項核心與 54 項 App Swift Testing 通過，含取消、設定移除、游標、表單與真實 stdio 子程序。隔離 loopback HTTP＋SSE 測試以預設工廠驗證沒有工具能力的舊版伺服器；未使用真實帳號或外部服務。英文與繁中視窗在 `.build/validation/mcp-prompt-browser/` 產生並目視檢查；七語各 1,969 keys／0 missing。

仍未直接將多角色或媒體提示插入對話，也未支援提示參數自動完成及提示清單變更訂閱；複製結果需由使用者自行選擇如何使用。隔離測試與畫面渲染不等於真實服務、真人無障礙、正式簽署、公證或乾淨安裝驗收；整體專案仍未達正式上線驗收。

最終完整串行回歸 `/tmp/filicon-mcp-prompts-full.log` exit 0：541 項 XCTest 無失敗、3,045 項 Swift Testing 中 7 項略過且無失敗。`/tmp/filicon-mcp-prompts-release.log` Release 建置及 `/tmp/filicon-mcp-prompts-native.log` 未簽署 Xcode Debug 建置成功。隔離 Debug 套件 `/tmp/filicon-mcp-prompts-package.log` 驗證四個執行檔、離線資源、app／XPC entitlements 與 deep strict 臨時簽章，並確認七語 bundle 均包含新入口文案；未啟動該 App。未提交、push、部署或修改真實帳號／憑證。

## MCP 參數建議（2026-11-10）

本節取代前節「提示參數自動完成尚未支援」的歷史描述；目前以使用者主動取得建議的方式提供，並非輸入時自動送出。

依 [MCP completion 規格](https://modelcontextprotocol.io/specification/2025-11-25/server/utilities/completion)，伺服器需宣告 `completions` 能力；請求可以參照提示名稱或資源 URI／範本，並傳入目前值及其他參數。現有受保護的客戶端與 service 已支援這兩類 `completion/complete`；2026 請求帶既有版本 metadata，2024 SSE 與 2025 傳輸沿其既有連線模型。清單最多 100 項，型別、總數及四 MiB 輸入／輸出上限均驗證；不接受此方法不允許的 `input_required`。每個 MCPClient 每秒最多五次請求；超限明確回報，不退休原連線，一秒後可恢復。

提示視窗由人類按「取得建議」後才送出目前值與其他已輸入參數，畫面標明這些內容會傳給伺服器；選擇建議才填入欄位。建議只留在視窗記憶體，輸入變更、選擇其他提示、重新整理、取得提示或關閉時清除。帳號設定版本、工作階段、視窗及請求圍欄在實際交接與回覆後檢查；撤銷先於交接時不得送出，已交接內容無法撤回。資源範本的 completion 參照已接通客戶端 API，但尚無資源範本清單與填值介面。

`/tmp/filicon-mcp-completion-red.log` 記錄 API 尚不存在時的編譯紅燈；`/tmp/filicon-mcp-completion-related-v2.log` 的視覺 OCR 誤將畫面中的 SwiftUI 識別成其他字而失敗，人工檢視英文及繁中截圖確認兩個建議均可見，測試改為核對實際資料並以 OCR 檢查可見文字。最後 `/tmp/filicon-mcp-completion-related-v3.log` 的 361 項 MCP XCTest、24 項核心與 57 項 App Swift Testing 無失敗；涵蓋兩類參照、2024／2025／2026、實際 stdio、隔離 loopback HTTP＋SSE／HTTP、授權更新、速率恢復、移除伺服器及關閉視窗競態。七語各 1,973 keys／0 missing，截圖位於 `.build/validation/mcp-completion-browser/`。沒有使用真實外部服務或帳號；真人無障礙與實際服務仍待驗收。

最終完整串行回歸 `/tmp/filicon-mcp-completion-full.log` exit 0：551 項 XCTest 無失敗；3,048 項 Swift Testing 中 7 項略過且無失敗。`/tmp/filicon-mcp-completion-release.log` Release 建置及 `/tmp/filicon-mcp-completion-native.log` 未簽署 Xcode Debug 建置成功。隔離 Debug 套件 `/tmp/filicon-mcp-completion-package.log` 已驗證四個執行檔、離線資源、app／XPC entitlements 與 deep strict 臨時簽章，七語 bundle 均含新文案；未啟動 App，也未提交、push、部署或更動真實帳號／憑證。

## MCP 資源範本（2026-11-10）

本節補上前節尚缺的資源範本清單及填值介面。依 [MCP resources 規格](https://modelcontextprotocol.io/specification/2026-07-28/server/resources)，設定中的資源視窗可列出 `resources/templates/list` 分頁，選擇範本並填入變數；支援文字、字串清單與字串物件、明確省略變數、參數建議及讀取前的完整展開 URI 預覽。只有使用者按「讀取資源」才透過原 MCP 連線讀取；不直接開啟 URI，也不將內容自動送入對話。複合值以 JSON 填入，無效輸入不啟動讀取。伺服器沒有宣告 completion 能力時，提示與資源範本均不顯示建議按鈕。

URI 展開依 [RFC 6570](https://www.rfc-editor.org/rfc/rfc6570) 實作四個等級的運算子、prefix／explode、百分比編碼及 Unicode，並包含[已核實的單引號勘誤](https://www.rfc-editor.org/errata/rfc6570)。未定義與空字串分別處理；清單及物件的擴展方式依運算子決定。範本、變數及輸出有上限，無效語法不產生可讀取 URI。加入 Apache 2.0 授權的 `uritemplate-test` 四份資料與授權文字，納入日常測試；270 項相容性案例及額外邊界案例通過。

帳號設定版本、連線、視窗與請求授權在列表、建議及資源讀取時重驗；停用或關閉先於交接可阻止請求，已交接內容或遠端效果不能撤回。2024 SSE、2026 HTTP 與 stdio 以隔離 loopback／子程序測試預設傳輸；沒有呼叫真實外部服務。UI 預覽限制與資料大小上限仍適用；資源結果目前仍需由使用者自行複製到對話，資源清單／內容訂閱及真正服務驗收未因此完成。

`/tmp/filicon-mcp-resource-template-related-v1.log` 因 Swift 不接受非字元測試字面量而編譯失敗，改為執行期建立後通過；`/tmp/filicon-mcp-uri-corpus-integrated-v1.log` 驗證完整 270 項 URI 範本案例。七語各 1,985 keys／0 missing；七種語言的窄版畫面已隔離渲染並檢視，韓文值類型的錯誤舊翻譯已改為獨立文案。截圖位於 `.build/validation/mcp-resource-template/`；這不取代真人無障礙驗收。

最後 `/tmp/filicon-mcp-resource-template-related-v5.log` 的 372 項 MCP XCTest、24 項核心與 64 項 App Swift Testing 通過；`/tmp/filicon-mcp-resource-template-full.log` 完整串行回歸 exit 0：562 項 XCTest 無失敗，3,055 項 Swift Testing 中 7 項略過且無失敗。Release 建置 `/tmp/filicon-mcp-resource-template-release.log`、未簽署 Xcode Debug 建置 `/tmp/filicon-mcp-resource-template-native.log` 與隔離 Debug 套件 `/tmp/filicon-mcp-resource-template-package.log` 均成功；套件檢查四個執行檔、app／XPC entitlements、離線資源、deep strict 臨時簽章及七語新文案。未啟動 App、未提交／push／部署，也未更動真實帳號或憑證。正式簽署、公證、乾淨安裝、真人無障礙及真實服務仍未完成，整體專案不可視為已正式上線。

## MCP 內容加入直接對話草稿（2026-11-10）

直接對話編輯區可選擇已啟用且允許瀏覽的 MCP 伺服器帳號，使用原有資源、範本與提示視窗先行讀取及預覽。使用者主動加入時，資源內容或完整提示結果連同伺服器、帳號與資源 URI／提示名稱，以 JSON 附加在目前草稿；此動作不送出訊息。提示的角色與媒體仍是單一使用者訊息內的 JSON，不偽裝成已發生的多角色對話。二進位資源除可作 Base64 JSON 外，亦可在內容類型與所選模型允許時，將原始位元組經既有配額、內容儲存及附件草稿索引加入為檔案；草稿同時寫入來源 URI 與附件識別資訊。實際檔案類型支援仍取決於供應商。

瀏覽工作階段綁定原對話、帳號世代、草稿切換世代與 agent 綁定；寫入時重驗設定版本及權限。附件暫存期間若切換對話、重新整理內容、關閉視窗、切換帳號或撤銷權限，放棄暫存／草稿索引，不寫入任何新對話。重複內容不重複附加。來源文字沿既有草稿儲存機制非同步保存，附件索引則沿既有生命週期保存；這並非跨兩者的單一耐崩潰交易。

隔離定向測試涵蓋草稿持久化、模型能力、原始位元組、附件索引、重複加入、七種匯入競態與實際送入離線假模型的內容；設定視窗不能自行寫入對話。英文與繁中畫面以隔離 hosting view 渲染並檢視，七語各 1,999 keys／0 missing。完整回歸曾因舊版 loopback 測試的 Foundation 同步子程序等待卡住而中止；已移除該測試清理中的無限同步等待，並重新執行回歸。沒有啟動使用者 App、連接真實服務或操作真實帳號。

直接對話仍不支援將提示結果的各角色／媒體原生展開成多輪對話；群組及其他編輯器的 MCP 接入、資源／提示更新訂閱、真實服務驗收、正式簽署、公證、乾淨安裝及真人無障礙驗收仍未完成，整體尚不可視為可正式上線。

## 自動化費用防護選項的交易重入（2026-11-10）

完整回歸發現直接對話的費用防護選項可能在已持有 canonical 未讀狀態交易時，再次讀取同一狀態；程序採樣顯示同一呼叫鏈巢狀進入 SQLite transaction 並等待 busy handler。套用選項只需要已保存的防護欄位，現改用交易內的已保存值，避免重入；未讀數及執行次數仍由既有來源在讀取防護狀態時重新計算。各選項的授權、排程及持久化邊界未放寬。

隔離真實 SQLite 的對話整合測試已涵蓋 keep、pause、neverAsk、resume、stayPaused 五種選項以及帳號／對話擁有權與失效保護；連同 MCP 資源瀏覽測試，`/tmp/filicon-mcp-draft-focused-v9.log` 的 83 項 Swift Testing 通過。完整回歸及建置結果以後續記錄為準。

最終程式碼的完整串行回歸 `/tmp/filicon-mcp-draft-full-v3.log` exit 0：562 項 XCTest 無失敗；3,061 項 Swift Testing 中 7 項略過且無失敗。費用防護五個選項及 MCP 附件匯入七種失效情境均在完整回歸通過。Release 建置 `/tmp/filicon-mcp-draft-release.log`、未簽署 Xcode Debug 建置 `/tmp/filicon-mcp-draft-native.log` 成功。隔離 Debug 套件 `/tmp/filicon-mcp-draft-package.log` 驗證四個執行檔、app／XPC entitlements、離線資源與 deep strict 臨時簽章，七種語言的套件資源與來源檔逐位元相符；未啟動該套件。對話刪除、重新綁定、隱藏或模型切換會同步關閉原 MCP 工作階段，避免變更後還原時舊操作復活。未提交、push、部署或更動真實帳號／憑證。

## MCP 提示展開為直接對話回合（2026-11-10）

本節補上前節的多角色提示缺口。[MCP 提示規格](https://modelcontextprotocol.io/specification/2025-11-25/server/prompts)定義由使用者選取提示，其訊息角色可為 user 或 assistant，內容可包含文字、圖片、音訊、內嵌資源或資源連結。直接對話的 MCP 視窗現在允許使用者主動將整組提示寫成有序對話回合；不自動呼叫模型，原草稿保留。每個回合保存來源伺服器、帳號、提示名稱、原內容及順序，畫面標明來源與角色，避免把伺服器提供的 assistant 範例誤認為模型產生的回答。結果描述保存在第一個回合。文字完整保存；圖片、音訊與可支援的二進位資源保存原始位元組為附件。內嵌文字資源以保留 URI 的 JSON 文字呈現，資源連結保留為 JSON 文字，不自動開啟或讀取其 URI。模型與供應商仍可能不接受某些角色／媒體組合；未知或不支援的內容在匯入前明確拒絕，並非靜默丟棄。結果最多 1,000 則、編碼後四 MiB；超過 100,000 字元的畫面預覽會標明匯入仍包含完整內容。

整組回合在單一 SQLite 交易中追加，提交時比較完整 canonical 對話、唯一綁定與 incarnation；視窗／內容、帳號、對話、模型清單、並行工作或本機對話變動的圍欄可在提交前撤銷。媒體先經既有配額與附件生命週期暫存；對話落盤後建立參照，失敗時保留暫存並提示復原，啟動時先依已保存對話補建參照。對話交易、附件索引、配額及 transcript 副本不是單一跨儲存交易；若提交後回報失敗，會讀取權威 SQLite 確認產物，無法確認時保留暫存並要求先檢查對話。伺服器內容的來源卡片亦使其不進入只接受純真人訊息的模型反應目錄。

完整歷史載入現在重新讀取 canonical 資料，依既有錨點合併較舊與其他視窗新加的訊息，保留本機編輯／刪除；其他視窗改變綁定或隱藏狀態則拒絕合併；本機尚未保存的綁定變更可在權威狀態仍等於已知原值時保留。其他視窗的舊保存不得清掉已確認的短網址；若新訊息重用它看不到的訊息或已刪除訊息所保留的短網址，保存明確報錯並保留草稿，不呼叫模型。這些保護不聲稱跨進程操作恰好一次。

隔離測試涵蓋多角色、圖片／音訊／PDF 原始位元組、完整來源 JSON、長文字、五種供應商轉換器的角色及圖片線路、Gemini 音訊／PDF 線路、十種提交前撤銷、不同帳號、持久化與啟動復原、SQL 回滾、副本故障、提交後的本機訊息順序、跨視窗歷史刷新及短網址衝突。英語與繁中提示視窗及對話來源標籤以隔離 hosting view 渲染；七語各 2,015 keys／0 missing。這些是本機假伺服器、假供應商與 URLProtocol 證據，不代表實際服務、真人無障礙、正式簽署、公證或乾淨安裝已驗收。群組及其他編輯器的 MCP 接入、資源／提示更新訂閱仍未完成，整體仍不可視為已正式上線。

首次完整回歸 `/tmp/filicon-mcp-turns-full-v1.log` 發現歷史刷新把本機尚未保存的綁定變更當成外部改綁，使直接對話送出失敗；該次執行因此中止，不能計為通過。已根據載入時已知的權威綁定及隱藏狀態區分本機與外部變更，並於載入期間檢查本機狀態；`/tmp/filicon-mcp-turns-repair-focused-v1.log` 的 82 項相關 Swift Testing 通過，包括正常直接對話、外部跨帳號／同帳號改綁、解除綁定、隱藏及本機未保存綁定。完整回歸與最終建置以後續記錄為準。

修正後最終完整串行回歸 `/tmp/filicon-mcp-turns-full-v2.log` exit 0：562 項 XCTest 無失敗；3,086 項 Swift Testing 中 7 項略過且無失敗。Release 建置 `/tmp/filicon-mcp-turns-release-v2.log` 與未簽署 Xcode Debug 建置 `/tmp/filicon-mcp-turns-native-v2.log` 成功。隔離 Debug 套件 `/tmp/filicon-mcp-turns-package-v2.log` 驗證四個執行檔、app／XPC entitlements、離線資源及 deep strict 臨時簽章；七語套件文案與來源逐位元相符。未啟動 App、未提交／push／部署，也未使用真實帳號、憑證或外部供應商。提示原始內容及附件位元組分別保存，受既有單筆儲存配額限制，接近上限的結果可能明確被拒絕。正式簽署、公證、乾淨安裝、真人無障礙與真實服務驗收仍未完成。

## 直接對話送出時的跨視窗歸屬競態（2026-11-10）

上一節的歷史刷新後，其他視窗仍可能在送出保存之前改綁或隱藏對話。隔離測試 `/tmp/filicon-send-ownership-red.log` 重現同帳號改綁、跨帳號改綁及隱藏均被舊視窗覆蓋，模型亦收到訊息。現在直接對話送出在刷新時捕捉權威綁定及隱藏狀態，於同一 SQLite 交易內檢查後才寫入；不符時保留草稿、顯示錯誤且不呼叫模型。沒有現存資料的新對話另以不存在作條件，允許本機尚未保存的綁定變更。這是提交當下狀態比較，不保證偵測其他程序已改變再還原的 ABA，也不保證提交後外部狀態不再改變。

`/tmp/filicon-send-ownership-focused-v1.log` 的唯一失敗為時間戳測試比較未落盤值與 SQLite 往返值的次微秒差異；v2 的三個斷言錯將繁中本地化訊息當英文，兩輪均不計為通過。最終 `/tmp/filicon-send-ownership-focused-v3.log` 的 85 項相關 Swift Testing 通過，涵蓋送出與草稿、外部解除／同帳號及跨帳號改綁／隱藏、新對話、未保存的本機綁定與既有直接對話及頻道。七語各 2,016 keys／0 missing。完整回歸與建置結果以後續紀錄為準。

最終 `/tmp/filicon-send-ownership-full-v1.log` 完整串行回歸 exit 0：562 項 XCTest 無失敗，3,089 項 Swift Testing 中 7 項略過且無失敗。Release `/tmp/filicon-send-ownership-release.log`、未簽署 Xcode Debug `/tmp/filicon-send-ownership-native.log` 與隔離 Debug 套件 `/tmp/filicon-send-ownership-package.log` 均成功；套件驗證四個執行檔、app／XPC entitlements、離線資源與 deep strict 臨時簽章，七語套件文案與來源逐位元相符。未啟動 App、未提交／push／部署，也未使用真實帳號或外部供應商。保存期間同一視窗的本機綁定／模型變動與取消交錯尚需進一步核驗，不能由跨視窗測試推論其已涵蓋；MCP 清單與資源更新通知、真實服務、真人無障礙、正式簽署、公證及乾淨安裝仍未完成。

## 直接對話送出準備期間的本機撤銷（2026-11-10）

隔離測試 `/tmp/filicon-local-send-fence-red.log` 重現送出準備仍在配額保留時，同一視窗修改綁定、隱藏、供應商、模型或推理設定，或按停止，舊輸入仍可能被保存或交給模型。現在送出準備有獨立的同步撤銷圍欄：上述變動（包含改變後還原）、停止、帳號轉換或刪除會阻止尚未提交的 SQLite 寫入；寫入後、交給模型之前也會重驗。已提交的使用者訊息保留，不能當成未提交而恢復成重複草稿。一般標題變更不會單獨中斷送出。

`/tmp/filicon-local-send-fence-settings-v1.log` 進一步重現設定變更自己的背景保存會把暫存回合一起寫入，即使原送出已被撤銷。現在其他對話／卡片保存會等該送出準備完成或回復後再取得當前快照；等待不延伸至模型回覆。準備本身的提交及必要回滾不等待自己。`/tmp/filicon-local-send-barrier-focused-v2.log` 的四項測試共 19 組情境通過，涵蓋送出前變更、ABA、停止、無關標題編輯、提交後撤銷、同時排入保存、真正的隱藏／切換模型、問題卡片與標題；既存的使用者訊息不重複。這不保證模型已收到的請求可以撤回，也不宣稱已解決其他進程的 ABA。

`/tmp/filicon-local-send-fence-related-v1.log` 在加入等待機制之前的 216 項相關 Swift Testing 通過。後續 `/tmp/filicon-local-send-fence-related-v2.log` 執行時系統回報螢幕鎖定，部分受保護測試檔案報 Operation not permitted，該輪不計為通過；完整回歸、等待機制的擴大測試與建置以後續紀錄為準。七語各 2,016 keys／0 missing。

最後程式的 Release `/tmp/filicon-local-send-barrier-release.log` 與未簽署 Xcode Debug `/tmp/filicon-local-send-barrier-native.log` 建置成功；隔離 Debug 套件 `/tmp/filicon-local-send-barrier-package.log` 驗證四個執行檔、app／XPC entitlements、離線資源及 deep strict 臨時簽章，七語套件文案與來源逐位元相符。完整回歸與等待機制加入後的廣泛整合測試尚未完成：`CGSessionCopyCurrentDictionary` 回報鎖屏，上一輪多處受保護檔案無法讀取，須在解鎖後重跑；不以定向通過或建置成功代替完整回歸。未啟動 App、未提交／push／部署，也未使用真實帳號或外部服務。

追加隔離驗證 `/tmp/filicon-send-barrier-isolation-v1.log` 兩項測試通過：某對話送出準備暫停時，其他對話仍可完成保存；同一對話的等待中保存遇到刪除時，不會重建對話或讓暫存訊息復活。系統再次確認仍處鎖屏，這些案例不取代需讀取受保護檔案的完整回歸。

追加 `/tmp/filicon-send-barrier-durable-v1.log`：已提交後撤銷的四種情境，重新載入仍保留一次使用者訊息，助理回合持久化為失敗。`/tmp/filicon-send-barrier-attachments-v2.log`：停止／切換模型各在提交前、後四種情境下，草稿或已提交附件及原始位元組均可在重新載入後取得。`/tmp/filicon-send-barrier-draft-v1.log`：送出時另輸入的新草稿保留，未提交的原文保存為可恢復草稿，重新載入後均存在。這些是隔離定向測試；完整串行回歸與廣泛整合測試仍待解除鎖屏後執行。

## 送出準備期間的模型目錄變更（2026-11-10）

`/tmp/filicon-send-model-catalog-red.log` 重現：包含圖片的直接對話在尚未提交時，模型目錄移除所選模型、撤銷圖片能力或改變後還原，舊輸入仍可能送到模型。現在對已知所選模型捕捉能力，目錄刷新或可觀察的列表更新若移除模型或變更能力，即同步撤銷使用該供應商及模型的送出準備；其他模型及供應商的改動不會單獨撤銷。不同對話刷新同一供應商目錄也會檢查原本的背景送出。這不能撤回已交接給模型的請求，也不表示無法觀察的服務端變更一定能偵測。

`/tmp/filicon-send-model-catalog-focused-v2.log` 有附件測試逾時，執行期間系統回報鎖屏；不能證實所有逾時的原因。`/tmp/filicon-send-model-catalog-diagnostic.log` 的一項模擬在空目錄下啟動送出，但介面本來就拒絕空目錄，因此無法形成要測的競態；已改成可實際發生的情境。`/tmp/filicon-send-model-catalog-focused-v4.log` 的四項測試共 14 組情境通過，涵蓋移除、能力變更及 ABA、其他模型／供應商、同一與不同對話的實際刷新、資料已提交後撤銷，以及推理能力重置時保存等待不會卡住或帶入暫存訊息。以上為隔離假供應商，實際服務仍需驗收；廣泛整合、完整回歸與最終建置以後續記錄為準。

`/tmp/filicon-send-model-catalog-related-v1.log` 的 229 項相關 Swift Testing 通過。首次完整回歸 `/tmp/filicon-send-model-catalog-full-v1.log` 在頻道送出失敗後停滯；程序取樣及 `/tmp/filicon-send-model-catalog-concurrency.txt` 顯示 `retireInitialHumanSend` 在其自身尚未完成的準備圍欄上等待。該輪由操作者中止，不計為通過。已將原準備識別傳入自身回滾的保存路徑；`/tmp/filicon-send-preparation-rollback-focused-v1.log` 通過原始重現及 24 組頻道保存失敗／取消情境，亦涵蓋設定保存與模型刷新。修正後完整回歸與建置以後續紀錄為準。

修正後 `/tmp/filicon-send-model-catalog-full-v2.log` 完整串行回歸 exit 0：562 項 XCTest 無失敗；3,100 項 Swift Testing 中 7 項略過且無失敗。先前卡住的頻道回滾案例及其 24 組相關情境亦在該輪通過。`/tmp/filicon-send-model-catalog-release-v2.log` 的 Release、`/tmp/filicon-send-model-catalog-native-v2.log` 的未簽署 Xcode Debug 及 `/tmp/filicon-send-model-catalog-package-v2.log` 的隔離 Debug 套件均成功；套件驗證四個執行檔、app／XPC entitlements、離線資源及 deep strict 臨時簽章，七語各 2,016 keys／0 missing，套件文案與來源逐位元相符。測試期間使用 `caffeinate` 暫時防止閒置睡眠，隨測試結束；未啟動 App、未提交／push／部署，也未使用真實帳號或外部供應商。完整功能與正式上線仍未完成：MCP 資源／提示更新通知、真實服務及真人無障礙驗收、正式簽署、公證與乾淨安裝仍需完成。

## MCP 連線退休與瀏覽內容使用（2026-11-10）

`/tmp/filicon-mcp-content-retirement-red.log` 重現：MCP 連線同步退休後、背景目錄變更通知抵達視窗之前，舊資源或提示仍可加入草稿。現於取得內容後保留原服務租約及傳輸退休圍欄；資源／提示 JSON 草稿修改、附件草稿發布與提示多角色資料庫提交均在相同授權下檢查，退休先於交接時不發布舊內容。附件暫存期間退休會放棄草稿索引；已完成的內容或遠端請求不能因此撤回。沒有提供退休圍欄的自訂連線，只能依賴其服務租約及它實際提供的失效訊號，不宣稱可以偵測未知的網路變動。

`/tmp/filicon-mcp-content-retirement-focused-v1.log` 的 62 項 MCP 瀏覽 Swift Testing 通過，包含同步退休後草稿、附件暫存期間退休、提示交易前退休，以及既有瀏覽與送出回歸。完整串行回歸 `/tmp/filicon-mcp-content-retirement-full-v1.log` exit 0：562 項 XCTest 無失敗，3,103 項 Swift Testing 中 7 項略過且無失敗。Release `/tmp/filicon-mcp-content-retirement-release.log`、未簽署 Xcode Debug `/tmp/filicon-mcp-content-retirement-native.log`、隔離 Debug 套件 `/tmp/filicon-mcp-content-retirement-package.log` 均成功；驗證四個執行檔、app／XPC entitlements、離線資源與 deep strict 臨時簽章，七語各 2,016 keys／0 missing，套件文案與來源逐位元相符。未啟動 App、未提交／push／部署，未使用真實帳號或外部供應商。

本節建立連線退休的同步邊界，不代表已實作資源或提示清單變更通知、單一資源更新訂閱或自動刷新。那些協定能力、真實服務與真人無障礙驗收、正式簽署、公證及乾淨安裝仍未完成，整體不可視為已可正式上線。


## MCP 資源與提示清單變更通知（2026-11-10）

資源、資源範本及提示清單接收 list_changed 後，以各類獨立的同步圍欄使先前清單和已檢視內容失效；目前顯示的類別會合併短時間內的通知再刷新，其他類別不受清空。資源／提示取得、參數補全及文字、附件或多角色對話提交沿用原帳號、連線與清單授權，通知先於提交時不使用過期內容。舊版 stdio、streamable HTTP 獨立事件流及 2024 HTTP＋SSE 接收未經訂閱的清單通知；2026 stdio／HTTP 對宣告能力的類別使用 subscriptions/listen，驗證確認訊息和訂閱識別，並只接受伺服器確認的通知類別。伺服器未確認的類別不保證即時更新，仍可手動刷新。串流 callback 已處理的通知不在解析最終回應時重播。

隔離測試包含 stdio 子程序、URLSession／URLProtocol 舊版 SSE、HTTP 獨立流及新版訂閱 fixture，檢驗不同類別隔離、取消、內容提交與串流重播競態。聚焦測試第一輪 `/tmp/filicon-mcp-list-updates-focused-v3.log` 的獨立流 fixture 因未實作新版 discover 而失敗，改為透過該 fixture 的舊版初始化入口驗證後，`/tmp/filicon-mcp-list-updates-focused-v4.log` 的三項修正案例通過；前輪 `/tmp/filicon-mcp-list-updates-focused-v2.log` 的新版訂閱、stdio 與畫面同步撤銷案例通過。最終完整串行回歸 `/tmp/filicon-mcp-list-updates-full-v1.log` exit 0：570 項 XCTest、3,106 項 Swift Testing，無失敗，7 項依條件略過。Release `/tmp/filicon-mcp-list-updates-release.log`、未簽署原生 Debug `/tmp/filicon-mcp-list-updates-native.log` 及隔離 Debug 套件 `/tmp/filicon-mcp-list-updates-package.log` 均成功；套件驗證四個執行檔、app／XPC entitlements、離線資源、deep strict 臨時簽章，七語各 2,017 keys／0 missing 且套件與來源逐位元一致。測試期間使用 caffeinate；未啟動使用者 App、提交、push、部署或操作真實帳號／憑證。

本節僅完成清單變更通知，單一資源的 subscribe／updated 尚未實作；無法代表未確認訂閱的伺服器會即時通知。真實 MCP 服務、真人無障礙、正式簽署、公證與乾淨安裝仍未驗收，整體尚不可視為已正式上線。


## MCP 單一資源更新監看（2026-11-10）

資源讀取前依伺服器能力建立所選 URI 的監看；同一連線上的多個消費者共用訂閱，最後一位離開才解除。舊版使用 resources/subscribe 和 resources/unsubscribe；新版使用獨立的 subscriptions/listen，以訂閱 ID 與伺服器確認的 URI 子集關聯事件。若伺服器未宣告或未確認監看，仍可手動讀取，但不保證即時更新。事件到達後同步撤銷該 URI 的既有結果授權，畫面清除內容並要求重新讀取；其他 URI 不受影響。此圍欄同時保護文字草稿與附件暫存提交，資源更新先於互動回覆或本地提交時不發布舊結果。新版 stdio 對已取消的訂閱只容許丟棄相符 URI 的遲到更新，其他類型的冒用通知會使連線失效。清單變更和連線退休的既有圍欄仍然適用。

聚焦測試 `/tmp/filicon-resource-watch-focused-v10.log` 通過，涵蓋共用、最後解除、排隊加入後取消、關閉連線後遲到回覆、伺服器未確認、不同 URI、互動讀取及附件暫存。真實 stdio 子程序和預設 URLSession 配合隔離 URLProtocol 測試 2024 HTTP＋SSE、2025 stdio 及 2026 HTTP／stdio，沒有使用真實外部服務。先前 `/tmp/filicon-resource-watch-focused-v1.log` 為 actor 隔離編譯失敗；`/tmp/filicon-resource-watch-focused-v5.log` 中舊 SSE fixture 因能力清單漏宣告原有工具而失敗，修正後通過。英文與繁中更新提示已渲染並目視檢查，截圖位於 `.build/validation/mcp-resource-watch/`。

`/tmp/filicon-resource-watch-full-v1.log` 在最後共用訂閱授權修正前開始，雖然通過，不作為最終程式的回歸證據。最終 `/tmp/filicon-resource-watch-full-v2.log` exit 0：585 項 XCTest 及 3,111 項 Swift Testing 無失敗，其中 7 項依條件略過。Release `/tmp/filicon-resource-watch-release.log`、未簽署原生 Debug `/tmp/filicon-resource-watch-native-v2.log` 與隔離 Debug 套件 `/tmp/filicon-resource-watch-package.log` 均成功；套件驗證四個執行檔、app／XPC entitlements、離線資源與 deep strict 臨時簽章。七語各 2,018 keys／0 missing，套件文案與來源逐位元一致。未啟動使用者 App、提交、push、部署，亦未使用真實帳號或憑證。

邊界：監看的是選取的請求 URI；一次讀取若回傳不同 URI 的多項內容，這些其他 URI 尚未分別訂閱，不能保證其各自更新會撤銷結果。舊版 streamable HTTP 若伺服器不提供獨立事件流，也不能保證閒置期間會收到更新；未確認新版訂閱的伺服器同樣只能手動重讀。取消尚在啟動中的新版 stdio 訂閱可能使共用連線退休，需後續改善。真實服務、真人無障礙、正式簽署、公證與乾淨安裝仍未驗收，整體尚不可視為已正式上線。


## MCP 多資源結果的更新監看（2026-11-10）

依 [MCP resources 規格](https://modelcontextprotocol.io/specification/2026-07-28/server/resources)，一次讀取可以回傳多個 URI。此前只監看請求 URI：`/tmp/filicon-mcp-child-watch-red.log` 重現子資源變更後仍能使用舊內容。現在先監看請求 URI，讀取後對新發現的各 URI 建立監看，再重新讀取以避開初次讀取與訂閱之間的空窗；每次重新讀取都保留原帳號、連線、清單與各 URI 圍欄。變更後的成員清單會解除已不在結果中的監看，重複 URI 共用一個監看；任何目前受監看的 URI 更新都撤銷整份已檢視結果及其草稿／附件提交。重新確認期間顯示提示，伺服器可能再次要求使用者輸入。

單次結果最多同時監看 64 個 URI，最多確認 8 次，以免不斷變動的伺服器造成無界請求。若伺服器不支援或未確認部分監看、URI 過長，或超出上限，仍可查看結果，但會顯示部分資源無法監看、使用前應重新讀取的提示；授權失敗等其他錯誤仍會顯示，不被偽裝成成功。超出監看範圍的資源不保證即時失效。

`/tmp/filicon-mcp-child-watch-focused-v3.log` 通過子 URI 時序、重複及變動成員、監看上限、部分拒絕、授權錯誤、互動與附件暫存案例；`/tmp/filicon-mcp-child-watch-focused-v4.log` 使用本機 stdio 假伺服器，驗證 2025 與 2026 實際連線由訂閱、重讀到子資源更新撤銷的整條瀏覽路徑。較早 `/tmp/filicon-mcp-child-watch-related-v1.log` 的 80 項瀏覽測試及相關 MCP 傳輸回歸通過。英文與繁中「重新確認」和「監看不完整」畫面已渲染、目視檢查，圖檔位於 `.build/validation/mcp-child-monitor/`。

最終完整串行回歸 `/tmp/filicon-mcp-child-watch-full-v1.log` exit 0：585 項 XCTest、3,124 項 Swift Testing 無失敗，7 項依條件略過。Release `/tmp/filicon-mcp-child-watch-release.log`、未簽署原生 Debug `/tmp/filicon-mcp-child-watch-native.log` 與隔離 Debug 套件 `/tmp/filicon-mcp-child-watch-package.log` 均成功；檢查四個執行檔、app／XPC entitlements、離線資源及 deep strict 臨時簽章，七語各 2,020 keys／0 missing，套件與來源逐位元一致。未啟動使用者 App、提交、push、部署或使用真實帳號／外部供應商。

舊版 streamable HTTP 未提供獨立事件流時的閒置通知，以及取消啟動中新版 stdio 訂閱可能使共用連線退休，仍需處理。真實服務、真人無障礙、正式簽署、公證與乾淨安裝仍未驗收；整體尚不可視為已正式上線。


## MCP 閒置事件流的監看狀態與斷線邊界（2026-11-10）

[2025 傳輸規格](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports) 允許伺服器對獨立事件流回傳 405，且重連後的事件重播是選用能力。此前即使流不可用仍可能將資源標示為已監看；`/tmp/filicon-mcp-idle-stream-red.log` 重現此問題。現在舊版 HTTP 流連上、斷線與重連時會同步撤銷原資源／提示清單及資源監看授權，重連自動刷新；流不可用時不建立可靠監看，畫面顯示清單與資源無法即時監看的提示，仍可手動刷新和讀取。遲到的舊連線回呼不影響新連線。自訂載入器須明確符合完整生命週期回呼契約才能宣稱可靠監看；舊載入器仍可收通知，但不會誤報。新版連線也只在伺服器確認對應清單通知時顯示可監看。

最終聚焦測試 `/tmp/filicon-mcp-idle-stream-focused-v9.log` 通過，涵蓋 405、預設 URLSession 的同步斷線撤銷、遲到回呼、監看啟動競態、未提供完整生命週期的載入器，以及瀏覽器斷線後阻止舊內容加入草稿和延遲連線後自動刷新。新版部分確認與服務租約重試亦在 `/tmp/filicon-mcp-idle-stream-focused-v5.log` 通過；之前 `/tmp/filicon-mcp-idle-stream-focused-v4.log` 的畫面測試在測試視窗已關閉後才操作草稿而失敗，已修正測試順序。英文及繁中警示畫面已渲染、目視檢查，截圖位於 `.build/validation/mcp-idle-stream/`。

最終完整串行回歸 `/tmp/filicon-mcp-idle-stream-full-v2.log` exit 0：596 項 XCTest、3,127 項 Swift Testing 無失敗，7 項依條件略過。較早 `/tmp/filicon-mcp-idle-stream-full-v1.log` 開始於載入器能力標記修正之前，不作為最終程式的回歸證據。最終 Release `/tmp/filicon-mcp-idle-stream-release-v2.log`、未簽署原生 Debug `/tmp/filicon-mcp-idle-stream-native-v2.log` 及隔離 Debug 套件 `/tmp/filicon-mcp-idle-stream-package.log` 均成功；套件驗證四個執行檔、app／XPC entitlements、離線資源及 deep strict 臨時簽章。七語各 2,021 keys／0 missing，套件文案與來源逐位元一致。測試期間使用 caffeinate；未啟動使用者 App、提交、push、部署或使用真實帳號／外部供應商。

此修正涵蓋資源與提示；舊版事件流中斷或不可用時，若伺服器的工具目錄可變且通知遺失，既有工具目錄仍可能過期，需後續處理。沒有獨立事件流或未確認訂閱時，無法保證即時更新；取消啟動中的新版 stdio 訂閱仍可能使共用連線退休。資源監看仍受每次 64 個 URI 和最多 8 次重新確認的限制。真實服務、真人無障礙、正式簽署、公證與乾淨安裝尚未驗收，整體尚不可視為已正式上線。


## MCP 工具目錄在通知空窗的授權（2026-11-10）

`/tmp/filicon-mcp-tool-gap-red-v2.log` 使用隔離 HTTP 假伺服器重現兩個問題：獨立事件流斷線後，已審核的舊工具仍可送出；伺服器以 405 拒絕事件流後，工具定義變更也未被檢查。現在對宣告可變或能力未知的工具目錄捕捉同步圍欄，事件流連接與斷線時撤銷舊目錄及待送工具；服務背景退休舊租約並重新探索，更新審核版本。取得目錄期間若監看邊界變動，最多重試四次。舊審核的版本檢查、互動回覆與實際工具送出都受原目錄圍欄保護。

對沒有可靠事件流的連線，在每次工具執行前重新讀取並比對整份已解析工具目錄，包括描述、輸入結構和註記；發現差異時不送出，退休目錄並要求新審核；沒有差異仍可執行。此比對使用原呼叫授權，取消或斷線先於交接時不得送出。新版伺服器若未確認所要求的工具清單通知，既有實作會拒絕該連線，不提供未監看的工具目錄。

`/tmp/filicon-mcp-tool-gap-related-v5.log` 的 100 項相關 XCTest 通過，涵蓋事件流斷線和送出交接競態、405 下定義變更與不變、取消比對、變更後重新探索及舊審核失效、初次探索時事件流遲到、新版僅確認其他通知而拒絕工具目錄，並驗證既有 HTTP 標頭、stdio 與服務協調。較早 `/tmp/filicon-mcp-tool-gap-red.log` 的 fixture JSON 錯誤與 `/tmp/filicon-mcp-tool-gap-related-v2.log` 將新版拒絕部分確認誤認為允許的測試假設，皆已修正；`/tmp/filicon-mcp-tool-gap-focused-v2.log` 則是變數名稱編譯錯誤，不能作通過證據。

`/tmp/filicon-mcp-tool-gap-unknown-red.log` 另重現舊伺服器完全省略 capabilities 時，程式仍容許列出工具卻誤以為目錄不可變。最終版將能力缺失或格式不明視為可能變動，沒有可靠事件流時同樣在執行前比對；明確未宣告工具或明確表示目錄不變時保留其原本行為。上述最終相關測試包括此情境。

最終完整串行回歸 `/tmp/filicon-mcp-tool-gap-full-v2.log` exit 0：605 項 XCTest 與 3,127 項 Swift Testing 無失敗，7 項依條件略過。較早 `/tmp/filicon-mcp-tool-gap-full.log` 在能力未知修正之前開始，雖然通過，不作為最終程式的證據。最終 Release `/tmp/filicon-mcp-tool-gap-release-v2.log`、未簽署原生 Debug `/tmp/filicon-mcp-tool-gap-native-v2.log` 及隔離 Debug 套件 `/tmp/filicon-mcp-tool-gap-package.log` 均成功；套件檢查四個執行檔、app／XPC entitlements、離線資源及 deep strict 臨時簽章。七語各 2,021 keys／0 missing，套件文案與來源逐位元一致。測試期間使用 caffeinate；未啟動使用者 App、提交、push、部署或使用真實帳號／外部供應商。

無可靠事件流時的執行前比對不能偵測伺服器在比對完成後、工具請求交接前再次變更，也不能證明兩次比對之間未曾改變後還原；此協定條件下不保證即時監看。取消啟動中的新版 stdio 訂閱仍可能使共用連線退休。真實服務、真人無障礙、正式簽署、公證與乾淨安裝尚未驗收；整體尚不可視為已正式上線。


## MCP stdio 資源訂閱啟動期間取消（2026-11-11）

[2026 stdio 規格](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/stdio) 使用共用逐行通道，取消已送出的請求須以其識別碼傳送通知。`/tmp/filicon-stdio-cancel-red.log` 以本機 stdio 假伺服器重現：資源訂閱已送出、仍等待確認時取消，會使整條連線退休，連帶撤銷其他資源監看。

現在訂閱在啟動時使用獨立授權圍欄並記錄實際寫入交接。取消發生於交接前，不送出訂閱或無對象的取消通知；若請求已送出並在等待確認，會移入既有有界退休表並送出該識別碼的取消通知，保留其他監看。可能在通道上遲到的確認仍須通過原訂閱識別碼及 URI 子集驗證；不相符的通知仍會使連線失效。寫入器以個別寫入識別碼處理取消，避免已完成或排隊寫入的取消關閉另一項寫入。若取消發生在一行實際寫入途中，仍須關閉可能含不完整訊息的共用管線，避免後續訊息混入該行；已交接的遠端效果不能撤回。

`/tmp/filicon-stdio-cancel-related-v4.log` 的 120 項相關 XCTest 通過，包含等待確認時取消仍保留既有監看及新監看、合法遲到確認、外來 URI 的遲到確認及確認前更新遭拒、未交接不發取消、10 秒確認逾時後連線仍可使用、排隊寫入取消、既有 stdio 中途寫入與其他傳輸回歸。先前聚焦測試 `/tmp/filicon-stdio-cancel-focused-v1.log` 已通過原始重現。以上均使用本機隔離假伺服器。

最終完整串行回歸 `/tmp/filicon-stdio-cancel-full-v2.log` exit 0：611 項 XCTest 與 3,127 項 Swift Testing 無失敗，7 項依條件略過。較早 `/tmp/filicon-stdio-cancel-full.log` 在補上取消後確認與更新順序檢查前開始，因此主動中止，不作為最終回歸證據。最終 Release `/tmp/filicon-stdio-cancel-release.log`、未簽署原生 Debug `/tmp/filicon-stdio-cancel-native-v2.log` 及隔離 Debug 套件 `/tmp/filicon-stdio-cancel-package.log` 均成功；套件檢查四個執行檔、app／XPC entitlements、離線資源及 deep strict 臨時簽章。七語各 2,021 keys／0 missing，套件文案與來源逐位元一致。測試期間使用 caffeinate；未啟動使用者 App、提交、push、部署或使用真實帳號／外部供應商。

寫入中取消仍可能為保持逐行訊息完整而退休連線；無可靠事件流的工具定義比對仍有交接前空窗。真實服務、真人無障礙、正式簽署、公證與乾淨安裝尚未驗收；整體尚不可視為已正式上線。


## MCP 工具目錄完整比對與核准參數檢閱（2026-11-11）

`/tmp/filicon-mcp-catalog-metadata-red.log` 重現：無可靠事件流時，先前只比較已顯示的部分工具欄位；標題、輸出 schema、執行設定、擴充中繼資料，或被顯示清理折疊的描述變更，仍可沿用舊審核送出。現在對每個已解析工具 JSON 以排序鍵的序列化與 SHA-256 計算僅供本次連線使用的摘要，執行前連同原目錄比對；任何已解析欄位改變均需重新探索及審核，相同 JSON 的鍵順序不同不誤判。摘要不加入公開工具編碼或改變其原有 equality／hash 契約；不記錄原始工具內容。此比對不是原始 wire bytes 比對，JSON 數字精度及重複鍵受現有解析器限制。

`/tmp/filicon-mcp-approval-full-args-red.log` 重現核准卡在長字串、陣列及欄位後段靜默截斷。現在核准卡以有界捲動區呈現完整非敏感 JSON 參數，敏感欄位值維持遮蔽並在卡片明示；超過 4 MiB、100,000 節點或 64 層的呼叫在核准及送出前拒絕。顯示以 JSON 跳脫保留原值，並將雙向文字控制字元顯示為跳脫形式，避免重排畫面。使用者仍看不到被遮蔽的敏感值；不宣稱已審閱其內容。工具及表單仍受原授權和有效期約束。

畫面測試 `/tmp/filicon-mcp-approval-full-args-related-v1.log` 發現英文視窗沿用系統語言；核准卡現依視窗語系呈現標題、按鈕、風險與到期時間。英文與繁中長參數尾端及按鈕已以隔離 hosting view 擷取並目視，圖檔位於 `.build/validation/mcp-approval-full-args/`；未啟動使用者 App。真實 VoiceOver 操作仍待驗收。

最終聚焦 `/tmp/filicon-mcp-approval-full-args-related-v5.log` 的 109 項 XCTest、40 項 Swift Testing 通過，涵蓋額外工具欄位變更、JSON 鍵順序、公開 descriptor 編碼相容、長參數與敏感欄位、大小／深度／節點上限、方向控制字元往返、授權撤銷、英文與繁中實際捲動及七語文案。README 的 MCP 互動 stdio、資源通知及核准檢閱說明亦依現行實作更新。

最終完整串行回歸 `/tmp/filicon-mcp-review-full-v2.log` exit 0：614 項 XCTest 與 3,132 項 Swift Testing 無失敗，7 項依條件略過。`/tmp/filicon-mcp-review-full.log` 在加入明確的參數上限錯誤訊息前啟動，為避免混用版本而主動中止，不作最終證據。最終 Release `/tmp/filicon-mcp-review-release-v2.log`、未簽署原生 Debug `/tmp/filicon-mcp-review-native-v2.log` 及隔離 Debug 套件 `/tmp/filicon-mcp-review-package-v2.log` 成功；套件檢查四個執行檔、app／XPC entitlements、離線資源與 deep strict 臨時簽章。七語各 2,026 keys／0 missing，套件文案與來源逐位元一致。測試期間使用 caffeinate；未啟動使用者 App、提交、push、部署或使用真實帳號／外部供應商。

Teams 事件預設的已登入使用者限制仍缺可信帳號綁定，因此該條件不會執行；沒有把 webhook 簽章或 payload 身分欄位當成登入證明。工具無可靠事件流時仍不能保證比對後到交接前伺服器不再變更。真人無障礙、真實服務、正式簽署、公證與乾淨安裝尚未驗收，整體尚不可視為已正式上線。


## Teams Microsoft 身分查詢基礎（2026-11-11）

[Teams outgoing webhook](https://learn.microsoft.com/en-us/microsoftteams/platform/webhooks-and-connectors/how-to/add-outgoing-webhook) 的共用金鑰簽章不能單獨證明發送者已登入 Filicon。新增隔離的 Microsoft 身分查詢 actor：以租戶專屬 OAuth authorization code、PKCE S256、隨機 state 和迴圈位址回呼交換短效憑證，再使用 [Microsoft Graph /me](https://learn.microsoft.com/en-us/graph/api/user-get?view=graph-rest-1.0) 及 [organization](https://learn.microsoft.com/en-us/graph/api/organization-get) 核對使用者與租戶。只在記憶體保留短效身分結果，不持久化 access token；限制回覆大小、拒絕重新導向與重複回呼參數，取消、過期或帳號切換撤銷舊結果。

聚焦測試 `/tmp/filicon-teams-identity-focused-v3.log` 的 10 項 XCTest 使用隔離 URLProtocol，涵蓋 PKCE、固定目的地、惡意回覆、重複參數、取消、過期、重入與帳號切換；沒有連接外部服務或真實帳號。較早 `/tmp/filicon-teams-identity-focused-v1.log` 因測試替身未讀取 URLSession 轉成串流的 POST 本文而失敗，修正替身後通過。

**尚未整合**：此元件目前沒有接入 App 登入、帳號登出／切換、Teams webhook 驗簽後的可信入口、持久佇列或執行前重驗，也沒有登入畫面和錯誤文案本地化。事件 JSON 的自稱身分或 webhook HMAC 不能取代可信帳號綁定；既有 Teams 已登入使用者限制仍保持拒絕執行。後續需建立不可由事件 JSON 偽造的入口證明，將實際登入帳號、Graph 使用者和租戶與 webhook sender 綁定，並在入列和執行時處理撤銷、重啟、到期與帳號切換。租戶應用程式註冊與 loopback 回呼仍須依 [Microsoft 文件](https://learn.microsoft.com/en-us/entra/identity-platform/reply-url) 實際設定和驗證；目前未測試真實登入。此手寫 OAuth 流程仍需正式安全審查；真實服務、真人無障礙、正式簽署、公證及乾淨安裝尚未驗收，整體尚不可視為已正式上線。


最終完整串行回歸 `/tmp/filicon-teams-identity-full.log` exit 0：624 項 XCTest、3,132 項 Swift Testing 無失敗，7 項依條件略過。測試日誌含 Core Data XPC 診斷訊息，相關測試通過。Release `/tmp/filicon-teams-identity-release.log`、未簽署原生 Debug `/tmp/filicon-teams-identity-native.log` 和隔離 Debug 套件 `/tmp/filicon-teams-identity-package.log` 均成功；原生建置包含新元件。套件驗證四個執行檔、app／XPC entitlements、離線資源與 deep strict 臨時簽章；七語各 2,026 keys／0 missing，套件文案與來源逐位元一致。測試期間使用 caffeinate；未啟動使用者 App、提交、push、部署或使用真實帳號／外部服務。


## 驗簽入口到持久化交接的路由圍欄（2026-11-11）

先前入口在讀取金鑰及正規化後檢查路由，但等待 sink 期間路由可能被替換或刪除；App 的工作流程與自動化持久佇列沒有在各自寫入前再次核對入口。現在 controller 驗簽後建立只供單次 sink 呼叫使用、不可由事件 JSON 建立或編碼的入口憑據，綁定原始正規化事件、簽發 controller、路由與持久版本。App 將憑據接入兩個既有持久寫入圍欄：提交時在入口路由鎖內核對事件與版本，路由替換無法穿過同一交接；停止或重啟該 controller 的監聽會撤銷尚未提交的憑據。其他呼叫者仍可使用舊 EventSink API；只有選用驗證 sink 並在持久提交時使用該 controller 的 authority，才得到此圍欄。

`/tmp/filicon-ingress-admission-related-v5.log` 通過 10 項身分 XCTest 及 62 項相關 Swift Testing：包括不正確簽章、不同事件與 controller、憑據失效、路由同值替換、刪除後重建、停止監聽、持久寫入與路由替換的互斥。隔離 App 測試在真實簽章請求的工作流程讀取被阻塞時撤銷路由，確認沒有工作入列；自動化持久佇列亦測試四種路由變化及重開後重試。較早 `/tmp/filicon-ingress-admission-focused-v1.log` 在測試編譯期間修改來源而失敗；`/tmp/filicon-ingress-admission-related-v3.log` 因測試直接在 async 函式使用 semaphore wait 無法編譯，改用同步的非阻塞檢查後通過。

依 [Microsoft redirect URI 文件](https://learn.microsoft.com/en-us/entra/identity-platform/reply-url)，隨機埠的比對例外只明確適用 localhost，127.0.0.1 的 HTTP 回呼需要在應用程式 manifest 註冊。既有 loopback server 新增選擇固定 IPv4 埠，原有呼叫仍使用隨機埠；測試確認埠占用時不會靜默換埠，釋放後可在指定埠接收一次回呼。此能力尚未接入 Microsoft 登入流程，也沒有真實 Entra 應用程式註冊驗證。

此圍欄僅涵蓋各項持久入列當下：工作流程與自動化是兩次獨立交接，期間撤銷可能讓已提交的一側保留；成功入列後撤銷路由也不會自動取消既有佇列。入口憑據只證明經指定路由金鑰驗簽，不證明 Teams 使用者已登入 Filicon。Teams 身分結果、App 登入、發送者比對與執行時重驗仍未串接，受限 Teams 事件維持拒絕執行。


最終完整串行回歸 `/tmp/filicon-ingress-admission-full.log` exit 0：624 項 XCTest、3,138 項 Swift Testing 無失敗，7 項依條件略過。Release `/tmp/filicon-ingress-admission-release.log`、未簽署原生 Debug `/tmp/filicon-ingress-admission-native.log` 與隔離 Debug 套件 `/tmp/filicon-ingress-admission-package.log` 均成功。套件驗證四個執行檔、app／XPC entitlements、離線資源及 deep strict 臨時簽章；七語各 2,026 keys／0 missing，套件文案與來源逐位元一致。測試期間使用 caffeinate；未啟動使用者 App、提交、push、部署或使用真實帳號／外部服務。


## 已入列 webhook 事件的路由撤銷與順序（2026-11-11）

上一節只保護入列瞬間。現在 App 對已驗簽 webhook 捕捉原路由及持久版本：自動化佇列將此來源與事件一起保存；重新開啟後在建立執行中紀錄前重新核對，且持有路由鎖完成該紀錄寫入。工作流程仍由原程序持有待執行工作，對等待中的目標也在寫入執行中紀錄前持有同一來源圍欄。原路由刪除、停用或同值重建後，尚未開始的工作會退役；已開始的工作不會因此自動撤銷。不同路由不互相影響。暫時無法讀取來源時，保留事件等待重試；同一自動化的後續事件不得越過它，不相關自動化仍可前進。前一批無法啟動時後一批不超車；定向觸發也不能越過仍有效的較早事件。已因定義、暫停世代或目的地變更失效的舊目標會先安全退役，不永久阻擋新事件。

自動化持久格式升至版本 6，避免舊版程式忽略新來源欄位後執行工作；舊版資料可遷移，但版本 5 或更早已入列事件沒有保存路由來源，無法事後重建此保護，仍沿用其既有行為。來源資料只保存路由設定與版本，不包含簽章金鑰；它不證明 Teams 使用者身份。停止入口監聽不會自動撤銷已成功入列且路由仍有效的工作。

`/tmp/filicon-route-queue-related-v7.log` 的 159 項相關 Swift Testing 通過，涵蓋路由不變、停用、替換、刪除後重建、不同路由、存取暫時失敗、重開後重試、檢查與寫入間撤銷、合併批次與 FIFO、舊版遷移，以及實際 App 工作流程排隊撤銷；原有帳號、支出防護與 Teams fail-closed 測試亦包含在內。較早 `/tmp/filicon-route-queue-focused-v4.log` 暴露失效舊目標阻擋新事件，修正清理順序後通過。尚需把 Teams Graph 身分結果與 Filicon 登入、已驗簽送件者、持久入列及執行時授權真正整合；Teams 已登入使用者限制仍保持拒絕執行。


最終完整串行回歸 `/tmp/filicon-route-queue-full.log` exit 0：624 項 XCTest、3,146 項 Swift Testing 無失敗，7 項依條件略過。Release `/tmp/filicon-route-queue-release.log`、未簽署原生 Debug `/tmp/filicon-route-queue-native.log` 與隔離 Debug 套件 `/tmp/filicon-route-queue-package.log` 均成功；套件驗證四個執行檔、app／XPC entitlements、離線資源及 deep strict 臨時簽章。七語各 2,026 keys／0 missing，套件文案與來源逐位元一致。測試期間使用 caffeinate；未啟動使用者 App、提交、push、部署或使用真實帳號／外部服務。


## Teams 已連結使用者的受限自動化（2026-11-11）

本節更新前述尚未整合的狀態。App 的 Teams 驗簽入口現在只在目前 Filicon 帳號已連結 Microsoft Graph 身分，且簽章路由、事件、租戶與發送者物件 ID 均符合時，為已登入使用者限制建立僅在本程序有效的授權。事件中的 authenticated 欄位不能自行建立授權；共用 webhook 金鑰的持有人仍可冒充送件，這不是 Microsoft 對單一使用者的獨立簽章。登入透過固定埠 IPv4 loopback、PKCE 與使用者提供的租戶／客戶端 ID，Graph 身分和期限只保留在記憶體，access token 不持久化。介面提供固定回呼 URI 與複製操作、連結及撤銷狀態，並提供七種語系。

受限目標入列時記錄當次身分租約、帳號、租戶、使用者與原路由版本；自動化持久格式升至版本 7，舊資料仍可讀取，舊程式不可安全讀取版本 7。重試前及建立執行紀錄時重新核對，登出、切換帳號、到期、路由變更或重啟後，失效的受限目標會退役，重新登入不會復活舊目標；同批不依賴該身分的其他目標與獨立成立的 OR 條件仍可執行。帳號時限刷新不會延長已核發租約，可能需要重新連結。

受限執行的路由與身分圍欄延續至一般推論及已審核的直接／群組對話，並在代理排隊後、每次工具迴圈建立模型串流時再次同步核對。已交給供應商的請求及外部效果無法撤回。聚焦測試 /tmp/filicon-teams-handoff-focused-v2.log 通過，涵蓋驗簽、租戶／使用者比對、撤銷與重新登入、混合目標、交接競態，以及實際 App 隔離路徑中的直接與群組連結有效／撤銷案例；一般、工具及互動式串流均測試撤銷時不交接，工具多輪則逐輪重驗。測試使用隔離 URLProtocol、臨時 keychain 與本機 loopback，未使用實際帳號或外部服務。

真實 Microsoft 租戶註冊、consent、Graph、Teams 欄位及 webhook 投遞仍未驗證；若事件缺少必要發送者 ID，系統會拒絕受限目標。Microsoft 建議使用受支援的驗證程式庫，目前手寫 OAuth 流程仍需獨立安全審查，且不提供伺服器撤銷的即時通知或 webhook 簽章的新鮮度保證。真人 VoiceOver、正式簽署與公證、乾淨安裝和正式環境驗收仍未完成，整體尚不可視為已正式上線。


最終相關測試 /tmp/filicon-teams-linked-ui-v2.log 的 22 項 Swift Testing 通過；英文及繁中設定畫面已在隔離 hosting view 中擷取並目視，欄位標籤裁切已修正，截圖位於 .build/validation/teams-linked-user-final-v2/。第一輪完整回歸 /tmp/filicon-teams-linked-full.log 僅因舊測試仍要求七語文案出現 blockUnauthenticatedUsers 而失敗，已依實際身分連結政策更新測試；/tmp/filicon-teams-linked-full-v2.log 為優先檢查畫面而在編譯階段主動中止，不作最終證據。

最終完整串行回歸 /tmp/filicon-teams-linked-full-v3.log exit 0：627 項 XCTest、3,158 項 Swift Testing 無失敗，7 項依條件略過。日誌中的 Core Data XPC 診斷未使相關測試失敗。Release /tmp/filicon-teams-linked-release.log、未簽署原生 Debug /tmp/filicon-teams-linked-native-v2.log 和隔離 Debug 套件 /tmp/filicon-teams-linked-package.log 均成功；套件檢查四個執行檔、app／XPC entitlements、離線資源與 deep strict 臨時簽章。七語各 2,039 keys／0 missing，套件字串與來源逐位元一致。測試期間使用 caffeinate；未啟動使用者 App、提交、push、部署或使用真實帳號／外部服務。


## MCP URL 模式協定核心（2026-11-11，尚未接入 App）

依 [2025 MCP elicitation 規格](https://modelcontextprotocol.io/specification/2025-11-25/client/elicitation)，URL 模式要求顯示完整網址與目標網域，使用者明確同意後才能開啟，且不得預先抓取網頁；接受只代表同意，並不代表第三方互動已完成。[2026 規格](https://modelcontextprotocol.io/specification/2026-07-28/client/elicitation) 使用多輪請求，在重送時回傳不含 content 的動作，是否完成由伺服器判定。

新增供合作客戶端明確 opt-in 的協定核心：預設不宣告 URL 能力；已啟用時驗證完整原始 URL、訊息與大小上限，要求 2025 舊版提供 elicitationId，2026 不要求；只接受 HTTPS 或 loopback HTTP，拒絕內含帳密、控制字元、無效連接埠、含跳脫字元的主機等網址。國際化網域以原始 punycode 表示，保留原完整網址供未來畫面顯示，不預取或開啟。新式互動保留原請求狀態與輸入識別，接受／拒絕／取消回覆不可含 content，重送前仍受原本授權及各回答的撤銷圍欄約束；舊式互動對未宣告或無效 URL 回報協定錯誤，不把結果當成表單回覆。

相關回歸 /tmp/filicon-mcp-url-related-v1.log 通過 431 項 XCTest 與 110 項 Swift Testing，包含驗證、預設拒絕、惡意 URL、無效 in-band 內容、撤銷後不重送，以及 2025／2026 真實本機 stdio 子程序的請求與回覆；未簽署原生 Debug /tmp/filicon-mcp-url-native.log 成功。較早 /tmp/filicon-mcp-url-focused-v4.log 因 Foundation 對 punycode host 的編碼方式與測試假設不同而失敗，修正為使用 URL 原始 host 後通過。以上均為本機隔離測試，未開啟外部網址或使用真實服務。

尚未完成：預設 App、其同意畫面與系統瀏覽器交接沒有啟用此能力。接入前必須把傳輸層的請求、伺服器取消、連線及原對話授權圍欄傳遞到實際開啟瀏覽器的同步交接點；畫面需清楚顯示完整網址、原始網域及伺服器，提供拒絕和取消，並將同意與遠端完成分開。尚需處理 2025 的 URL_ELICITATION_REQUIRED 錯誤和完成通知，以及 2026 外部互動完成前的手動繼續／取消；不可自動重試可能已執行的工具。真實 MCP 服務、真人無障礙、正式簽署、公證與乾淨安裝仍未驗收，整體尚不可視為已正式上線。

最終完整串行回歸 /tmp/filicon-mcp-url-full.log exit 0：634 項 XCTest、3,158 項 Swift Testing 無失敗，7 項依條件略過。Release /tmp/filicon-mcp-url-release.log、未簽署原生 Debug /tmp/filicon-mcp-url-native.log 和隔離 Debug 套件 /tmp/filicon-mcp-url-package.log 均成功；檢查四個執行檔、app／XPC entitlements、離線資源與 deep strict 臨時簽章，七語各 2,039 keys／0 missing，套件字串與來源逐位元一致。測試期間使用 caffeinate；未啟動使用者 App、提交、push、部署或使用真實帳號／外部服務。以上驗證不改變 URL 模式尚未接入 App 的狀態。


## MCP 互動外部交接的撤銷邊界（2026-11-14）

先前的 URL 模式協定核心僅保護送回伺服器的答案，不能確保瀏覽器開啟與原請求取消同步。現在 MCPServerRequest 可帶有由傳輸／請求範圍核發的 handoffAuthority，讓未來合作的宿主在實際開啟外部網址的同步交接點持有原呼叫、連線與互動圍欄；自行建立或不支援該契約的自訂傳輸不會憑空取得授權。HTTP、舊版 stdio 及新版多輪請求在處理器返回、請求取消或連線撤銷時使該權限失效；HTTP 收到最終回覆或指向特定伺服器請求的 notifications/cancelled 時會同步撤銷對應待處理互動，其他請求不受影響。已交接的外部操作不能撤回。

聚焦測試 /tmp/filicon-mcp-handoff-focused-v2.log 通過 37 項 XCTest，涵蓋 HTTP 伺服器取消、呼叫端取消、終止回覆、不同請求隔離、舊版 stdio 真實本機子程序伺服器取消，以及新版請求與各版本互動完成後的授權失效；無需開啟瀏覽器或外部服務。最終後續回歸及建置另列。App 尚未實作 URL 請求的同意畫面或瀏覽器開啟，預設仍不宣告 URL 模式；2025 的 URL_ELICITATION_REQUIRED 錯誤與完成通知、2026 手動繼續等工作也仍待完成，不可視為此功能已上線。


後續驗證：/tmp/filicon-mcp-handoff-related.log 有一項既有 stdio 測試因回覆已被伺服器讀取但本機完成通知尚未處理，將不符合協定的重複 ping ID 視為仍在執行而失敗；/tmp/filicon-mcp-handoff-failures-recheck.log 單獨重跑通過，該相容性競態仍存在，不放寬真正重複未完成 ID 的拒絕。第一輪完整回歸 /tmp/filicon-mcp-handoff-full.log 的 MCP 畫面測試在系統深色模式與測試固定白背景混用時呈現白字白底；測試現明確指定相符淺色外觀。Gmail 窄視窗的 OAuth client ID 輸入框原本不明顯，現改為堆疊標籤與有框輸入欄；英文 OCR 對 OAuth 使用詞彙提示，保留完整文字斷言。/tmp/filicon-mcp-handoff-fixed-focused-v2.log 通過相關畫面及交接測試，實際英文及繁中截圖位於 .build/validation/mcp-handoff-ocr-v2/。

第二輪完整回歸 /tmp/filicon-mcp-handoff-full-v2.log exit 1，唯一失敗為 GIF 審查的一個深色窄版截圖未辨識到標題；/tmp/filicon-mcp-handoff-gif-recheck.log 的八組案例獨立重跑通過，重跑截圖 .build/validation/mcp-handoff-gif/incoming-image-review-en-dark-320-gif.png 已目視確認標題與按鈕可見。不能以重跑當成完整回歸通過。最終 Release /tmp/filicon-mcp-handoff-release-v2.log、未簽署原生 Debug /tmp/filicon-mcp-handoff-native-v2.log 及隔離 Debug 套件 /tmp/filicon-mcp-handoff-package.log 成功；套件四個執行檔、entitlements、離線資源、deep strict 臨時簽章與七語字串均已核對。未啟動使用者 App、提交、push、部署或使用真實帳號／外部服務。


## MCP 網址互動的 App 同意與外部交接（2026-11-15）

本節更新前述「尚未接入 App」的狀態。支援的標準 HTTP 與 stdio 連線現在宣告 URL elicitation，工具、資源讀取與提示取得共用同一個授權處理器。畫面顯示伺服器、帳號、原始網域、完整可捲動網址與伺服器訊息；只有使用者按下「在瀏覽器中開啟」才呼叫系統瀏覽器，不預取內容。畫面對國際化網域提示注意，允許拒絕或取消，且需使用者在外部操作後手動按「完成後繼續」；接受回覆只傳 action、不傳內容，不能代表外部授權已成功，也不由 App 讀取瀏覽器內容。表單模式沿用原驗證與授權流程。

瀏覽器啟動時在同一同步交接中檢查原請求、帳號、對話、目錄、連線與互動授權。使用者取消、逾期或伺服器／連線撤銷先發生時不開啟；已交接瀏覽器無法撤回。新版多輪互動額外納入實際傳輸退休圍欄；若自訂傳輸不能提供可靠退休圍欄，不宣告 URL 能力或不提供外部交接權限。監看任一權限失效後撤除等待中的網址卡，避免舊卡持續可用。其他受影響的表單／資源／提示交接保持獨立。

/tmp/filicon-mcp-url-user-focused-final.log 通過 HTTP 與本機 stdio 2025／2026 的隔離交握、同意前零瀏覽器呼叫、明確開啟及手動繼續、拒絕、取消、開啟失敗、連線斷開、不能提供交接權限的傳輸、授權撤銷及舊表單回歸；全程注入假瀏覽器與假 HTTP 載入器，未開啟真實網址。/tmp/filicon-mcp-url-user-retirement-v6.log 另用本機 stdio 子程序在卡片顯示後退出，確認授權撤銷、卡片消失及沒有瀏覽器交接。英文、繁中與深淺色截圖位於 .build/validation/mcp-url-user-final/，已目視確認網域、網址與按鈕。

仍未處理 2025 的 URL_ELICITATION_REQUIRED 錯誤及完成通知；因此不能宣稱所有 URL elicitation 情境完整。舊版 HTTP＋SSE 的互動表單／URL、真實 MCP 服務與實際瀏覽器、真人無障礙、正式簽署、公證及乾淨安裝尚未驗收；整體不可視為已正式上線。


最終 /tmp/filicon-mcp-url-user-related-v2.log 通過 436 項 XCTest、151 項 Swift Testing；完整串行回歸 /tmp/filicon-mcp-url-user-full-v2.log exit 0：639 項 XCTest、3,165 項 Swift Testing 無失敗，7 項依條件略過。較早 /tmp/filicon-mcp-url-user-full.log 因發現新版多輪在伺服器斷線後尚未納入傳輸退休圍欄而於等待階段主動中止，不能作為驗證證據；/tmp/filicon-mcp-url-user-http-v2.log 的測試編譯因巢狀 #require 不支援而失敗，拆開後通過。原生未簽署 Debug /tmp/filicon-mcp-url-user-native-v2.log、Release /tmp/filicon-mcp-url-user-release.log、隔離 Debug 套件 /tmp/filicon-mcp-url-user-package.log 均成功；套件驗證四個執行檔、entitlements、離線資源和 deep strict 臨時簽章。七語各 2,045 keys／0 missing，套件字串與來源逐位元一致。測試使用 caffeinate，未啟動使用者 App、提交、push、部署或使用真實帳號／外部服務。上述結果不取代真人無障礙、正式簽署、公證、乾淨安裝或真實服務驗收。


## MCP 2025 網址需求錯誤與明確重試（2026-11-16）

[2025 MCP elicitation 規格](https://modelcontextprotocol.io/specification/2025-11-25/client/elicitation) 的 URL_ELICITATION_REQUIRED（-32042）表示原請求在完成列出的網址互動前無法處理。標準 HTTP 與 stdio 現在對有原授權及互動處理器的工具、資源讀取與提示取得處理此錯誤：先完整檢查清單、重複識別碼與大小上限，再逐項顯示原伺服器及網址，取得使用者開啟和完成後繼續；畫面明示繼續會重試原請求。全部明確同意後使用新請求 ID 與原始參數最多重試一次。拒絕、取消、逾期、連線退休、原授權或任一回答撤銷時不重試；重試再次收到該錯誤則回傳錯誤，不循環。這依賴伺服器正確表示原請求尚未處理；已發生的外部效果無法撤回。完成通知不自動觸發重試，使用者仍需手動繼續。

/tmp/filicon-url-required-focused-v5.log 的聚焦測試涵蓋多網址、順序、拒絕、取消、撤銷、重複或惡意清單、重複錯誤、忽略取消的處理器，以及實際本機 stdio 與隔離 HTTP 的 App 同意／重試路徑；/tmp/filicon-url-required-resource-v1.log 的 38 項 XCTest 與 8 項 Swift Testing 另驗證資源、提示及原始參數保留。英文與繁中深淺色提示截圖位於 .build/validation/mcp-url-required-v1/，已目視確認重試說明及按鈕。/tmp/filicon-url-required-focused-v2.log 因 Swift actor 隔離編譯失敗，調整純解析函式後重跑通過。

最終產品程式完整串行回歸 /tmp/filicon-url-required-full.log：642 項 XCTest、3,166 項 Swift Testing 無失敗，7 項依條件略過；後續僅新增資源與提示測試。Release /tmp/filicon-url-required-release.log、未簽署原生 Debug /tmp/filicon-url-required-native.log 與隔離 Debug 套件 /tmp/filicon-url-required-package.log 均成功；套件檢查四個執行檔、entitlements、離線資源和 deep strict 臨時簽章，七語各 2,046 keys／0 missing，套件字串與來源逐位元一致。以上均為隔離替身，未啟動使用者 App、提交、push、部署或使用真實服務。

完成通知目前不更新畫面或判定成功；使用者需自行確認外部步驟再繼續。2024 HTTP＋SSE 互動、真實 MCP 服務與瀏覽器、真人無障礙、正式簽署、公證及乾淨安裝仍未驗收，整體尚不可視為可正式上線。

## MCP 2025 網址互動完成通知（2026-11-16）

標準 HTTP 事件流及 stdio 的 `notifications/elicitation/complete` 現依目前連線及已登記的 `elicitationId` 對應至互動畫面；未知、已完成及重複的通知不會觸發回覆。若伺服器重用尚在監聽的識別碼，該識別碼的提示會失效，避免歸屬不明。每條連線最多追蹤 1,024 個不同識別碼，達上限後互動仍能手動完成，但不提供此選用提示。需求清單的識別碼在顯示第一項前全部登記，避免漏掉後續項目的通知。使用者開啟網頁後，畫面只顯示「伺服器回報此步驟已完成」，並要求自行確認；通知不代表獨立驗證成功，也不會開啟網頁、同意或重試。

隔離聚焦驗證 `/tmp/filicon-url-completion-focused-v4.log` 涵蓋 HTTP、本機 stdio、需求錯誤、不同連線、未知及重複識別碼、數量上限、同意前不回覆或重試，以及手動繼續。英文與繁中深淺色截圖位於 `.build/validation/mcp-url-completion-v1/`，已目視檢查提示及按鈕。途中 `/tmp/filicon-url-completion-full.log` 為加入識別碼重用防護而主動中止，不能作為完整回歸證據。七語字串各 2,047 keys、0 missing。真實 MCP 服務與瀏覽器、2024 HTTP＋SSE 互動、真人無障礙、正式簽署、公證及乾淨安裝仍未驗收，整體尚不可視為可正式上線。

最終產品程式的完整串行回歸 `/tmp/filicon-url-completion-full-v2.log` exit 0：646 項 XCTest、3,167 項 Swift Testing 無失敗，7 項依條件略過。未簽署原生 Debug `/tmp/filicon-url-completion-native.log` 成功；隔離 Debug 套件 `/tmp/filicon-url-completion-package.log` 驗證四個執行檔、app／XPC entitlements、離線資源及 deep strict 臨時簽章，七語套件字串與來源逐位元一致。測試與建置使用 `caffeinate`，未啟動使用者 App、提交、push、部署或使用真實服務。

Release 建置 `/tmp/filicon-url-completion-release.log` 亦已成功；既有編譯警告仍保留，不以此取代正式簽署、公證與上線驗收。

## 舊設定協商到標準 HTTP 時的 MCP 互動（2026-11-16）

使用舊版 SSE 設定的連線會先嘗試標準 HTTP。先前即使成功選到標準 HTTP，設定工廠及相容傳輸仍未啟用互動，造成標準伺服器提出表單或網址請求時失敗；`/tmp/filicon-mcp-compatible-red.log` 重現該問題。現在相容傳輸支援交互請求，設定工廠允許宣告表單和網址，且只有在實際選中 2024 HTTP＋SSE 後才停用互動並移除舊版初始化宣告。2024 SSE 對未宣告的互動請求仍回覆不支援，不會開啟使用者畫面；標準 HTTP 維持原本的請求、連線與使用者授權圍欄。

`/tmp/filicon-mcp-compatible-focused-v6.log` 驗證相容設定選到標準 HTTP 時的表單、網址、URL_ELICITATION_REQUIRED、工具、資源、提示、原參數保留、未額外指定授權的公開呼叫與撤銷後禁止回覆；另以隔離 App 審核和假瀏覽器驗證直接網址及重試路徑。回退 2024 SSE 的測試驗證初始化不宣告互動、工具仍可呼叫、未宣告請求被拒絕。`/tmp/filicon-mcp-compatible-focused-v1.log` 的 HTTP 測試替身缺少完整事件流回放，因此失敗；修正替身後重跑通過。`/tmp/filicon-mcp-compatible-full.log` 及 `/tmp/filicon-mcp-compatible-full-v2.log` 因補入相關測試而主動中止，均不作為完整回歸證據。

最終完整串行回歸 `/tmp/filicon-mcp-compatible-full-v3.log` exit 0：651 項 XCTest、3,167 項 Swift Testing 無失敗，7 項依條件略過。未簽署原生 Debug `/tmp/filicon-mcp-compatible-native.log`、隔離 Debug 套件 `/tmp/filicon-mcp-compatible-package.log` 成功；套件驗證四個執行檔、app／XPC entitlements、離線資源及 deep strict 臨時簽章，七語各 2,047 keys、0 missing，套件字串與來源逐位元一致。未啟動使用者 App、提交、push、部署或使用真實帳號與外部服務。2024 SSE 互動以及真實服務、真人無障礙、正式簽署、公證與乾淨安裝仍未驗收。

Release 建置 `/tmp/filicon-mcp-compatible-release.log` 亦已成功；此結果不取代正式簽署、公證或真實服務驗收。

## MCP 相容設定的新協定探索與監聽（2026-11-16）

先前舊版 SSE 設定的相容包裝器先嘗試 2025 初始化，對只支援新版探索的標準 HTTP 伺服器可能無法建立連線；即使進入新版模式，也沒有走標準 HTTP 的工具參數標頭驗證與新版變更訂閱。`/tmp/filicon-mcp-modern-compatible-red.log` 重現協定選擇與標頭驗證缺口。現在該設定先以新版 HTTP 探索，僅在支援的回退錯誤時嘗試 2025 初始化，再視情況回退 2024 SSE。新版工具的參數標頭映射、目錄重載撤銷圍欄、工具／資源／提示清單與個別資源變更監聽均交給實際的標準 HTTP 傳輸。新版明確版本錯誤、訊息 ID 不符及未授權不觸發降版。

`/tmp/filicon-mcp-modern-compatible-focused-v6.log` 通過協定探索、2025／2024 回退、憑證刷新、禁止不安全降版、標頭映射與競態撤銷、工具及資源／提示監聽、資源取消、未確認或無法建立監聽時拒絕暴露工具、以及實際 App 在新版相容設定下的網址審核。較早 `/tmp/filicon-mcp-modern-compatible-focused-v1.log` 的舊測試未計入新增的探索請求；`/tmp/filicon-mcp-modern-compatible-focused-v2.log` 的測試替身沒有接住工具變更時同步傳出的撤銷錯誤，兩者調整後重跑通過。以上均使用隔離替身，並非真實服務驗收。

最終完整串行回歸 `/tmp/filicon-mcp-modern-compatible-full.log` exit 0：656 項 XCTest、3,167 項 Swift Testing 無失敗，7 項依條件略過。未簽署原生 Debug `/tmp/filicon-mcp-modern-compatible-native.log` 與隔離 Debug 套件 `/tmp/filicon-mcp-modern-compatible-package.log` 成功；套件驗證四個執行檔、app／XPC entitlements、離線資源及 deep strict 臨時簽章，七語各 2,047 keys、0 missing，套件字串與來源逐位元一致。未啟動使用者 App、提交、push、部署或使用真實帳號與外部服務。真實 MCP 服務、真人無障礙、正式簽署、公證與乾淨安裝仍未驗收。

Release 建置 `/tmp/filicon-mcp-modern-compatible-release.log` 成功；此結果不取代正式簽署、公證或真實服務驗收。

## MCP 協定版本選擇與 2024 能力範圍（2026-11-16）

更正前述將「2024 SSE 互動」概括列為待實作的說法：[2024 協定](https://modelcontextprotocol.io/specification/2024-11-05/basic/lifecycle) 的可選客戶端能力包括 roots 與 sampling，沒有後續版本的 elicitation 表單／網址能力。Filicon 目前不宣告 roots 或 sampling；未宣告的伺服器請求仍回應不支援，不能宣稱已實作那些可選能力。

[新版相容性規範](https://modelcontextprotocol.io/specification/2026-07-28/basic/versioning) 建議客戶端在收到不支援版本錯誤時選擇共同支援的版本。先前 HTTP 探索收到 JSON-RPC 方法不存在時未回退；明確的版本錯誤即使列出 2025，HTTP 與 stdio 也未選用它。現在 HTTP 對方法不存在可嘗試 2025 初始化；相容包裝器在此之前不鎖定傳輸，以便必要時回退 2024 SSE。HTTP 與 stdio 只有在 requested 正確、清單非空且結構完整、無重複或矛盾，並明確包含 2025 時才採用該版本；認證錯誤、其他現代錯誤、錯誤識別碼或不一致清單不據此降版。`/tmp/filicon-mcp-version-offer-red.log` 重現 HTTP 缺口；該輪 stdio 測試清理不存在的臨時檔時失敗，不能作為 stdio 的有效重現證據，已改為清理已建立的隔離目錄。

聚焦驗證 `/tmp/filicon-mcp-version-offer-focused-v4.log` 涵蓋 HTTP 200／400／404 的方法不存在、標準與相容設定的 2025 版本選擇及實際工具呼叫、經相容包裝器回退至 2024 SSE、實際 stdio 子程序的合法與不一致版本回覆、缺漏／重複／過長／非字串／矛盾版本清單、以及回退後 App 網址審核與明確重試。所有連線均為隔離替身，沒有使用真實服務。

完整串行回歸 `/tmp/filicon-mcp-version-offer-full.log` 的 17 個 XCTest bundle 與 17 個 Swift Testing 摘要均已結束：660 項 XCTest、3,167 項 Swift Testing 無失敗，7 項依條件略過。執行控制代碼在回報前已失效，故僅依完整日誌記錄結果，不推定程序退出碼。未簽署原生 Debug `/tmp/filicon-mcp-version-offer-native.log` 成功；隔離 Debug 套件 `/tmp/filicon-mcp-version-offer-package.log` 驗證四個執行檔、app／XPC entitlements、離線資源及 deep strict 臨時簽章，七語各 2,047 keys、0 missing，套件字串與來源逐位元一致。未啟動使用者 App、提交、push、部署或使用真實帳號與外部服務。真實 MCP 服務、真人無障礙、正式簽署、公證與乾淨安裝仍未驗收。

Release 建置 `/tmp/filicon-mcp-version-offer-release.log` exit 0；此結果不取代正式簽署、公證或真實服務驗收。

## MCP OAuth 取消與瀏覽器交接（2026-11-16）

`/tmp/filicon-mcp-oauth-task-cancel-red.log` 在隔離設定與本機 loopback 重現：取消 MCP OAuth 工作後，登入回呼仍等待原本最多十分鐘的期限。現在啟動及等待回呼均連結工作取消，取消會關閉監聽器；監聽器建立和啟動亦與取消序列化，避免取消後才留下監聽。準備授權網址後、實際開啟瀏覽器前重新檢查工作取消、授權識別與原帳號／伺服器設定；既有回呼、權杖交換及儲存前的檢查保留。若瀏覽器已開啟，無法撤回已交接的外部導向。

`/tmp/filicon-mcp-oauth-task-cancel-focused-v3.log` 通過 MCP 帳號、共用 loopback 與 Teams 身分相關的 33 項 Swift Testing，包含取消回呼等待後不需其他帳號操作即結束、回呼端點關閉、未保存權杖、瀏覽器交接前的取消／登出／刪除、以及啟動與取消競態。使用隔離設定、假瀏覽器／服務與本機 loopback；未接觸真實服務。

完整串行回歸 `/tmp/filicon-mcp-oauth-task-cancel-full.log` exit 0：660 項 XCTest、3,170 項 Swift Testing 無失敗，7 項依條件略過。未簽署原生 Debug `/tmp/filicon-mcp-oauth-task-cancel-native.log` 與隔離 Debug 套件 `/tmp/filicon-mcp-oauth-task-cancel-package.log` 成功；套件驗證四個執行檔、app／XPC entitlements、離線資源及 deep strict 臨時簽章，七語各 2,047 keys、0 missing，套件字串與來源逐位元一致。未啟動使用者 App、提交、push、部署或使用真實帳號與外部服務。實際 OAuth provider、真人無障礙、正式簽署、公證與乾淨安裝仍未驗收。

Release 建置 `/tmp/filicon-mcp-oauth-task-cancel-release.log` exit 0；此結果不取代正式簽署、公證或真實 OAuth 服務驗收。

## 通道 OAuth 的取消、帳號切換與權杖交換（2026-11-16）

隔離測試 `/tmp/filicon-channel-oauth-interrupt-red.log` 重現通道 OAuth 在取消工作或切換帳號後仍等待回呼，以及已撤銷工作仍可能開啟登入頁面的問題。現在回呼監聽器與工作取消和帳號切換連動；瀏覽器交接在原帳號執行範圍內進行，失效時不開啟。尚未交換的 OAuth state 在失敗或取消時撤銷。權杖交換的 URLSession 工作在原帳號圍欄內啟動，工作取消或帳號切換時取消進行中的交換，並在結果返回後再次檢查；已開始的網路交接不能撤回。

`/tmp/filicon-channel-oauth-interrupt-focused-v4.log` 通過通道核心 40 項、App 與共用 loopback 37 項 Swift Testing，涵蓋交接前取消／帳號切換、回呼等待中取消、交換啟動前撤銷及交換中取消、沒有建立連線，以及隔離 Slack／Discord 假提供者和測試 Keychain 的正常連線。首次完整回歸與原生／套件建置因中斷而未完成，不作為通過證據；使用假服務、本機 loopback，未使用真實帳號。
