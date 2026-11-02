# 五項未完成流程的參考來源重新核對（2026-11-01）

此前無法找到 `grok-bot-0.18-reconstructed` 的本機副本。本次從
[公開封存的參考儲存庫](https://github.com/b-nnett/grok-bot-0.18-reconstructed)
取得工作副本，確認 HEAD 為先前紀錄的
[`a9f633e09d49a85829b8236331b9e21f7e612634`](https://github.com/b-nnett/grok-bot-0.18-reconstructed/commit/a9f633e09d49a85829b8236331b9e21f7e612634)。
本次是固定版本的靜態程式核對；該專案為**非官方重建**，其可讀
frontend 亦非原廠完整原始碼。未執行參考 App、真實模型或平台。
這不是完整 parity 驗收，也不因重新取得來源而變更 partial 狀態。

| 功能 | 固定參考來源及本機核對 | 還需完成或釐清 |
| --- | --- | --- |
| UI-04 訊息呈現 | 參考的 [transcript](https://github.com/b-nnett/grok-bot-0.18-reconstructed/blob/a9f633e09d49a85829b8236331b9e21f7e612634/frontend/src/recovered/features/conversation/workspace/transcript.tsx#L236) 有文字區塊、公式、程式碼與 thread 入口；[Mermaid](https://github.com/b-nnett/grok-bot-0.18-reconstructed/blob/a9f633e09d49a85829b8236331b9e21f7e612634/frontend/src/recovered/features/conversation/workspace/mermaid.tsx#L50) 以固定資產解析和渲染。[Filicon parser](../Sources/FiliconRichContent/MarkdownContent.swift) 與 [native renderer](../Sources/Filicon/RichMarkdownView.swift) 已接對應入口。 | 應以具體相同輸入比較複雜語法與可見行為；不能從重建前端推斷原廠 renderer 的完整語法或像素一致。硬性圖形資源隔離及真人驗收仍待。 |
| AGENT-01 代理與記憶 | 參考 [turn-memory](https://github.com/b-nnett/grok-bot-0.18-reconstructed/blob/a9f633e09d49a85829b8236331b9e21f7e612634/source/host/runner/turn-memory.ts#L91) 在回合後抽取，並由 [sand-memory](https://github.com/b-nnett/grok-bot-0.18-reconstructed/blob/a9f633e09d49a85829b8236331b9e21f7e612634/source/host/runner/sand-memory.ts#L171) 從最近與 archive 選取既有事實；同檔案及 turn-memory 亦有 episode。Filicon 的 [suggestion extractor](../Sources/FiliconAppServices/AgentMemorySuggestionExtractor.swift) 產生待人類審閱的私人候選，並另有合成和 episode 流程。 | 自動變更與候選審閱是不同契約，不把候選功能視為原版自動抽取等價；須逐入口核對何時執行、資料範圍、撤銷與保存。不能直接去除現有審閱及隔離保護。 |
| AGENT-02 群組與討論串 | 參考 [workspace controller](https://github.com/b-nnett/grok-bot-0.18-reconstructed/blob/a9f633e09d49a85829b8236331b9e21f7e612634/frontend/src/recovered/features/conversation/workspace/conversation-workspace-controller.ts#L181) 將 thread submission 標上 root `replyToId` 和 `isFork`；[send pipeline](https://github.com/b-nnett/grok-bot-0.18-reconstructed/blob/a9f633e09d49a85829b8236331b9e21f7e612634/source/host/extensions/transcript/send-pipeline.ts#L232) 保存 reply 與 `branched` 標記。Filicon 的同群組 thread 入口已保存 human message 的 `branched` 與 reply target（附件隨訊息保存）；[thread projection](../Sources/FiliconAgents/GroupThreadProjection.swift) 顯示既有 room log，[group fork](../Sources/FiliconAgents/GroupService.swift#L441) 則建立獨立群組與已審閱文字副本。 | 群組使用既有完整歷史與 reply context，並非隔離 session；私聊面板已有獨立文字、附件與文字草稿，分頁計數會使用完整分支索引。主時間線保留無法解析或仍需關注的分支；跨程序即時同步、其他 fork 行為及真人互動仍需核對。 |
| AGENT-04 協作執行 | 參考 [group member 執行](https://github.com/b-nnett/grok-bot-0.18-reconstructed/blob/a9f633e09d49a85829b8236331b9e21f7e612634/source/host/extensions/transcript/group-chat-glue.ts#L380) 經 exclusive run，符合條件的 preemption 最多三次；[turn runtime](https://github.com/b-nnett/grok-bot-0.18-reconstructed/blob/a9f633e09d49a85829b8236331b9e21f7e612634/source/host/extensions/transcript/turn-runtime.ts#L534) 另外有送件不足時的隱藏提醒與結尾補送。Filicon 有 [scheduler](../Sources/FiliconAgents/AgentExecutionScheduler.swift)、群組重試及 [一次性提醒](../Sources/FiliconAppServices/ChannelInboundReplyNudge.swift)。 | 一次性專用途徑不等於所有 host 的原版補送行為；先逐一核對可見文字、已發布回條、反應、取消及拒絕核准後的行為，再決定如何補共用 runtime，避免重複發布。 |
| AUTO-03 平台事件 | 參考 [cloud sync](https://github.com/b-nnett/grok-bot-0.18-reconstructed/blob/a9f633e09d49a85829b8236331b9e21f7e612634/source/host/extensions/automations/sand-automation-cloud-sync.ts#L113) 將 Slack `bySelf` 映射為雲端 owner reaction 條件，並在同檔建立 GitHub CI completion trigger；[Teams trigger](https://github.com/b-nnett/grok-bot-0.18-reconstructed/blob/a9f633e09d49a85829b8236331b9e21f7e612634/source/host/extensions/automations/sand-automation-cloud-trigger.ts#L6) 傳入登入限制。Filicon 的 [platform matcher](../Sources/FiliconAutomations/PlatformTriggers.swift) 保留可信身分不足時的限制，另有本機 GitHub 已回報狀態彙整。 | 參考程式顯示雲端條件形狀，不能單靠此檔證明雲端何時判定 CI 或完成真實帳號接線。Slack 人類身分映射、Teams 使用者身分與後端對接仍需可信來源及端到端驗證。 |

## 同 room fork 的首輪呼叫鏈

參考 controller 接受同一 agent scope 的 root ID，送出時帶
`replyToId`／`isFork`；[thread stamping](https://github.com/b-nnett/grok-bot-0.18-reconstructed/blob/a9f633e09d49a85829b8236331b9e21f7e612634/source/host/extensions/transcript/send-thread-stamping.ts#L17)
只有解析到目標才保留 fork。runtime 的 [reply context](https://github.com/b-nnett/grok-bot-0.18-reconstructed/blob/a9f633e09d49a85829b8236331b9e21f7e612634/source/host/extensions/transcript/turn-runtime.ts#L605)
由目標 ID 與 quote 組成。**私聊**的 [dispatch](https://github.com/b-nnett/grok-bot-0.18-reconstructed/blob/a9f633e09d49a85829b8236331b9e21f7e612634/source/host/extensions/transcript/send-turn-dispatch.ts#L110)
將 fork 排除於一般 recovery prepend，使用原 session 的 user lane，
並走既有 interrupt 與 exclusive queue；runtime 追蹤該回合並為
產出標 `branched`。**群組**在 [send pipeline 的分流](https://github.com/b-nnett/grok-bot-0.18-reconstructed/blob/a9f633e09d49a85829b8236331b9e21f7e612634/source/host/extensions/transcript/send-pipeline.ts#L394)
先走 [group fan-out](https://github.com/b-nnett/grok-bot-0.18-reconstructed/blob/a9f633e09d49a85829b8236331b9e21f7e612634/source/host/extensions/transcript/send-group-fanout.ts#L35)，
沒有把 `isFork`／`replyContext` 作為參數傳入 `runGroupTurn`。
群組 [readGroupHistory](https://github.com/b-nnett/grok-bot-0.18-reconstructed/blob/a9f633e09d49a85829b8236331b9e21f7e612634/source/host/extensions/transcript/group-chat-glue.ts#L681)
只投影 speaker 和 content，並未保留 `branched` 或 reply ID；
[orchestrator](https://github.com/b-nnett/grok-bot-0.18-reconstructed/blob/a9f633e09d49a85829b8236331b9e21f7e612634/source/host/extensions/transcript/group-chat-orchestrator.ts#L84)
以此投影選取 member 的新訊息。因此此重建版本的群組路徑不能
據此宣稱 fork 會隔離歷史或建立獨立 session；也不能把私聊
執行器的標記傳遞直接套到群組。

Filicon 的 [group responder](../Sources/FiliconAppServices/GroupConversationResponder.swift#L165)
已有 reply target、quote 與預設 thread 路由，[group service](../Sources/FiliconAgents/GroupService.swift#L585)
保存明確回覆並檢查目標。同 room 的人類 thread 輸入現已保存
`branched`，包含圖片與檔案；一般 reply 不帶標記，重開仍保留。
群組回應沿用既有 room 歷史與 reply 路由，未宣稱具備獨立 session。

## 私聊討論串投影的參考邊界

參考 [branchReplyCounts／threadDescendants](https://github.com/b-nnett/grok-bot-0.18-reconstructed/blob/a9f633e09d49a85829b8236331b9e21f7e612634/source/shared/transcript-threads.ts#L28)
只從分支訊息沿回覆鏈尋根，並以 [getThread](https://github.com/b-nnett/grok-bot-0.18-reconstructed/blob/a9f633e09d49a85829b8236331b9e21f7e612634/source/host/extensions/session/agent-db.ts#L245)
讀取根與後代。[重建前端 production](https://github.com/b-nnett/grok-bot-0.18-reconstructed/blob/a9f633e09d49a85829b8236331b9e21f7e612634/frontend/src/production/ProductionRenderer.tsx#L1857)
仍將 thread summary 接點設為空，因此無法從該頁推定原廠面板細節。
Filicon 的 [原生投影](../Sources/Filicon/DirectThreadProjection.swift)
排除缺根、循環及不明確的 ID，面板有獨立文字輸入、草稿與附件；
未送出的附件依帳號、對話與根訊息保存，重啟可恢復；送出中斷時
先核對已保存的訊息再決定保留草稿或完成附件歸屬。主時間線隱藏已
解析的普通完成分支，保留尚未解析或具有待處理狀態、工具活動
及互動卡的分支；搜尋與引用可導航至面板。資料庫分頁仍包含所有
訊息；分支已載入但根在較舊頁時，可從分支載入該討論串並開啟
面板。分頁中的回覆數由目標對話的完整分支 ID 與父子關係計算，
並覆蓋目前視窗中尚未保存的變更；索引不可用時不把局部數字
顯示為完整數量。從已載入的根或回覆點開討論串時會先核對分支索引，並只補入缺少的
根及回覆；既有訊息與後續分頁依資料庫順序合併。索引失效或
無法安全合併時沿用完整對話讀取；搜尋等既有完整歷史入口與
送出的模型上下文仍沿原流程。私聊討論串開啟時會核對最新分支，
並在面板存續期間每秒檢查 SQLite 的外部連線變更；偵測到變更後
安全合併新增的回覆，保留本機訊息與草稿。完整視窗若同時有新
主時間線訊息，會從同一個資料庫快照合併所有新訊息；分頁視窗
仍只載入目標討論串。根已失效或讀取期間分支變動時跳過合併，
面板開啟時再試。
混合新訊息、本機未儲存修改與外部損毀資料的相關回歸，包含
討論串、分頁及附件草稿共 51 tests／4 suites 通過；日誌為
`.build/validation/direct-thread-mixed-refresh-2026-11-02.log`。
面板開啟後，若純文字分支回覆先前與已保存值一致、且本機未再
修改，可同步其外部文字編輯與刪除；衝突時保留本機版本。開始
監看前即已不一致的資料、根訊息，以及附件、工具活動、互動卡
和其他複雜訊息的外部編輯與刪除仍未同步。後續讀取分頁也會
更新索引。應用保存時若完整快照缺少另一
程序新增的訊息，或讀取後其他連線寫入資料庫，會拒絕保存；
討論串初次送出會檢查畫面中已載入的訊息是否被修改或刪除；
回合期間經應用的一般保存路徑也會核對最近保存的快照。其他
獨立寫入路徑尚未完全涵蓋。不宣稱畫面一致。

純文字外部編輯／刪除、本機衝突、監看前已過期內容，及相關
討論串、發布失敗和附件草稿回歸共 61 tests／5 suites 通過；
日誌為 `.build/validation/direct-thread-external-edits-2026-11-02.log`。

## 群組空白回合的補送邊界

參考 [isDeliveryOwed](https://github.com/b-nnett/grok-bot-0.18-reconstructed/blob/a9f633e09d49a85829b8236331b9e21f7e612634/source/host/extensions/transcript/turn-runtime.ts#L176)
以送件數及反應判定是否欠送，[ensureUserReply](https://github.com/b-nnett/grok-bot-0.18-reconstructed/blob/a9f633e09d49a85829b8236331b9e21f7e612634/source/host/extensions/transcript/turn-runtime.ts#L534)
可執行最多三次隱藏提醒，並另有結尾提醒。Filicon 的群組人類
訊息路徑在已完成的模型回合完全空白時，現在也可沿用原有單次
補送；只允許原本核准的 SendMessage，保留取消、失效、反應及
發送檢查。明確 PASS、可能有副作用的工具、其他未涵蓋的背景
來源不因空白而重試。這不是參考版完整共用 runtime 或三次重試。
群組查詢後的單次補送亦要求完整成功的唯讀工具證據，並將私人
草稿與工具上下文限制在 32 KB；被模型捕捉的工具錯誤會結束
原有工具活動，不會因此再啟動提醒。

人工回答信箱問題後的單次補送也使用相同的完整成功查詢證據及
32 KB 私人草稿／工具上下文上限；過大的草稿不會觸發補送。
這仍只涵蓋既有信箱問題回覆路徑，並非參考版的完整共用 runtime。
外部頻道 incoming wake 的補送另有自己的既定行為：私人草稿、
工具參數及結果的負載累計超過 32 KB 時不啟動提醒，跨工具
呼叫也會合計；超限後會丟棄已收集的補送上下文。這是負載
大小限制，不包含所有協定中繼資料或原始請求。

私聊另涵蓋已送出一則本地文字、隨後成功完成內建唯讀查詢但
沒有結尾回覆的情況，提醒最多一次且不重跑查詢；外部送件、
附件、其他工具或已用完兩則上限不納入，並非完整 closing nudge。
人類發起的群組訊息、已核准的群組委派與已審閱的背景 routine
也支援相同的受限情況。成員、停止、帳號與 routine 授權檢查
沿用原回合，routine 記憶查詢仍需原先獨立核准。其他 host 及
更廣泛的結尾補送尚未涵蓋。

## 記憶證據的來源

參考版的回合結算會排除 hidden 和空白 prompt，並依 store 能力或
`isMemorableExchange` 決定是否記錄證據。Filicon 維持獨立啟用、
帳號與代理人隔離，以及候選審閱；不把兩者視為相同授權。
群組問題卡的選項、自訂回覆與略過通知均由卡片流程產生，現在與
私聊卡片回覆一致，不作為新的記憶候選、episode 或合成證據；
一般人類群組訊息仍沿既有設定處理。

## 解鎖後的附件與討論串回歸

2026-11-02 在 macOS 解鎖狀態，以產品來源 `1393a6d` 重跑
附件儲存、討論串附件草稿恢復、私聊送出、發布失敗恢復及原生
討論串面板，共 **84 個 Swift Testing tests／5 suites** 通過。
先前因受保護檔案拒讀而未完成的 pending send 恢復、已固定附件
與刪除根訊息恢復均通過；窄版與寬版視窗附檔送出測試也通過。
日誌為 `.build/validation/direct-thread-unlocked-2026-11-02.log`。
這是相關範圍回歸，並非全專案測試、真人操作或外部服務驗收。

## 後續順序

1. 繼續核對 AGENT-02 的跨程序 thread 同步與其他 fork 行為；
   群組及私聊同對話標記、私聊原生面板、基本
   搜尋導航與後續回合已接入保存與回覆路由。
2. 核對 AGENT-04 共用補送的精確進入條件及已公開結果，和 fork
   的取消／重播生命週期一起設計，避免把副本或提醒當成完整 runtime。
3. AGENT-01 以 reference 回合抽取及 episode 的實際觸發條件對照
   現有 opt-in 設定；UI-04 按具體渲染差異處理。AUTO-03 的可信
   人類身分與真實平台驗收須有對應服務，不以猜測身分替代。
