# 完成驗收入口（2026-09-27）

## 分享重新審閱的視窗操作驗證（2026-11-01）

隔離群組與測試模型的 SwiftUI 視窗接收實際滑鼠事件：先編輯
文字、變更成員並嘗試舊審閱送出，確認未送出；接著點重新
審閱與送出，確認編輯文字保留且只有新成員收到。原生測試
視窗以固定尺寸與位置點擊，屬自動化操作，不代替真人驗收。
`share-retry-ui-action-final-20261101.log` 的 21 tests／3 suites
及 41 tests／2 suites 通過；原生建置及套件簽章見
`share-retry-ui-action-native-20261101.log`、
`share-retry-ui-action-verify-20261101.log`。
`share-retry-ui-action-v1` 因測試文字辨識逾時失敗；`v2` 至 `v4`
完成送出但在測試視窗關閉時異常終止，設定視窗不在關閉時自動
釋放後重跑通過。未使用真實模型，AGENT-02／04 維持 partial。

## 分享預覽重新審閱群組（2026-11-01）

群組審閱失效或失敗時，同一分享視窗可重新觸發審閱；保留已
編輯文字與請求，送出仍須持有有效成員審閱。模型整合測試以
群組成員變更確認舊審閱失效、重新取得相同群組的新成員，並
只向新成員送出已編輯文字。`share-review-retry-final-20261101.log`
的 21 tests／3 suites 和 40 tests／2 suites 通過；七語各 1,947
keys 無缺漏。原生建置與簽章見 `share-review-retry-native-20261101.log`
及 `share-review-retry-verify-20261101.log`。測試嘗試在離屏視窗
直接尋找 SwiftUI 按鈕（`share-review-retry-v2` 至 `v4`）失敗，
不能視為當時的按鈕點擊驗證；後續自動化視窗操作見上節。
`v1` 為測試程式並行隔離編譯錯誤。
真人操作及真實模型仍待，AGENT-02／04 維持 partial。

## 清單項目開頭的空圍欄（2026-11-01）

空圍欄可直接跟在無序及有序清單標記後，保留後續項目與
頂層公式；退回頂層的圍欄維持獨立解析。`list-start-empty-fence-red-20261101.log`
重現五種標記的缺陷；`list-start-outdent-v2-20261101.log` 重現
無後續內容時的退回頂層邊界。修正後
`list-start-empty-fence-final-20261101.log` 的 60 tests／4 suites
和 32 tests／3 suites 通過，包含聊天連結與相關圖表、公式回歸。
原生建置與套件簽章見 `list-start-empty-fence-native-20261101.log`
及 `list-start-empty-fence-verify-20261101.log`；UI-04 維持 partial。

## 清單中的空程式碼圍欄（2026-11-01）

對相鄰開閉的空圍欄，以加入臨時內容的記憶體副本交由 Foundation
確認是否屬於清單，識別後仍使用原始訊息呈現。測試涵蓋三種
換行、連續空圍欄、頂層圍欄、程式碼內的圍欄字串、HTML 和
後續清單連結。`empty-nested-fence-red-20261101.log` 重現原問題；
`empty-nested-fence-final-20261101.log` 的 58 tests／4 suites 和
31 tests／3 suites 通過。原生建置與套件簽章見
`empty-nested-fence-native-20261101.log`、
`empty-nested-fence-verify-20261101.log`；UI-04 維持 partial。

## 清單中的非空程式碼圍欄（2026-11-01）

清單內有內容的圍欄由 Foundation 區塊範圍識別並留在原有容器，
不再拆成頂層程式碼。Foundation 對未閉合巢狀圍欄的來源範圍
可能延伸到下一項；現在以後續非程式碼呈現位置截斷範圍，讓
下一項文字、公式與網址可正常處理，程式碼內網址仍不自動
預覽。當時空巢狀圍欄缺少 Foundation 呈現範圍，後續修正見上節。

`nested-fence-red-20261101.log` 重現清單拆開及後續公式遺失；
`nested-fence-final-20261101.log` 的 55 tests／4 suites 和
32 tests／3 suites 通過，涵蓋 LF／CRLF、引用、後續頂層區塊、
網址隔離及離線圖表。原生建置與套件簽章見
`nested-fence-native-20261101.log`、`nested-fence-verify-20261101.log`。
UI-04 維持 partial。

## 程式碼圍欄的共同縮排（2026-11-01）

依 [CommonMark 圍欄規則](https://spec.commonmark.org/0.31.2/#fenced-code-blocks)，
開頭圍欄前有一至三格時，內容行移除最多相同的縮排，保留剩餘
相對縮排；部分消耗的 Tab 以剩餘欄數空格表示。程式碼、未結束
圍欄及 Mermaid 圖使用相同行為，儲存的原文不變。測試涵蓋兩種
圍欄、LF／CRLF、零至三格、Tab、空白行及程式碼網址不預覽。
`fence-indent-red-20261101.log` 首次因測試參數宣告編譯失敗；
修正後 `fence-indent-red-v2-20261101.log` 重現原產品缺陷。
`fence-indent-final-20261101.log` 的 52 tests／4 suites 與
30 tests／3 suites 通過；`fence-indent-real-engine-20261101.log`
另驗證從縮排原文到實際 WebKit Mermaid 心智圖的呈現。原生建置
與套件簽章見 `fence-indent-native-20261101.log`、
`fence-indent-verify-20261101.log`；UI-04 維持 partial。

## 訊息中的跨平台換行（2026-11-01）

原解析器以單一 LF 字元切行，Swift 把 CRLF 視為一個字元，
因而漏拆 Windows 換行；CR 同樣有問題。現在解析器、程式碼
範圍、公式掃描及 Mermaid 行數檢查一致處理 LF、CRLF、CR，
顯示時以 LF 組合內容，不改原始訊息。測試涵蓋混用換行、
程式碼、表格、區塊公式、隱藏程式碼網址與圖表行數邊界。
`markdown-line-endings-red-20261101.log` 先重現上述缺陷；
`markdown-line-endings-final-20261101.log` 的 49 tests／4 suites
及 30 tests／3 suites 通過，包含實際離線 Mermaid 引擎；新增
混合換行的最終聚焦回歸見 `markdown-line-endings-mixed-20261101.log`
（3 tests／2 suites 及 1 test／1 suite）。原生建置與套件驗證見
`markdown-line-endings-native-20261101.log`、
`markdown-line-endings-verify-20261101.log`。UI-04 維持 partial。

## 代理人提案指定 PR 的 CI 例行任務（2026-11-01）

代理人可提案指定 PR head CI 通過／失敗條件，提供確切儲存庫、
目標分支及 PR 編號，並可放入條件組合。完整條件進入既有核准
畫面，畫面提示需先手動建立相符的已驗證路由；提案不設定連線、
路由或憑證。錯誤條件在核准前拒絕，事件仍由既有 PR、分支與
驗證範圍比對。`agent-pr-ci-v2-20261101.log` 的 138 tests／
3 suites，以及 App 的 2 tests／1 suite（88 個核准生命週期情境、
175 個七語畫面情境）通過。首次 `agent-pr-ci-v1-20261101.log`
因新增測試的非同步呼叫寫法編譯失敗，已修正後重跑。原生建置
及套件簽章見 `agent-pr-ci-native-20261101.log` 和
`agent-pr-ci-verify-20261101.log`；未使用真實 GitHub 或模型，
AUTO-03 維持 partial。

## 分享預覽按需載入較早訊息（2026-11-01）

私聊節錄預覽可分批瀏覽較早的合格訊息，必要時讀取本機資料庫
較早頁面；候選上限為 100 則、合計 256,000 bytes。載入不會
送出內容，使用者仍須手動選取並審閱，接收群組也會重新審閱。
最終共享文字維持 4,000 字元及 16,000 bytes，附件不複製。
訊息畫面只在點擊時建立快照；載入前後核對帳號、對話、來源
綁定與原訊息。測試涵蓋資料庫分頁、來源變更及過期訊息身分；
`chat-context-paging-final-v2-20261031.log` 的 21 tests／3 suites
及 41 tests／3 suites 通過，七語字串核對通過；原生建置與套件
簽章驗證見 `chat-context-paging-native-final-20261031.log` 和
`chat-context-paging-verify-final-20261031.log`。未使用真實
模型，AGENT-02／04 維持 partial。

## 指定 Pull Request head 的 GitHub CI（2026-10-31）

已驗證入口可選同儲存庫開啟中 PR 及其目標分支，核對當前 PR
head 的已回報 checks／statuses，並發出獨立的 PR CI 事件。手動
例行任務需明確選擇 PR CI、分支及 PR 編號；分支 CI 不會接收。
保留名稱與 App 來源、待查和重啟恢復；fork、PR 關閉、目標分支
不符及 head 變動不產生結果。這不涵蓋測試合併提交、合併佇列、
分支保護或可合併性；未連接真實 GitHub，AUTO-03 維持 partial。
`github-pr-head-v3-20261031.log` 的 75 tests／2 suites 與
`github-pr-head-final-v2-20261031.log` 的 12 tests／2 suites、
18 tests／2 suites 通過（部分測試重疊）。涵蓋本機簽章事件至
指定例行任務、待查重啟、不同 PR 隔離、模型提案限制與七語
畫面；最終原生建置和套件簽章見 `github-pr-head-native-final-v2-20261031.log`
及 `github-pr-head-verify-final-v2-20261031.log`。

## 挑選多則私聊文字分享至群組（2026-10-31）

當時使用者可在私聊節錄審閱時，選擇最多 20 則已載入的較早可
分享訊息；後續按需載入見上節。選取文字先加入編輯框，再向
已審閱的群組送出。保留原有最終
字數與大小限制；未選文字、附件與工具紀錄不自動分享。合併
內容標示為使用者編輯，並在後續推論提示模型不可視為逐字證據。
`chat-context-batch-final-20261031.log` 的 45 tests／5 suites
與 35 tests／2 suites 通過；七語畫面與字串核對通過。原生建置
及簽章見 `chat-context-batch-native-final-20261031.log` 與
`chat-context-batch-verify-final-20261031.log`。未使用真實模型，
AGENT-02／04 維持 partial。

## GitHub CI 來源條件的版本相容保護（2026-10-31）

有 App 條件的路由在舊版已知會驗證的名稱欄位保存拒絕標記；
新版啟動時先持久升級上一版路由，條件被移除但標記仍在的路由
不會通過新版 CI 驗證。以 `5dd340d`、`103a88f` 的真實設定
驗證程式編譯測試，兩者均拒絕標記；這不保護已緩存舊設定的
程序、早於名稱驗證的版本或不協作的並行寫入。
設定畫面對無效 CI 路由顯示重新建立提示；七語字串核對通過。
`github-ci-compat-final-20261031.log` 有 69 tests／2 suites 與
15 tests／2 suites 通過；新增的實際監聽器降級測試與相關案例見
`github-ci-compat-downgrade-20261031.log` 的 3 tests／1 suite。
最後設定及相容性聚焦回歸見 `github-ci-compat-ui-final-20261031.log`；
最終原生及套件驗證見 `github-ci-compat-native-final-20261031.log`
和 `github-ci-compat-verify-final-20261031.log`。
未連接真實 GitHub，AUTO-03 維持 partial。

## GitHub CI 指定檢查來源 App（2026-10-31）

驗證路由可手動指定 check-run 名稱與 GitHub App 數字 ID；不同
App 的同名檢查與提交狀態不能滿足此條件。缺少匹配時仍受原有
有限重查與重啟期限限制，兩次快照之間的來源變更不產生結果。
舊路由相容；此功能不讀取 GitHub 保護規則或判斷 PR 可否合併。
`github-ci-app-source-v2-20261031.log` 的核心 67 tests／2 suites
及 `github-ci-app-source-ui-v3-20261031.log` 的 15 tests／2 suites
通過，包括錯誤或缺少 App、同名狀態、來源變更、重啟後等待及
七語畫面。原生建置及套件驗證見 `github-ci-app-source-native-v3-20261031.log`
與 `github-ci-app-source-verify-v3-20261031.log`。未連接真實 GitHub，
AUTO-03 仍為 partial。
不支援此欄位的舊版程式不能提供來源 App 身分驗證，且重寫路由
可能丟失此欄位；不對混用舊版程式的情況提供此保證。

## 純附件訊息的文字連結導覽（2026-10-31）

純圖片和文件訊息可在群組、完整載入的私聊及相同代理人信箱中
透過短編號連結返回原訊息。模型目錄僅標示附件存在，導覽不會
讀取附件。既存純遠端畫廊紀錄也能取得短編號並參與討論串及
反應；仍執行來源、重複與先後順序檢查。舊頁未載齊時保守拒絕。
`media-reference-red-20261031.log` 重現六個失效案例；
`media-reference-final-20261031.log` 為 40 tests／6 suites 與
39 tests／4 suites 通過，含 App PDF、私聊和信箱導覽。
原生建置及套件驗證見 `media-reference-native-20261031.log`、
`media-reference-verify-20261031.log`；未使用真實模型，
AGENT-02／04 維持 partial。

## 私聊節錄附件提示（2026-10-31）

私聊節錄分享僅傳文字；現在會辨識本機附件、遠端檔案及遠端
圖片，於審閱、群組紀錄與模型上下文標示附件未包含，不帶出
附件檔名或網址。測試涵蓋無附件、三種附件、編輯、後續群組
回合及重開；`chat-excerpt-media-final-20261031.log` 為
17 tests／2 suites 與 10 tests／1 suite 通過。arm64 Debug App
建置及套件簽章驗證見 `chat-excerpt-media-native-20261031.log`
與 `chat-excerpt-media-verify-20261031.log`。此標記不回填舊
節錄，未使用真實模型，AGENT-02／04 維持 partial。

## 群組 PDF 的中斷恢復（2026-10-31）

新送出先在附件索引保存有界待完成紀錄，再建立引用及保存群組
訊息。參與此版協定的程序使用穩定的非等待檔案鎖；重開或下次
送出時，依磁碟群組紀錄判斷保留／修復已保存附件，或移除未
保存訊息的引用。引用清理與紀錄刪除可重放；損壞、識別衝突、
不安全連結與缺少位元組均保守保留。鎖忙碌時跳過永久垃圾回收。

`group-pdf-recovery-related-final-20261031.log` 的 31 tests／3 suites
及 75 tests／4 suites 通過，涵蓋部分引用、已保存訊息的引用修復、
損壞群組資料、連結檔、兩個程序持鎖與實際 App 重啟。原生建置與
套件簽章驗證見 `group-pdf-recovery-native-final-20261031.log` 及
`group-pdf-recovery-verify-final-20261031.log`。

這不是跨群組 JSON 與附件索引的單一交易，也不能識別舊版留下、
沒有待完成紀錄的無主引用。其他不參與鎖的程序及群組一般寫入
仍有既有跨程序限制；測試中的中斷以持久紀錄與 App 重啟模擬。

## 使用者在群組附加 PDF（2026-10-31）

群組輸入欄新增 PDF 選取、草稿及接收範圍提示；最多四份、每份
5 MB 且合計 12 MB，需為有效且未鎖定的 PDF。送出前核對每位
接收成員的模型支援與暫存檔完整性，新增附件引用後才保存群組
訊息；失敗保留草稿，移除、停止、帳號或成員變更可撤銷舊送出。
本次文件可與圖片一起送達；舊文件或其他群組的草稿不能透過
後續回合及代理人委派重播。私人草稿提醒沿用原有發布與核准限制。

`group-pdf-final-v5-20261031.log` 的 25 tests／3 suites 和 73 tests／
5 suites 通過，包含圖片混合及儲存失敗重試；最終大小上限與
文件流程記於 `group-pdf-focused-v3-20261031.log`（11 tests／1 suite）。
七語各
1,924 keys 無缺漏，繁中實際輸入畫面記於
`group-pdf-ui/group-pdf-composer-zh-Hant.png`。原生建置及套件簽章
驗證見 `group-pdf-native-v5-20261031.log` 和
`group-pdf-verify-v5-20261031.log`。首次相關回歸
`group-pdf-related-final-20261031.log` 因重開後時間戳精度的測試比對
失敗，改以檔案識別、大小、近似時間及實際讀取位元組驗證後通過；
另一輪附件生命週期大量同步測試因並行等待逾時而中止，未算通過。

附件引用與群組訊息使用不同儲存體；程序若在建立引用和保存
訊息之間中斷的後續恢復見上節，仍非跨儲存原子交易。未使用
真實模型或外部帳號，非 PDF 文件與真人驗收仍待。

## 縮排程式碼、公式與網址預覽（2026-10-31）

`indented-code-red-20261031.log` 重現頂層縮排程式碼內公式被拆出、
網址進入自動預覽，以及巢狀縮排程式碼網址被預覽。現在依 Markdown
區塊解析結果將頂層縮排程式碼輸出為文字程式碼區塊；巢狀程式碼
仍留在原容器，公式掃描略過程式碼行，自動預覽也不掃描這些行。
無法取得區塊位置時，自動預覽保守停用。

`indented-code-related-final-20261031.log` 的 35 tests／2 suites 及
32 tests／2 suites 通過；一般縮排段落及程式碼網址預覽另以
`indented-code-preview-final-20261031.log` 的 3 tests／1 suite 驗證。
原生建置與封裝簽章驗證見
`indented-code-native-final-20261031.log` 及
`indented-code-verify-final-20261031.log`。完整巢狀 Markdown 語法、
最低 macOS 與真人畫面仍待驗收。

## Markdown 表格與程式碼區塊邊界（2026-10-31）

`markdown-block-boundary-red-20261031.log` 重現縮排文字、標題、
引用與清單誤判為表格，以及縮排圍欄被錯當作真正的開始或結束。
現在頂層表格檢查標頭的區塊標記與縮排、分隔列縮排；圍欄檢查
縮排與反引號資訊字串，淺縮排及自動連結標頭仍支援。

`markdown-block-boundary-related-20261031.log` 的 32 tests／2 suites
和 29 tests／2 suites 通過，涵蓋 Markdown 解析、聊天投影、表格
連結與行內公式；原生建置與套件簽章見
`markdown-block-boundary-native-20261031.log` 及
`markdown-block-boundary-verify-20261031.log`。沒有宣稱支援完整
巢狀區塊或全部 GFM 語法；真人畫面與最低 macOS 尚待驗收。

## 一般私聊分支的資料庫交易（2026-10-31）

`ordinary-branch-transaction-red-20261031.log` 的 App 測試重現
來源被另一連線綁定、隱藏、改模型或刪除後，舊預覽仍建立分支。
現在一般私聊與代理人私聊共用交易內的來源及目的地檢查，讀取
最新資料後才寫入獨立文字副本；一般來源必須仍未綁定。另以兩個
獨立連線驗證等待寫入期間的十種變更，包括其他聊天及目標 ID。

首次相關回歸 `ordinary-branch-transaction-related-20261031.log` 中，
兩組同步閘門測試大量並行導致等待逾時；調整案例為依序執行後，
`ordinary-branch-transaction-related-final-20261031.log` 的
8 tests／2 suites 和 40 tests／2 suites 通過。原生建置與封裝簽章驗證見
`ordinary-branch-transaction-native-20261031.log` 及
`ordinary-branch-transaction-verify-20261031.log`。測試使用同程序
的獨立連線；交易前其他程序改變再還原，以及交易後其他寫入者以
舊快照覆蓋資料的情況仍不保證；未使用真實模型。

## 代理人私聊分支的資料庫交易（2026-10-31）

`branch-concurrent-red-20261031.log` 以兩個 ConversationStore／SQLite
連線重現等待最終寫入時的來源變更與其他聊天遺失。現在取得
SQLite 寫入交易後才重新讀取來源、唯一綁定和整份最新資料，
再寫入未綁定文字分支；保留原有的使用者取消及來源租約保護。

`branch-concurrent-related-20261031.log` 的 7 tests／2 suites 與
39 tests／2 suites 通過，涵蓋十種跨連線變動、來源租約及 App
流程；`branch-concurrent-persistence-20261031.log` 的 60 tests／
5 suites 通過。原生建置與封裝簽章驗證見
`branch-concurrent-native-20261031.log` 及
`branch-concurrent-verify-20261031.log`。測試使用同程序的獨立
連線；交易前其他程序改變再還原，以及交易後其他寫入者以舊快照
覆蓋資料的情況仍不保證；普通未綁定聊天的後續支援見上節。

## 代理人私聊的獨立文字分支（2026-10-31）

`bound-direct-branch-red-20261031.log` 重現已綁定代理人的私聊
無法建立文字分支。現在可審閱文字與模型並建立獨立、未綁定的
普通聊天；不帶入代理人的身分、指示、記憶、工具、卡片或附件，
建立時不呼叫模型。來源帳號、可見性、唯一綁定或模型設定變更
會撤銷舊預覽，資料庫寫入亦核對原來源租約及唯一綁定。

`bound-direct-branch-related-20261031.log` 的 6 tests／2 suites
及 39 tests／2 suites 通過，涵蓋來源變更、重綁與寫入取消；修正
測試畫面的預覽生命週期後，`bound-direct-branch-focused-final-20261031.log`
的 12 tests／1 suite 通過並輸出七語明暗畫面。七語字串檢查、
arm64 Debug 建置及套件簽章驗證見
`bound-direct-branch-localization-20261031.log`、
`bound-direct-branch-native-20261031.log` 和
`bound-direct-branch-verify-20261031.log`。跨連線寫入的後續補強
見上節；未使用真實模型，完整 session fork 仍未完成。

## CI 脈絡等待後重新核對快照（2026-10-31）

`ci-after-preflight-red-20261031.log` 重現已驗證 CI 在等待脈絡
期間遇到分支、檢查或結果變動，仍交付舊摘要。現在有交接恢復
的路由在脈絡檢查成功後重新讀取分支及一份完整快照，與原本兩次
一致快照產生的摘要比對；不一致回 503，讀取失敗不消耗 nonce。
重新讀取後也檢查路由版本、監聽器與簽章時效。

追加「過期時不讀取 GitHub」的預檢前，`ci-after-preflight-related-20261031.log`
的 72 tests／2 suites 及 23 tests／2 suites 通過；最終快照、撤銷、時效與失敗重試的
6 tests／1 suite 記於 `ci-after-preflight-focused-final-20261031.log`。
原生建置及套件簽章驗證記於 `ci-after-preflight-native-final-20261031.log`
及 `ci-after-preflight-verify-final-20261031.log`。

此確認至少增加五次 GitHub 讀取，分頁時可能更多；最後快照之後
仍可能出現新檢查。未使用真實 GitHub 或模型。

## 立即完成的 GitHub CI 交接恢復（2026-10-31）

`ci-immediate-recovery-red-20261031.log` 重現首次或短暫重查後
已完成的 CI 沒有保存待交接摘要。現在這兩條路徑與防重紀錄
一起原子保存提交及結果摘要，然後交給事件 hub；佇列重啟遺失時
在原有嘗試與期限內重新驗證。相同路由與提交有未完成工作，或
恢復容量已滿時，回覆 503 並保留防重重試，避免覆寫不同結果。

`ci-immediate-recovery-related-20261031.log` 的 68 tests／2 suites
及 23 tests／2 suites 通過；最終交接、容量及自然重試的
6 tests／1 suite 記於 `ci-immediate-recovery-focused-final-20261031.log`。
原生建置及套件簽章驗證記於 `ci-immediate-recovery-native-20261031.log`
及 `ci-immediate-recovery-verify-20261031.log`。

沒有新增 webhook 原文或憑證儲存。程序在佇列回覆前中斷，可能
恢復原本會被拒收的已驗證工作；來源是否自動重送依平台而定。
去重 claim 先於實際執行，不能保證執行完成；未使用真實 GitHub
或模型，這不是完整持久佇列。

## 背景 GitHub CI 結果的佇列交接恢復（2026-10-31）

背景待查得到驗證結果時，先保存其有界 `github-ci:` 摘要，再交給
事件 hub。已排隊的結果不消耗額外 GitHub 嘗試，只有本機持久
event claim 才結束工作；若佇列在重啟後消失，仍須在原有六次及
十分鐘上限內重新核對分支與 CI。摘要儲存失敗不交付；撤銷路由
後不重送。沒有新增 webhook 原文或憑證儲存。

`ci-receipt-related-final-20261031.log` 的 102 tests／3 suites 及
23 tests／2 suites 通過；最後 4 tests／1 suite 記於
`ci-receipt-focused-final-20261031.log`。原生建置及套件簽章驗證分別記於
`ci-receipt-native-final-20261031.log` 與 `ci-receipt-verify-final-20261031.log`。
待查上限仍為 16 筆；立即完成的 CI 通知恢復見上節。本機
event claim 先於執行，不能保證已執行或所有匹配任務均完成；
此功能不構成完整持久佇列，亦未使用真實 GitHub 或模型。

## 背景 GitHub CI 的執行脈絡檢查（2026-10-31）

`ci-followup-preflight-red-20261031.log` 重現背景結果略過脈絡
檢查。現在背景重查先經 host 的獨立脈絡檢查；失敗時不讀 GitHub，
保留待查記錄並消耗既有嘗試次數。脈絡可用後才重新讀取分支與
CI 快照，防止沿用等待前的狀態。等待或讀取期間撤銷路由、停止
監聽器或超過十分鐘時，不交付結果；到期稽核文字也涵蓋無法交付
的情況。

`ci-followup-preflight-final-v2-20261031.log` 的 59 tests／2 suites
及 23 tests／2 suites 通過；最終實際 hub、脈絡、撤銷與期限的
6 tests／1 suite 記於 `ci-followup-preflight-focused-v3-20261031.log`。
原生建置與簽章驗證通過，見
`ci-followup-preflight-native-v2-20261031.log` 及
`ci-followup-preflight-verify-v2-20261031.log`。待查狀態不新增
原始 webhook 或憑證；結果交給記憶體佇列後仍無持久交付保證。
未使用真實 GitHub 或模型。

## Webhook 收件前的執行脈絡檢查（2026-10-31）

原生 App 的 ingress 在保存 replay key 之前透過 hub 核對執行
脈絡，失敗回 503 並保留同一簽章重送機會；已排隊、正在交付或
已消耗的重複事件仍受既有去重及佇列容量限制。等待後重新核對路由版本、監聽器、
簽章時效及 replay key；防重時間從實際保留時起算，不新增
webhook 內容或憑證的持久儲存。

`ingress-preflight-related-20261031.log` 相關 98 tests／5 suites
及 23 tests／2 suites 通過；最後 `ingress-preflight-final-20261031.log`
的 20 tests／1 suite 及 23 tests／2 suites 通過，涵蓋完整簽章
重送、路由 ABA、停止、簽章超時、並行防重與重開。原生建置與
簽章驗證通過，見 `ingress-preflight-native-20261031.log` 及
`ingress-preflight-verify-20261031.log`。

新通知的核對包含所有已保存任務，可能增加收件延遲；HTTP 來源
是否自動重送依平台而定。背景 CI 的脈絡檢查見上節；佇列接受後
的失敗及重啟恢復不由此保證。未使用真實平台或模型。

## 事件等待忙碌代理與前置檢查（2026-10-30）

`event-admission-red-20261030.log` 重現手動執行占用代理時事件
被跳過，以及脈絡查核失敗後重開仍被去重。現在使用記憶體預留
避免並行重複，查核成功後以候選狀態原子保存去重；其他狀態寫入
不會提前保存預留。事件等待代理時重新核對版本、啟用狀態與
原脈絡；等待後按經過時間重新評估執行防護。

`event-admission-related-20261030.log` 的 94 tests／5 suites 和
17 tests／2 suites 通過；`event-admission-final-20261030.log`
最終 17 tests／1 suite 通過，涵蓋儲存失敗、重開重試、並行去重、
忙碌與停用。原生建置與套件簽章通過，見
`event-admission-native-20261030.log`、`event-admission-verify-20261030.log`。
hub 不自動重試失敗的前置查核；已接受 webhook 重送仍受入口防重
約束，程序中斷仍可能遺失等待中事件。未使用真實平台或模型。

## 平台事件批次交接（2026-10-30）

`event-serial-red-20261030.log` 以阻塞中的首次執行與隨後事件
重現第二批遭忙碌拒絕而未執行。修正後同一佇列序列化 sink，
等待中已到期的批次會在前批結束後接續。不同佇列可並行；取消
清除仍在等待佇列中的事件，不取消已取出的批次及其後續分段。

`event-serial-related-20261030.log` 的入口、CI 及執行防護
86 tests／3 suites 通過；`event-serial-final-suite-20261030.log`
的 12 tests／1 suite 通過，涵蓋完整兩批流程、手動排空、獨立
佇列、取消與重用。原生建置與驗證通過，記錄於
`event-serial-native-20261030.log`、`event-serial-verify-20261030.log`。
共用 hub 佇列會讓長執行延後後續批次，記憶體佇列、其他入口忙碌
及防護失敗仍沒有持久重試；未使用真實平台或模型。

## 群組分支與私聊連結的附件缺失提示（2026-10-30）

`group-context-media-red-20261030.log` 重現圖片和文件的公開
文字會進入分支／私聊連結，但沒有逐筆標記附件未複製。現在
有界 `GroupChatExcerpt` 在來源有圖片、文件或遠端附件時保存
可選布林標記；新群組的審閱畫面會逐筆顯示，確認後交給模型。
既有私聊連結只經使用者同意傳送文字，預覽及模型 payload 都
移除逐筆標記，並以通用文字說明附件不可用。原始文字與不帶
附件的既有編碼相容，只有附件而無文字仍省略。

`group-context-media-final-20261030-v3.log` 的 61 tests／6 suites
通過，涵蓋圖片、文件、保存重開、模型輸入、舊資料、私聊
預覽及 64 KB 邊界。私聊的預覽和模型 payload 都不帶逐筆
標記，且相同文字在有／無附件時取得相同快照。
`group-context-media-localization-20261030.log` 七語各 1,915 keys
無缺漏；七語明暗預覽記錄於 `group-context-media-ui-20261030.log`，
繁中淺色已抽查。
arm64 Debug App 建置及套件簽章驗證通過，記錄於
`group-context-media-native-20261030-final.log` 與
`group-context-media-verify-20261030.log`。

新群組的標記會揭露來源訊息是否有附件，但不複製檔名、資料、
位置或權限；建立前預覽。舊分支沒有標記，無法推導其原始
附件，舊版 App 重寫也可能丟失新欄位。未用真實模型，
AGENT-02／04 維持 partial。

## GitHub CI 等待指定檢查名稱（2026-10-30）

`github-ci-required-names-red-20261030.log` 重現指定但不存在的
檢查仍被當成 CI 成功。現在路由可保存最多 50 個精確名稱；每個
名稱須出現在 check-run name 或 status context，全部已回報檢查
仍參與結果。缺少名稱為 pending，可經既有背景／重啟重查；快照
間名稱改變會拒絕，舊設定缺少新欄位保持原行為。名稱清單不
證明應用來源或 GitHub 的實際 required checks，也不查 rulesets。

`github-ci-required-names-related-20261030.log` 的 42 tests／3
suites 通過；更新輸入錯誤提示及重啟案例後，
`github-ci-required-names-final-20261030.log` 的 9 tests 通過。
`github-ci-required-names-same-status-20261030.log` 補驗同名 check
成功但 status 失敗；七語字串記錄於
`github-ci-required-names-localization-20261030.log`。arm64 Debug
App 建置與套件、deep strict 簽章驗證分別記錄於
`github-ci-required-names-native-20261030.log` 及
`github-ci-required-names-verify-20261030.log`。

[GitHub 分支保護 API](https://docs.github.com/en/rest/branches/branch-protection#get-status-checks-protection)
使用 Administration read，且[同名 check 與 status 均須通過](https://docs.github.com/en/pull-requests/how-tos/merge-and-close-pull-requests/troubleshooting-required-status-checks)。
本功能依使用者清單保守等待全部已回報結果，並非完整分支保護
或 PR 可合併性判定。未用真實 GitHub，AUTO-03 維持 partial。

## GitHub CI 通知交接時保存待查工作（2026-10-30）

`github-ci-atomic-handoff-red-20261030.log` 重現在接收佇列回覆
前只有防重送記錄、尚無待查資料。現在已驗證的 pending SHA 與
兩項 replay keys 在同一狀態檔保存，然後才交給事件佇列；等待
回覆時中斷可由既有有限重啟機制恢復。明確拒收會釋放自己的
replay keys；只有同一提交的所有尚未接受請求都拒收，才移除
其待查記錄。持久保存失敗不交給佇列，其他已接受請求保留。
延遲到達的 listener ready 不會提早啟動仍在等待回覆的工作。

`github-ci-atomic-handoff-related-20261030.log` 的 36 tests／3
suites 通過；其後加入 ready callback 保護與失敗案例，最終
`github-ci-atomic-handoff-final-20261030.log` 的 6 tests 通過，
涵蓋等待中恢復、並行接受與拒收、拒收後重試、持久保存失敗、
路由撤銷和延遲 ready。arm64 Debug App 建置及套件、deep strict
簽章驗證分別記錄於 `github-ci-atomic-handoff-native-20261030.log`
與 `github-ci-atomic-handoff-verify-20261030.log`。

此設計在回覆未知時選擇恢復已驗證工作，可能處理原佇列後來
會拒收的通知；不能保證已送到記憶體事件佇列的結果在執行前
崩潰後仍保留，也未提供同資料目錄的跨程序互斥。未使用真實
GitHub，AUTO-03 維持 partial。

## 帶附件訊息的私聊文字分支（2026-10-30）

`direct-branch-attachment-red-20261030.log` 重現圖片及文件
訊息的文字無法作為分支起點。現在保留符合條件的文字，預覽
標示每筆未複製附件，並在複製的文字加入在地化提示；該提示
會隨新聊天保存並提供給下一次模型請求。附件資料、檔名及
metadata 均不複製；無文字的附件訊息仍不支援。

`direct-branch-attachment-related-20261030-v2.log` 的 23 tests／
4 suites 通過；圖片及文件均測到保存與新請求，確認無附件
bytes／metadata。`direct-branch-attachment-reopen-20261030.log`
另用新儲存庫實例重開驗證。七語各 1,910 keys，見
`direct-branch-attachment-localization-20261030.log`。arm64 Debug
建置及套件、deep strict 簽章驗證記錄於
`direct-branch-attachment-native-20261030.log` 與
`direct-branch-attachment-verify-20261030.log`。初輪 UI 測試
卸載畫面時關閉了同一份預覽，且在 bootstrap 前註冊的假模型被
覆寫；分離預覽並調整註冊順序後重跑通過。未使用真實模型，
AGENT-02／04 維持 partial。

## 私聊文字討論分支（2026-10-30）

在普通未綁定代理人的聊天，以所選訊息建立經預覽的獨立文字
快照，新聊天／訊息有新 ID，模型設定沿用來源，內容最多 40 筆
且 JSON 不超過 64 KB。含工具、卡片、外部／代理訊息或內部訊息連結的列不複製；
附件訊息的後續文字支援見上節，其他非文字 metadata 不帶入。來源與
新聊天不持續同步，綁定代理人的聊天後續支援見上節。建立不執行模型，
新請求才送出預覽文字；尚非完整 session fork。跨連線寫入的
後續交易補強見上節。

`direct-text-branch-related-20261030-final.log` 的 22 tests／4
suites 通過，含首次送出、重開、上限、內部連結排除、取消與
七語畫面；`direct-text-branch-localization-20261030.log` 七語各
1,908 keys 無缺漏。arm64 Debug 建置及套件、deep strict 簽章
驗證記錄於 `direct-text-branch-native-20261030-final.log` 與
`direct-text-branch-verify-20261030.log`。
初次編譯因測試程式非同步斷言與換行錯誤失敗，修正後重跑；
曾在驗證執行時修改來源與測試，該輪混合版本的失敗不當結果。
未使用真實模型，AGENT-02／04 維持 partial。

## 群組例行任務草稿的發布提醒（2026-10-30）

`routine-group-draft-red-20261030.log` 重現手動、排程與事件
入口留下私人草稿後沒有群組結果。修正只接受目前 run ID 的
routine seed，沿用原執行 lease、群組成員與發布工具；提醒
不自動公開草稿、不新增工具權限，也不把外部事件當成授權。
`routine-group-draft-related-20261030.log` 53 tests／5 suites
通過，涵蓋三種入口、PASS、靜默、既有發布、停止、撤銷、
帳號變更、群組委派及優先中止；`routine-group-draft-other-tool-20261030.log`
補驗其他工具失敗後不提醒。七語成本說明與畫面渲染記錄於
`routine-group-draft-localized-20261030.log`。arm64 Debug App 建置
及套件、deep strict 簽章驗證分別記錄於
`routine-group-draft-native-20261030.log` 與 `routine-group-draft-verify-20261030.log`。
未用真實模型或外部事件服務，AGENT-02／04 維持 partial。

## 群組委派草稿的發布提醒（2026-10-30）

`group-peer-draft-red-20261030.log` 重現群組收到委派後，成員
只留下私人草稿而未產生公開回覆。現在僅對新到、精確匹配已保存
的純文字 peer 訊息，在原群組回合與原成員執行 lane 提供一次
受限發布提醒。提醒不是新的人類要求或工具授權；PASS、已有
發布或反應、其他非可信查閱工具，以及停止或成員撤銷均保留
原有防線。額外模型 pass 可能產生成本，未使用真實模型。

`group-peer-draft-related-20261030.log` 的 49 tests／4 suites
涵蓋群組工具、回覆及優先中止；`group-peer-draft-host-20261030-v2.log`
補驗原始委派格式、已發布、PASS、靜默、失敗的其他工具、停止
及成員變更。首次其他工具 fixture 因輸入格式錯誤在執行前被
拒絕，不能證明工具執行後的行為；修正 fixture 後通過。
`group-peer-draft-broadcast-20261030.log` 另有 8 tests／1 suite，
包含實際 App 從核准委派至群組發布、私人內容隔離及重開。
arm64 Debug App 建置與套件、deep strict 簽章驗證記錄於
`group-peer-draft-native-20261030.log` 及 `group-peer-draft-verify-20261030.log`。
AGENT-02／04 維持 partial。

## GitHub CI 待查工作重啟恢復（2026-10-30）

待查資料只保存路由、SHA、收到時間與已用次數，且在每次 API
讀取前保存次數。原監聽器恢復時，十分鐘內尚有額度的工作以
精簡事件重新核對 GitHub；原 webhook 的 raw 內容不會跨重啟
保留。停止監聽或路由變更會撤銷資料，重開不能重置額度。

`github-ci-restart-final-20261030.log` 的 34 tests／3 suites 通過，
包含重開、過期、額度、現有接收器及七語設定畫面；
`github-ci-restart-revocation-20261030.log` 另確認三種撤銷後
磁碟記錄清除。arm64 Debug App 建置與套件、deep strict 簽章
驗證記錄於 `github-ci-restart-native-20261030.log` 與
`github-ci-restart-verify-20261030.log`。這不是持久事件佇列：後續已把待查資料與 replay keys 一併保存；結果送入
記憶體佇列至實際執行前，崩潰仍可能漏掉結果；同資料目錄的多程序也未提供
互斥保證。未連接真實 GitHub，AUTO-03 維持 partial。

## 設定寫入期間的跨 App 確認（2026-10-30）

授權檔鎖從撤銷授權延伸至目前 App 偵測到且參與協定的成員、
代理身分與可見性寫入結束，新確認的版本讀取和保存均使用同一把非等待鎖。鎖
忙時其他確認及設定變更可能需重試。異常和程序退出會釋放鎖，
已撤銷授權不會復原。對話刪除仍沿用原有撤銷流程，不能保證
撤銷後至刪除完成之間的新確認；舊版及直接修改不在協定內。

初次嘗試將刪除也持鎖時，`twoFailedDeletionsRetryTheirOwnTargetsIndependently`
暴露不同聊天並行刪除被阻擋；已恢復既有刪除流程，避免此回歸。
`group-link-authority-fence-targeted-20261030-v2.log` 記錄 41 tests／
4 suites 通過，包括實際暫停可見性寫入、其他 App 確認、舊
確認、代理核准與刪除回歸。arm64 Debug App 建置與套件、deep
strict 簽章驗證分別記錄於 `group-link-authority-fence-native-20261030.log`
與 `group-link-authority-fence-verify-20261030.log`。未用真實模型，
AGENT-01／02／04 維持 partial。

## 跨 App 的舊確認畫面（2026-10-30）

`group-link-review-revision-red-20261030.log` 重現另一個 App 將
成員、代理設定、可見性或封存狀態改變並還原後，舊確認仍能
保存。現在授權檔保存全域審閱版本：參與此協定的授權相關變更
即使沒有已保存連結也會更新版本；保存確認時在同一檔案鎖內
核對。其他正在開啟的確認會保守失效，不相關的已保存連結保留。

`group-link-review-revision-related-20261030.log` 的 55 tests／
6 suites 通過，包含跨 App 還原、重開、其他連結及既有核准流程。
這不能保證其他檔案的跨程序原子交易，撤銷後至設定寫入前新開啟
的確認仍有競態；舊版 App 或直接修改亦不受保護。未用真實模型，
AGENT-01／02／04 維持 partial。
arm64 Debug App 建置、套件及 deep strict 簽章驗證通過，記錄於
`group-link-review-revision-native-20261030-v2.log` 與
`group-link-review-revision-verify-20261030-v2.log`。首次並行建置因
記憶體壓力中止，測試完成後重用建置目錄成功。

## 跨 App 撤銷未載入的群組連結（2026-10-30）

與連結保存使用相同鎖，先重讀持久授權並依代理、群組或聊天
撤銷，再執行人工及經核准的設定變更。失敗則不進行變更；鎖定
期間不等待。已連結的私聊核准修改自身設定可完成，先前被其他
App 撤銷的授權不能因此復活。這只涵蓋接入此機制的入口：
授權刪除與其他檔案修改之間仍非跨程序原子交易，舊版 App、
直接修改及未驗證的競態不在保證範圍，且已送出的文字無法撤回。

`group-link-cross-host-aba-red-20261030.log` 重現五種變更後還原；
`group-link-cross-host-aba-related-20261030-v4.log` 的 53 tests／
6 suites 通過，含雙 App、損壞授權、鎖、模型提出並經核准的
修改及已撤銷的直接回合。初次執行時 macOS 鎖定導致受保護檔案
讀取失敗；解鎖後重跑通過。arm64 Debug App 建置與套件、deep
strict 簽章驗證通過；未用真實模型，AGENT-01／02／04 維持 partial。
`group-link-cross-host-aba-management-20261030.log` 的另外 4 項
代理設定、側邊欄與核准流程回歸通過。

## GitHub 簽章內容的防重送（2026-10-30）

簽章驗證後同時保留原有 delivery ID 與路由範圍的內容 SHA-256，
在有限視窗防止同一簽章內容透過改變標頭重送；佇列明確拒絕時
兩項記錄均可釋放。GitHub 分類只識別支援的 event/action，並
確認 PR／issue 物件類型。不同路由及不同內容仍分開處理。
舊資料中未支援的 GitHub 事件名稱不再觸發。
相同合法內容在視窗內亦會被合併；升級前記錄無摘要，不能追溯
補防護。簽章不涵蓋標頭或可信送達時間，無法驗證首次標頭或
提供永久防重送。[GitHub 官方簽章說明](https://docs.github.com/en/webhooks/using-webhooks/validating-webhook-deliveries)。

`github-signed-body-red-20261030.log` 重現換標頭重送與任意標頭
拼成支援事件；未使用實際 GitHub 帳號。AUTO-03 維持 partial。

`github-signed-body-related-20261030-v3.log` 的 42 tests／4 suites
通過，包含重開後與同時重送、既有 delivery ID、拒收後重試、
事件形狀、舊資料及 CI。`github-signed-body-localized-test-20261030.log`
驗證七語提示載入，七語各 1,901 keys 無缺漏。上輪完整離線回歸
在此變更之前；本次沒有重跑整批。
arm64 Debug App 最後版本建置、套件及 deep strict 簽章驗證通過，
記錄於 `github-signed-body-native-20261030-final.log` 與
`github-signed-body-verify-20261030-final.log`。

## GitHub CI 等待中的有界重查（2026-10-30）

已驗證的簽章通知若兩次即時核對後仍 pending，接收成功後在
背景最多重查六次、間隔約 10 秒；同一路由與提交只佔一項，
全域最多 16 項。每次重新讀取憑證並驗證完整狀態及 head；
API 暫時失敗會在額度內再試，當時路由變更、停止或重啟會撤銷，
容量不足及額度用盡會記錄。邏輯收據維持既有去重；後續已加入
上述有限重啟恢復，超出時限或容量仍需後續通知。這不
代表 PR CI／required checks、未來檢查或真實 GitHub 驗收完成。
已交給事件佇列的工作無法因事後撤銷而取回。

`github-ci-followup-related-20261030-v3.log` 的 32 tests／3 suites
通過，含無後續 webhook、API 失敗後重試、HEAD 變更、重複通知、
16 項容量、六次上限及執行中撤銷。設定表單七語各 1,900 keys
無缺漏；測試使用隔離假 API，未連接實際帳號。上輪完整離線回歸
在此變更之前，這次不重跑整批；AUTO-03 維持 partial。
七語兩種寬度與明暗外觀共 28 張表單預覽已產生，繁中窄版抽查
通過。全新 arm64 Debug App 建置與套件、deep strict 簽章驗證通過，
記錄見 `github-ci-followup-native-20261030.log` 與
`github-ci-followup-verify-20261030.log`。

## 跨 App 的群組文字快照（2026-10-29）

群組連結確認和私聊取用已保存的最新群組文字，並沿用既有排除及
大小限制；快照讀取不寫入群組或變更已讀。讀取前後核對 durable
授權，快照成員不符或資料損壞時失敗。公開發言者名稱仍使用本 App
已載入的代理資料。`group-link-fresh-red-20261029.log` 重現另一個
App 新增文字未出現在預覽與實際模型輸入。這是時間點讀取，不保證
跨程序原子交易、未觀察到的改變後還原或同時寫入的衝突；真實模型
與真人操作仍待。全新 arm64 Debug App 建置、套件及 deep strict
簽章驗證通過，記錄於 `group-link-fresh-native-20261029.log` 與
`group-link-fresh-verify-20261029.log`；AGENT-01／02／04 維持 partial。

`group-link-fresh-full-20261029-v2.log` 的完整離線回歸通過：核心
1,252 tests／129 suites、App 1,089 tests／120 suites，以及其他
測試目標；兩項需另行啟用的 Codex 實機測試略過。首次新增測試
編譯未通過，修正非同步斷言寫法後重跑完整測試。

## 跨 App 的群組脈絡授權核對（2026-10-29）

確認及私聊執行前離開主執行緒讀取 durable 代理人與群組狀態，
核對接收者設定／封存、成員、聊天室可見性及原有綁定；偵測
不符會拒絕回合並撤銷觀察到的舊連結，讀取失敗不沿用快取。
不重新初始化會執行恢復寫入的服務；無關代理人和群組文字
變動不撤銷連結。

`group-link-authority-red-20261029.log` 重現另一個先前啟動的 App
改變成員、persona、封存或隱藏後仍有舊模型請求；
`group-link-authority-related-20261029-v2.log` 的 43 tests／5 suites
通過，包含四種變更、損壞資料、無關變更、確認前及排隊期間變更。
這不是跨程序原子交易或歷史版本檢查；未觀察到的改變後還原、
檢查後才發生的變更及其他 App 新增文字的即時同步仍待。未用
真實模型，完整回歸與真人操作仍待；全新 arm64 Debug App 建置、
套件與 deep strict 簽章驗證通過，AGENT-01／02／04 維持 partial。

## 多個本機 App 的群組脈絡解除（2026-10-29）

同資料目錄、參與此版協定的 App 以穩定非等待檔案鎖序列化
偏好保存，先重讀完整狀態，避免不同儲存實體覆寫其他連結或
復活舊連結。鎖忙碌、不安全或讀取失敗時不改動偏好。使用快取
連結前及後續執行回呼重新讀取確切的 durable 授權；若已被另一
App 移除／取代，新私聊不讀取舊來源；損壞檔案不退回快取。

`group-link-multihost-red-20261029.log` 重現解除後仍送出內容及
儲存互相覆寫；`group-link-multihost-related-20261029.log` 的
38 tests／5 suites 通過，含兩個 AppModel、獨立程序持鎖、不安全
鎖、損壞檔案和已開始回合的晚到回覆。測試不代表兩個完整 App
程序端到端驗收；已送出的模型內容無法撤回，執行中回合到下次
回呼才偵測變更。跨程序 persona／成員同步、舊版 App、跨主機、
真實模型及完整回歸仍待；全新 arm64 Debug App 建置、套件與
deep strict 簽章驗證通過，AGENT-01／02／04 維持 partial。

## 群組脈絡確認的晚到結果驗證（2026-10-29）

確認控制項使用可測試的準備生命週期物件；來源／帳號切換與
離開的取消接線維持不變。`group-link-late-review-focused-20261029.log`
三項通過：受控延遲的舊結果不覆蓋新準備、控制項所有者解除後
晚到結果被丟棄，以及真正 App 確認物件的舊結果不撤銷新確認。
`group-link-late-review-related-20261029.log` 相關 29 tests／4 suites
通過；全新 arm64 Debug App 建置、套件與 deep strict 簽章驗證
通過。未連接真實模型；程式模擬並非實際畫面點擊或真人驗收，
完整回歸及 AGENT-01／02／04 其餘差異仍待。

## 群組脈絡確認的準備生命週期（2026-10-29）

群組連結確認畫面準備期間，來源／帳號切換或畫面離開會取消
該次工作；晚到的確認會被關閉而不顯示，準備期間不重複啟動。
AppModel 在準備失敗時清理原 scope 與已取得的成員及聊天憑證，
不清掉取代它的新確認。

`group-link-review-lifetime-related-20261029.log` 的 26 tests／
4 suites 通過，包括舊確認取代、durable 聊天暫時不可用後重試、
帳號／成員／設定失效及七語畫面。畫面切換時晚到結果沒有另做
直接測試。全新 arm64 Debug App 建置、套件與 deep strict 簽章
驗證通過；未使用真實模型，完整回歸與真人操作仍待，AGENT-01／
02／04 維持 partial。

## 群組脈絡預覽的省略提示（2026-10-29）

連結的最新群組快照會計入最後可分享文字之後的不可分享訊息，
包含只有繼承文字、沒有新可分享訊息的分支；原有大小上限與
排除規則不變。確認畫面的七語提示改為說明完整訊息也可能被
排除，避免誤以為只有非文字內容未納入。
`group-link-omission-tail-red-20261029.log` 重現一般與分支群組
漏算；`group-link-omission-tail-related-20261029-v2.log` 的 27 tests／
5 suites 通過，含省略數上限、實際私聊輸入、排除的私人節錄及重開。七語
各 1,899 keys、零缺漏，14 張預覽包含繁中明色抽查；全新 arm64
Debug App 建置、套件與 deep strict 簽章驗證通過。未使用真實
模型，完整回歸與真人操作仍待，AGENT-01／02／04 維持 partial。

## GitHub CI 短暫等待後重查（2026-10-29）

已啟用彙整的簽章 webhook，當最新設定分支有已回報檢查待完成，
在同一請求等待一秒後重查一次；成功結果仍須同 SHA、完整雙
快照與最後 head 驗證。持續 pending 不觸發，沒有背景輪詢或
重啟後補查；會增加 API 請求及 webhook 回應時間。路由停用、
移除、停止或 ABA 在等待期間撤銷重查；重查讀取失敗保留重試
能力，不消耗 nonce。

`github-ci-brief-pending-red-20261029.log` 重現短暫 pending 後
沒有觸發；`github-ci-brief-pending-related-20261029-v2.log` 的
37 tests／4 suites 通過，含持續 pending、head 改變、錯誤後
重送、等待中重複送達及撤銷。全新 arm64 Debug App 建置、套件
及 deep strict 簽章驗證通過；均為假服務，未連接真實 GitHub。
完整回歸、PR／必要檢查及外部端到端驗收仍待，AUTO-03 維持 partial。

## 已開始的優先工作不被後到優先工作中斷（2026-10-29）

同一代理人已取得執行權的優先背景工作，現在不因本機或另一
程序後到的優先請求而中斷；明確取消及帳號切換仍生效，一般
背景工作仍讓路並在清理後釋放鎖。先前已排隊的優先工作測試
沒有涵蓋後者在前者開始後才到達；`running-priority-red-20261029.log`
以本機和獨立程序重現兩個失敗。修正後
`running-priority-related-20261029.log` 的 47 tests／4 suites
通過，包含兩個獨立 scheduler、真實程序優先訊號、取消及實際
群組優先中止。此變更不保證跨程序 FIFO、公平性或跨主機排程；
全新 arm64 Debug App 建置、套件與 deep strict 簽章驗證通過；
未連接真實模型或帳號，完整回歸未重跑，AGENT-04 仍 partial。

## 表格多行參考連結與預覽（2026-10-29）

表格支援獨立定義段落的多行目的地及標題；整段須被 Markdown
解析為定義，既有數量、大小、首個定義和安全網址限制不變。
自動預覽掃描排除疑似定義的續行及標題，不讀取隱藏目的地；
遇到疑似定義亦保守排除續行。程式碼、混合文字段落及可能含
HTML 的區塊仍不作表格定義。`multiline-table-reference-red-20261029.log`
先重現兩項失敗；`multiline-table-reference-related-20261029-v2.log`
的 86 tests／5 suites 通過，包含安全網址、重複定義、混合段落、
跳脫引號與多語原生畫面。arm64 Debug App 建置、套件及 deep
strict 簽章通過；最後程式做過增量重建。本次未重跑完整回歸；
這不是完整 Markdown 支援，真人操作與最低 macOS 實機仍待，
UI-04 維持 partial。

## 完整離線回歸重驗（2026-10-29）

產品 commit `7c34bb3` 以 `swift test --no-parallel` 不排除測試
執行全專案，正常結束且無失敗：核心 1,239 tests／129 suites、
App 1,069 tests／120 suites 及其餘 Swift Testing 組通過，另
135 XCTest 通過。兩項需要本機 Codex 的外部 live 測試跳過。
先前 Vision 出錯的側欄及直接頻道核准卡在本輪通過，先前的
錯誤原因仍未確定。日誌為 `full-regression-recheck-20261029.log`；
獨立核准卡重測另見 `vision-recheck-20261029.log`。本批未改
產品程式、未使用真實模型或外部帳號；真人操作、最低 macOS
實機及五項 partial 的其餘差異仍待。

## 收件匣問題回答的發布提醒（2026-10-29）

已由本機 fresh host 接收的收件匣問題選項／自訂回答，若原
提問代理人成功完成回合但只留下非 PASS 私人草稿，可在同一
執行 lane 收到一次發布提醒。回答需屬於本次已接收的人工訊息、
帳號與問題答案文字相符；關閉、秘密回應和圖片排除。第一回合
有發布、反應、委派或其他非可信查閱呼叫時不重跑。提醒只提供
原有 SendMessage，所有核准與生命週期檢查不變；私人草稿及
提醒不保存，額外模型回合可能產生費用。

`mailbox-answer-draft-red-20261029.log` 先重現選項與自訂回答
未發布；`mailbox-answer-draft-related-20261029-v3.log` 的 49 tests／
8 suites 通過，涵蓋真實 App 的回答、關閉、PASS、重開、委派及
發布失敗、停止與晚到回呼，以及原有外部核准和安全輸入。因
Vision 執行環境錯誤，該組的純畫面呈現測試明確排除；未使用
真實模型或帳號。全新 arm64 Debug build、package verify 與 deep
strict 簽章通過；全專案回歸與真人驗收仍待。

## 本輪完整回歸的 Vision 執行錯誤（2026-10-29）

`full-regression-bounded-vision-20261029.log` 在 `977e949` 不排除
測試啟動，核心 1,239 tests／129 suites 通過。App 的兩個側欄
測試各 28 個情境，以及直接頻道核准卡 14 個情境，均回報
Vision `e5rt_execution_stream_operation_create_precompiled_compute_operation_with_options`
錯誤 13；重複錯誤跨兩個測試群組後中止整批（exit 130）。
`vision-e5rt-isolated-20261029.log` 在新測試程序獨立重跑其中
側欄及直接頻道核准卡仍有同一錯誤，共 42 issues。

`vision-e5rt-probe-20261029.log` 的預設模式等待後中止；獨立
`vision-e5rt-cpu-probe-20261029.log` 的 CPU-only accurate 模式
約二十多秒後對一張截圖回傳 15 個結果，但此設定已淘汰，未
用作全套替代。當時 `df` 顯示資料卷約 10 GiB 可用、使用率 98%；
尚無證據將磁碟狀態與 Vision 錯誤相連。未刪除資料或改系統；
完整回歸與真人／外部服務驗收仍待。

## 圖表測試的 Vision 等待上限（2026-10-29）

上節完整回歸卡在 `RichMarkdownViewTests.recognizedText` 的 Vision
同步呼叫。該圖表畫面測試改為背景辨識，十秒逾時或取消明確
拋出錯誤，並封存該測試的辨識器以避免繼續啟動新工作；原本
的實際截圖文字與按鈕斷言保留。已啟動的 Vision 工作不保證可
終止，其他測試的同步 Vision 呼叫亦不在此保護範圍。

`bounded-vision-mermaid-20261029.log` 首輪因測試夾具在 async 中
使用同步等待而未編譯；修正後
`bounded-vision-mermaid-20261029-v2.log` 的 6 tests／3 suites 通過，
含可控制的卡住、逾時、取消、成功與錯誤，以及實際圖表 72
情境和核准卡負例。產品來源未變；全專案回歸與真人驗收仍待。

## 全專案回歸與群組問題測試（2026-10-29）

`full-regression-after-ocr-20261029.log` 在 `f001c5b` 不排除任何
測試啟動；核心 1,239 tests／129 suites、先前兩組核准卡、外部
圖片及群組反應均通過。群組問題的有效回答現有受限提醒，舊
測試固定預期兩次模型呼叫而有兩個方法、五個 issues。更新
`GroupQuestionAppTests` 後，明確檢查原提問者、提醒只有
SendMessage、草稿與 dismiss 路徑；
`group-question-reminder-full-followup-20261029.log` 的 50 tests／
5 suites 通過。

全套另在圖表 fallback 記錄一筆尚未輸出完整內容的問題後停住；
`full-regression-vision-sample-20261029.txt` 顯示測試呼叫堆疊等待
Vision 文字辨識，超過三分鐘未返回，因此中止該次 run（exit 130）。
`mermaid-route-regression-followup-20261029.log` 獨立重跑同一方法
72 情境全部通過，不能證明卡住原因或取代整批回歸。產品來源
未變，全專案回歸、真人與外部服務驗收仍待。

## 核准卡 OCR 回歸修正（2026-10-29）

`approval-ocr-saved-in-test-20261029.log` 對先前保存的 112 張圖
重現測試程序內 10 issues，同圖獨立程序則全部通過；設定與主
執行緒對照未解釋程序差異。`approval-ocr-bilingual-20261029.log`
顯示部分中英文畫面以中文優先辨識可取得先前整行漏讀的網址。
單純縮放及縮放加分區仍分別有 26 與兩張漏讀，紀錄保留；
雙語、縮放與分區組合的 112 張保存圖全部通過。

兩組原生核准卡改以實際截圖、多次辨識檢查原有完整標記：每個
標記須完整出現在單次 OCR 結果，未提供預期詞或做模糊比對。
`approval-ocr-bilingual-live-20261029.log` 的兩組實際畫面及四種
完整／缺字／錯字／裁切測試通過，保存 112 PNG；
`approval-ocr-bilingual-related-20261029.log` 含同兩組第二次重跑
及相關送件、附件和提醒，26 tests／5 suites 通過。產品來源未變，
未重跑全專案回歸或真人及最低 macOS 實機驗收。

## 群組問題回答的發布提醒（2026-10-29）

代理人問題收到選項或自訂回答後，可在原提問者的同一回合內
提醒一次發布私人草稿。僅已保存且未退休的問題、原提問者、
相符的 response ID 和回答文字可觸發；關閉不觸發。原有發布
權限、討論串與群組成員選擇不變，提醒只提供 SendMessage，
私人草稿不自動公開；額外模型呼叫可能產生費用。

`group-question-draft-red-20261029.log` 先重現四種有效回答情境
未發布；`group-question-draft-related-20261029.log` 的 72 tests／
7 suites 通過，包含有無原始圖片的選項、自訂、關閉、私人資料
與原提問者路由，以及失效、其他群組和不相符回答的負例。
未使用真實模型或外部帳號；全新 arm64 Debug build、package verify
與 deep strict 簽章通過。完整回歸及真人操作仍待。

## 群組圖片請求的發布提醒（2026-10-29）

一般群組收到新的人工圖片請求時，已通過原有圖片接收與範圍
檢查的成員，若沒有發布、反應或非可信查閱工具，只留下非 PASS
私人草稿，可在同一回合獲得一次提醒。提醒沿用原始 publisher，
只提供 SendMessage，圖片仍限同一請求原授權；草稿與提醒不
保存，額外模型呼叫可能產生費用。問題回答的後續支援見上節；檔案、例行及其他
來源仍不在此範圍。

`group-image-draft-red-20261029.log` 先重現純圖片／文字搭配三種
圖片格式均未發布；`group-image-draft-related-20261029-v2.log` 的
65 tests／6 suites 通過，含實際 App 的六種輸入、PASS、停止、
重開與下一次訊息的圖片隔離，以及群組回覆／反應回歸。未使用
真實模型或外部帳號；全新 arm64 Debug build、package verify 與
deep strict 簽章通過。完整回歸及真人操作仍待。

## 集中回歸與提醒測試相容（2026-10-29）

在 `a2109a1` 執行 `consolidated-regression-skip-two-20261029.log`，
排除 direct／group 兩項已知 OCR 漏讀測試。核心 1,238 tests／
129 suites 通過，App 1,056 tests／118 suites 有兩個方法、九個
issues，其餘目標通過；兩項外部 live 測試未啟用。先前修正的
Markdown 任務核取方塊及已掛載群組捲動均在本次整批通過。

外部圖片回覆測試模型在提醒中重用先前呼叫 ID，與目前的去重
規則衝突；改用新 ID，並確認首次與提醒的跨收件圖片猜測均被
拒絕。群組表情測試區分原回合和提醒：前者仍有反應工具，後者
只有 SendMessage，原有保存、隱私與撤銷斷言保留。
首次重跑兩個方法通過，但 `consolidated-image-nudge-related-20261029.log`
發現模型變更使損壞與連結替換案例等待第二次核准，共 12 issues；
限縮測試模型只在跨收件案例重試後，
`consolidated-image-nudge-related-20261029-v2.log` 相關 38 tests／
5 suites 通過，包含 36 個核准失效／損壞情境、兩個原失敗方法
及三種圖片格式。產品來源未變，整批
未在修正測試後重跑；兩項 OCR 測試的後續修正見上節，真人與外部服務
驗收仍待。

## 核准卡 OCR 重驗診斷（2026-10-29）

在 `70bb76c` 重跑 direct 與 group 核准卡兩組原測試：
`approval-recheck-20261029-v1.log` 共 70 issues，原測試未通過。
抽查保存的實際畫面，可見漏辨識的文字。關閉語言修正、PNG
重新解碼及指定 CPU 的嘗試均未解除失敗，紀錄分別保留於
`approval-ocr-no-correction-v1.log`、`approval-ocr-png-roundtrip-v1.log`
及 `approval-ocr-cpu-v1.log`。

試驗對同一截圖以完整圖、重疊二分與四分區重試，不使用預期詞
或模糊比對，每個標記必須在單次結果完整出現。缺字、錯字、
截斷及完整標記負面／正面夾具通過，但測試程序仍有 10 issues
（`approval-ocr-overlap-v2.log`）；獨立程序對同次保存的 112 張
截圖使用同樣方法則全部通過（`approval-ocr-coverage-v2.log`）。
程序間差異的原因尚未確定，不能以後者取代原測試。試驗性測試
修改已撤回，未減少斷言；產品未變，完整回歸仍未通過。

## 延續回合的工具呼叫 ID（2026-10-29）

ToolLoop 現將 request 既有 tool exchanges 的 call／result ID 納入
去重，防止延續回合重用相同 ID 先執行工具再覆寫原工具活動。
一般串流與互動式 callback 均在執行前拒絕；前一回合 ID 只作
去重，不消耗新互動回合的工具數額。外部頻道重複 ID 的回合
會失敗，保留先前失敗記錄，沒有發布或新增核准。

`tool-exchange-reused-ids-red-v1.log` 在前版重現兩種供應商均已
執行重複工具；`tool-exchange-reused-ids-related-v1.log` 共 54 tests／
5 suites 通過。實際 App 的 `tool-exchange-reused-ids-app-v2.log` 三
個方法通過；v1 因工作資料夾授權等待逾時，換成隔離的無效
發布呼叫後通過，原紀錄保留。全新 arm64 Debug build、package
verify 與 deep strict 簽章通過；完整回歸及真實模型／外部服務
尚未重驗。

## 外部發布被拒絕後不再提醒（2026-10-29）

外部頻道收件的第一回合提出 `SendMessage` 遠端發布，若核准
明確遭拒，host 現記錄此次拒絕並不啟動第二次發布提醒。無效
參數等其他失敗仍可依原規則提醒，核准、取消、生命週期和私人
草稿不自動發布的規則不變。此限制只作用於 host 的額外回合，
不攔截模型在第一回合自行提出其他呼叫。

`inbound-denial-reminder-red-v1.log` 實際 App 先重現拒絕後執行
兩次模型；`inbound-denial-reminder-related-v1.log` 共 30 tests／
4 suites 通過，含格式失敗、核准失效及群組工具。全新 arm64
Debug build、package verify 與 deep strict 簽章通過。未使用真實
模型或外部帳號；完整回歸和外部端到端驗收仍待。

## 外部頻道提醒的停止與委派驗證（2026-10-29）

針對下節提醒工具限制，增加第一回合仍提供 `SendToAgent` 與
`local__write_file` 的斷言，保留原有工具權限與核准。隔離實際
App 測試 `inbound-restricted-lifetime-delegation-v2.log` 的四個
方法／44 情境通過：兩回合的停止、帳號、連線、綁定、persona
與隱藏失效，舊發布核准失效、既有／新 peer 委派核准與拒絕，
以及提醒回合工具限制。未使用真實帳號或模型；本批只補測試，
完整專案回歸、真人及外部端到端驗收仍待。

## 外部頻道回覆提醒的工具限制（2026-10-29）

收到外部頻道訊息後，若第一回合沒有發布，原本的提醒回合仍能
使用 15 項來源工具，包括委派及本機檔案／程序工具，可能再次
執行副作用。現在第二回合僅使用原本的 `SendMessage` executor，
原有發布核准與生命週期檢查不變；第一回合工具不變。提醒並非
自動公開私人草稿，額外模型回合仍可能產生成本。

`inbound-reminder-tools-red-v1.log` 的八情境在舊程式重現額外
工具；`inbound-reminder-tools-related-v1.log` 頻道、群組、排程及
提醒共 50 tests／5 suites 通過。`inbound-reminder-tools-focused-v3.log`
八情境確認原有核准與重複委派／寫檔拒絕；v2 因測試 ID 型別
編譯失敗，已修正並保留記錄。全新 arm64 Debug build、package
verify 與 deep strict 簽章通過。未使用真實模型或外部帳號；完整
回歸、真人操作和外部端到端仍待。

## Markdown 近期變更整合驗證（2026-10-29）

在 `be2c1fa` 重新執行 `MarkdownContentTests`、`MarkdownInlineMathTests`、
`RichMarkdownViewTests` 與 `InlineMathContentTests`：
`markdown-consolidated-20261029-v2.log` 共 82 tests／5 suites 通過，
包括直接／群組呈現、表格、參考連結及行內公式。全新 arm64
Debug build、package verify、deep strict 簽章通過，紀錄為
`markdown-consolidated-native-20261029-v2.log` 與 verify v2。

首次受限環境 Xcode 無法讀取 workspace；同一環境 WebKit 無法
寫入測試快取，該測試中止，不算通過。改用 macOS 系統服務後
重跑成功。完整專案回歸、先前兩組長核准卡 OCR、真人操作及
最低 macOS 尚未重驗；這批僅驗證、不新增產品功能。

## 表格參考定義與相鄰段落（2026-10-29）

表格參考定義的收集改以空行分隔的段落為單位，因此獨立定義
段落旁有一般文字時仍可解析。混合文字與定義的段落不採用；
含可能原始 HTML 的整個 prose 區塊也保守略過，避免空行將 HTML
內的文字錯當成定義。程式碼及其他區塊、原有大小與數量上限、
網址過濾均維持既有規則。多行定義與 HTML 區塊旁的有效定義
仍可能不支援。

舊版相鄰段落案例先失敗；`table-reference-paragraph-related-v1.log`
解析器、聊天投影、公式表格和 HTML／程式碼隔離共 27 tests／
3 suites 通過。完整回歸、原生套件建置及真人畫面未重驗。

## 表格中的參考連結（2026-10-29）

在共用聊天投影中，普通及含行內公式表格可取得同訊息裡純粹
由獨立單行參考定義組成的 prose 區塊，交給 Foundation 解析；
前後順序、大小寫與重複標籤由系統處理。既有的 HTTP／HTTPS
過濾與點擊檢查不變。只含定義的網址不再進入自動 metadata
偵測。程式碼、公式、混合 prose 段落的定義不共享；訊息最多 262,144
bytes、定義最多 128 個／16,384 bytes，每表最多 128 個候選欄位，
單格最多 4,096 bytes，超出時保留未解析標記。多行及其他位置
的定義尚不支援，這不是完整 GFM 參考連結支援。

`markdown-table-references-focused-v5.log` 解析、普通／公式表格、
順序、重複定義、不安全網址、程式碼隔離、metadata 與上限共
29 tests／3 suites 通過。初版發現定義網址被自動 metadata 偵測，
已補修；較廣 `related-v3.log` 在沙箱環境等待過久中止，不算
通過。完整回歸、原生套件建置、WebKit 實際點擊與真人畫面未重驗。

## 沒有直線的表格資料列（2026-10-29）

資料列不再必須包含未跳脫的 `|`：單欄資料會補齊其他空欄，
只有跳脫直線的文字仍作為該欄內容。空行、可能的區塊起始、
水平分隔線及顯示公式會結束表格；補欄上限與多欄原文保留
維持不變。空行前的普通文字依表格語法會成為資料列。

原版測試先重現單欄與區塊邊界失敗；`markdown-table-pipeless-related-v1.log`
解析器、行內公式、聊天投影及公式表格 33 tests／4 suites 通過，
另外 `markdown-table-pipeless-app-v2.log` 驗證單欄共用聊天投影。
完整回歸、原生套件建置及真人畫面未重驗。表格跨區塊 reference
連結與其他 GFM 差異仍待，UI-04 仍為 partial。

## 表格資料列開頭的連結與標籤（2026-10-29）

修正前版將所有以 `[` 或 `#` 開頭的資料列視為區塊邊界：
普通 inline／reference 標記、`#tag` 與超過六個井號的文字
現在可作表格資料；真正的參考連結定義及一至六個井號的標題
仍終止表格。參考定義的標籤支援跳脫右括號。HTML 開頭等其他
邊界仍保守處理；表格 reference 標記的後續部分支援見上方新節。

舊版以連結開頭的資料列測試先失敗，修正後 `markdown-table-links-related-v1.log`
解析器及共用聊天投影、公式表格 22 tests／3 suites 通過。測試
驗證普通 HTTP 儲存格連結及不自動請求 metadata；未重跑完整回歸、
原生套件建置或真人畫面。UI-04 仍為 partial。

## 表格資料列與其他區塊的邊界（2026-10-28）

含未跳脫直線、但沒有起始直線的短資料列可補空欄。解析資料列
之前會保守辨識可能的其他 Markdown 區塊，因此含直線且欄數相同的
標題、引用、清單或程式碼圍欄不再被誤納入。以跳脫字元開頭的
文字及一般數值仍能作資料列。過於保守的區塊判斷、沒有未跳脫
直線的列後續支援見上節，過多欄位與補欄上限仍與完整 GFM 有差異。

新增案例先在前版重現 13 個失敗；修正後解析器、共用聊天投影及
公式表格 19 tests／3 suites 通過，另補測跳脫直線及小數。紀錄為
`markdown-table-row-boundary-related-v1.log` 與 focused v2。未重跑
完整回歸、原生套件建置或真人畫面。

## Markdown 表格缺少欄位（2026-10-28）

以 `|` 開頭的短資料列現在補空欄，累計補欄上限 16,384 格；
達上限時原文保留於表格後。超出標題數的資料列保留為原文，
未以 GFM 忽略多餘欄位的行為丟失內容。沒有起始 `|` 的短列
後續支援見上節。這是部分支援。

`markdown-table-short-rows-focused-v6.log` 解析器 15 tests 通過；
`markdown-table-short-rows-app-v1.log` 共用聊天投影及公式表格
3 tests 通過。沙箱內 SwiftPM manifest 無法使用外部快取與巢狀
沙箱，設定工作區快取並關閉 SwiftPM 自身沙箱後成功；執行環境
的沙箱仍啟用。完整回歸、原生套件建置及真人畫面未重驗。

## Markdown 表格欄位對齊（2026-10-28）

共用表格模型保留預設、左、中、右欄位對齊；原生 Grid 與含
行內公式的 HTML 均將同一設定套用於標題和各列。HTML 類別是
host 固定字串，訊息內容不會變成 CSS；無標記預設左對齊。
缺少設定時安全退回預設，既有模型初始化不需提供設定。

Markdown、原生呈現與行內公式相關回歸共 55 tests／4 suites 通過；
隔離原生表格截圖經目視確認左、中、右對齊，公式路徑驗證生成
HTML 與 CSS，尚未目視 WebKit 畫面。全新 arm64 Debug build、package
verify 與 deep strict 簽章通過。完整回歸、真人操作及最低 macOS
未重驗；其他 GFM 差異及 UI-04 仍為 partial。

## Markdown 表格分隔線與跳脫直線（2026-10-28）

共用 Markdown 解析器現在可辨識每格一個以上連字號的表格分隔線，
且不會將最後一格以反斜線跳脫的直線誤去除；反斜線數為偶數時
仍識別結尾邊界。分隔線兩端各最多一個對齊冒號，無效的重複
冒號保留為原文。依據 [GFM 表格規格](https://github.github.com/gfm/#tables-extension-)，
欄位對齊的後續支援見上節，不代表其餘 GFM 表格語法均已完成。

短分隔線及重複冒號先在原程式重現失敗；加入結尾跳脫與偶數
反斜線案例後，Markdown、原生呈現與行內公式相關回歸共 52 tests／
4 suites 通過；全新 arm64 Debug build、package verify 與 deep strict
簽章通過。完整回歸、真人操作與最低 macOS 尚未重驗，UI-04 仍為
partial。

## 查詢頻道狀態後發布回覆（2026-10-28）

可信查閱工具增加 `GetChannelStatus`：完成狀態查詢後的私人草稿
可收到一次僅有 `SendMessage` 的發布提醒，不重複查詢。原工具對
已設定服務可能執行唯讀 profile 請求，既有帳號、生命週期與
發布核准限制不變。隔離 App 的未設定 Slack 案例先重現缺少回覆，
修正後通過；記憶／流程提醒、頻道狀態及連線生命週期共 34 tests／
3 suites 通過；全新 arm64 Debug build、package verify 與 deep strict
簽章通過。未使用真實帳號或模型；實際外部服務與完整回歸
仍待，額外模型回合可能產生成本。

## 查閱後發布群組回覆（2026-10-28）

純文字人工群組請求中，代理只呼叫可信的內建 `SearchMemory` 或
`ReadOwnWorkflow` 後留下私人草稿時，可收到一次發布提醒；後續
頻道狀態查詢支援見上節。
提醒回合只提供原有 `SendMessage` 與其核准規則；非可信查閱工具呼叫
仍會抑制提醒，以免重複委派或其他副作用。草稿不自動發布。

隔離 App 測試驗證記憶查詢後發布及提醒回合拒絕委派；相關群組、
排程與頻道回歸共 70 tests／8 suites 通過。全新 arm64 Debug 建置、
package verify 與 deep strict 簽章通過。沒有使用真實模型，額外
模型回合可能產生成本。其他工具後的 fallback、兩組長核准卡 OCR
與完整回歸仍待。另以實際 App 測試驗證讀取自身工作流程後發布，
私人草稿及流程內容不進入群組，流程資料保持不變；紀錄為
`group-workflow-inspection-reminder-v2.log`。

## Markdown 任務狀態原生控制項（2026-10-28）

`6d44284` 記錄的任務清單測試在當前系統無法從 SwiftUI 離屏
view tree 找到 NSButton，雖然截圖中可見狀態。改以停用的原生
核取方塊呈現，提供在地化 label／value／help；兩種聊天路徑、
七語明暗各自檢查狀態、停用、點擊不改變及輔助使用屬性。檢查
的是離屏原生控制項，不代替真人 VoiceOver。抽查英文暗色畫面，
版面及勾選外觀與原圖一致。

`markdown-native-checkbox-test-v1.log` 的第一版有 56 issues：只在
AppKit 設停用會被 SwiftUI 環境覆蓋；補上 SwiftUI `.disabled(true)`
後通過。最後 `markdown-native-checkbox-related-v1.log` 共 34 tests／
3 suites 通過，含任務解析、格式化、行內公式及群組回覆；全新
arm64 Debug build／package verify／deep strict 簽章通過。長核准卡
OCR、完整回歸、真人 VoiceOver 與最低 macOS 仍未重驗。

## 群組歷史與資料夾提示的畫面測試（2026-10-28）

下節完整回歸中，資料夾提示測試的四個案例未能在畫面辨識出
歷史開頭。隔離重跑與 view 位置診斷顯示測試第一次將聊天捲到
頂端後，懶載入內容重新估算高度，離屏視窗的位置又回到底部。
測試現在在版面穩定期間重試捲動，最後仍要求同一畫面可見首筆
歷史、選擇資料夾與取消按鈕，且關閉後提示消失；沒有變更產品。
`group-folder-scroll-candidate-v1.log` 四個原案例通過；最後
`group-folder-scroll-related-v1.log` 的工作資料夾、群組分支及
回覆共 41 tests／3 suites 通過。這是離屏測試調整，不證明真人
操作、輔助使用或所有懶載入捲動行為；下節其餘三組失敗與完整
回歸仍未重驗。原始失敗與位置診斷紀錄均保留。

## 修正後的完整離線回歸（2026-10-28）

在 `f2d563e` 上完整執行 `swift test --no-parallel`，
`consolidated-regression-after-fixes-20261028.log` 結束 exit 1。
核心主要 runner 1,236 tests／129 suites 通過；App runner 1,041 tests／
118 suites 的四組測試有 158 issues，其餘 runner 通過，兩項 opt-in
live Codex 測試略過。先前群組廣播、建立後委派及收件圖片多語
畫面均在本輪通過；整體不能稱為通過。

四組失敗：direct 頻道核准卡 26 issues、群組頻道附件核准卡 44
issues，均為長圖 OCR 未辨識到指定內容；Markdown 任務清單 84 issues，
測試在 AppKit view tree 中找不到三個預期的 NSButton；群組工作
資料夾四 issues，測試未能捲動至預期的歷史開頭。原範圍重跑
`full-regression-ui-diagnostic-v1.log` 重現同樣 158 issues；抽查的
核准卡截圖可見原本漏辨識的文字，Markdown 截圖也可見三個核取
方塊，但這些畫面不能單獨證明完整互動或所有失敗的原因。
截圖在 `.build/validation/full-regression-ui-diagnostic-v1/`。

嘗試同一截圖分區 OCR 時，direct 與 group 的不同案例仍有漏讀，
負面 fixture 亦未通過；`long-approval-ocr-candidate-v1.log` 與 v2
保留。嘗試程式已撤回，不減少原斷言，不把任一未通過的測試
稱為修復。四組 UI、完整回歸、真人／最低 macOS／外部帳號與
模型驗收仍待；此輪未變更產品或真實資料。

## 收件圖片畫面的標題辨識與 OCR 裝置（2026-10-28）

下節外部頻道英文寬版的重試逾時，經隔離截圖與辨識文字確認：
畫面中的標題完整可見，但全畫面 OCR 沒有回傳該行，造成 200 次
重試。現在完整畫面仍檢查檔名及目的地；標題未辨識時，改在同一
張圖的頂部重新辨識，仍須單次結果包含完整標題，不拼接字串。
新增明暗各四種完整／截斷／錯字／空白標題負面案例。測試對每個
Vision 辨識階段明確選擇 CPU 裝置，缺少 CPU 時回報錯誤而非跳過；
這不保證其他 macOS／硬體上不會有系統辨識等待。

`incoming-image-review-cpu-heading-final-v2.log` 串行通過六個測試：
私人及外部頻道七語明暗寬窄各 28 畫面、GIF 及 WebP 各八畫面，
以及任務文字 10 案例、標題八案例，合計 90 個案例。前一版同
範圍亦通過。初期 `incoming-image-review-cpu-devices-v1.log` 仍在
頻道標題重試逾時；縮小參數的診斷紀錄與實際畫面保留，未以
縮小範圍的結果取代正式回歸。本批只修改測試，未改產品或使用
真實模型／外部帳號；完整 Swift 全套、真人及最低 macOS 仍未重驗。

## 收件圖片畫面的文字辨識增量（2026-10-28）

測試在同一張實際擷取畫面上，先以完整畫面確認檔名及適用的
標題／目的地，再於任務文字未辨識時以右側局部重試。每項仍須
在單次 OCR 結果中找到完整字串，不補字、不用模糊比對或模型
預期詞，也不合併不同畫面。繁中明色實際畫面曾顯示完整文字，
原全畫面 OCR 卻漏字；因此局部重試處理該辨識落差，不改產品 UI。

最後 `incoming-image-review-crop-final-v2.log`：私人聊天七語、
明暗與寬窄共 28 畫面及缺字／錯字／截斷／空白等 10 個負面案例
通過。之前 `incoming-image-review-crop-regression-v1.log` 的私人
28 畫面也通過，但外部頻道英文寬版在 Vision 呼叫內等待超過 60 秒，
之後中止；取樣見 `incoming-channel-review-crop-hang-v1.txt`。獨立
GIF／WebP 畫面命令於頻道案例等待期間中止，也不算通過。局部
辨識不解決系統 OCR 呼叫可能卡住的問題，外部頻道、GIF／WebP
完整畫面及全套回歸仍待重驗。這是測試輔助調整，未更改產品、
使用真實帳號或模型；未聲稱原截斷紀錄的每個原因都已確認。

## 收件圖片審核畫面重驗診斷（2026-10-28）

針對下節全套的未明畫面失敗，保留原始測試重跑後取得完整錯誤：
`incoming-image-review-diagnostic-v2.log` 在繁中寬版暗色案例超過
每個案例的 60 秒期限；重跑因已失敗而中止。另以縮小參數和重試
次數的診斷夾具擷取繁中寬版明色畫面，實際圖片、檔名及完整任務
文字可見，但 Vision OCR 將任務中的英文字母漏掉或辨為其他字元；
`incoming-image-review-ocr-diagnostic-v1.log` 顯示原逐字斷言失敗。
畫面見 `.build/validation/incoming-image-review-debug.png`。

另一次超時時的取樣 `incoming-image-review-hang-sample-v1.txt` 顯示
Vision 文字辨識呼叫內等待；單次取樣不能證明所有逾時的原因。
CPU-only、英文辨識以及快速／精確辨識組合均未使完整參數組合
穩定通過，相關嘗試與提前中止紀錄保留；測試程式已恢復原狀，
沒有縮減正式案例、放寬文字斷言或聲稱修復。原全套的截斷錯誤
仍無法逐字還原；完整回歸與畫面驗收仍未通過。

## 群組委派與草稿提醒的交互修正（2026-10-28）

`0738a56` 的提醒在來源回合已呼叫工具時仍可能再次執行模型，
使已核准的群組廣播或新代理委派無法正常派送。原版紅燈確認
核准與拒絕兩種情況來源模型均執行兩次；當時改為只有首個回合
完全沒有工具呼叫時才可提醒，後續受限的內建查閱支援見上節。
其他工具失敗或拒絕亦不重跑，未發布
草稿維持私人。原有群組廣播、獨立核准、建立後委派、群組工具、
priority 與頻道回歸共 65 tests／7 suites 通過。

`consolidated-regression-20261028.log` 的全套因上述失敗提前中止，
另有一項多語介面渲染失敗，輸出中斷而原因未確認；獨立重驗
`group-delegation-image-review-v1.log` 耗時後中止，不算通過。
新增斷言首次有編譯錯誤，修正後的 `group-delegation-nudge-red-v2.log`
才是產品紅燈；修正後聚焦結果見 `group-delegation-nudge-fix-v1.log`。
全新 arm64 Debug build 與 package verify／deep strict 簽章通過。
未使用真實模型或外部帳號，其他工具後 fallback 仍未完成。

## 群組私人草稿發布提醒（2026-10-28）

正常群組的純文字人工回合，若工具模型未呼叫工具且只留下非 PASS 私人草稿，
會在同一執行 lane 中提醒一次使用既有
發布工具；不直接公開草稿或擴大授權。PASS、靜默、成功反應、
已發布訊息、工具呼叫、停止及附件等條件維持原行為。相關群組、優先中止
與頻道回歸通過，最終全新 arm64 Debug build、package verify 與
deep strict 簽章通過；未用真實模型。首次反應 fixture 設定錯誤
與補條件前中止的原生建置紀錄保留。額外模型 pass 可能產生成本，
其他 hidden fallback 仍未完成；見[功能收尾清單](Parity-closeout.md)。

## 本機優先佇列與跨程序交接（2026-10-28）

修正同一 host 的後續優先工作誤中斷先前優先工作的問題：工作
輪到本機執行時才向其他 host 發布訊號。前版已以測試重現；
最終排程、群組與頻道續接回歸，以及兩個獨立 Swift 程序的交接
驗證均通過。全新 arm64 Debug build、package verify 與 deep strict
簽章通過。廣泛頻道畫面測試因範圍過大中止，改跑相關情境；
跨程序公平排序仍未完成。詳見[功能收尾清單](Parity-closeout.md)。

## 分享較長的私聊文字（2026-10-28）

原訊息最多 262,144 UTF-8 bytes 時，可在分享預覽中完整編輯；
超出原分享上限時會提示刪減，不能直接送出，也不自動截取。
字元／位元組上限、前置空白、超大原訊息、既有分享、保存重開
及群組連結回歸通過；長文提示已抽查繁中畫面。全新 arm64 Debug
build、package verify 與 deep strict 簽章通過。這仍是人工確認的
單次文字副本，沒有擴大私人歷史自動共享。

## 私聊節錄分享前編輯（2026-10-28）

私聊文字可在分享至群組前編輯；群組與模型脈絡會標示修改過，
不把修改內容當成原作者逐字引述。分享、無效輸入、成員與帳號
變動、保存／重開、原聊天隔離與舊資料相容的相關測試通過；
七語明暗預覽已產生，抽查繁中明色畫面。這是單次文字副本，
並非自動共享私人歷史；完整範圍見[功能收尾清單](Parity-closeout.md)。
全新 arm64 Debug build、package verify 與 deep strict 簽章通過；
未使用真實模型或執行 Release／真人 VoiceOver 驗收。

## Mermaid 多行標籤（2026-10-28）

引擎輸出的 HTML 換行經限定正規化後重新完整驗證，避免流程圖
因 `<br>` 退回原文；輸出以單一空元素呈現，原安全邊界保留。
前版在明／暗各重現一次失敗；最終圖表引擎、安全、實際私聊／
群組與 viewer 相關回歸通過，並抽查兩種外觀的 WebKit 畫面。
全新 arm64 Debug build 與 package deep strict 簽章驗證通過；
真人／VoiceOver、最低 macOS、Release 及完整語法仍待，UI-04
維持 partial。詳見[功能收尾清單](Parity-closeout.md)。

## GitHub CI 檢查分頁（2026-10-28）

已設定的 GitHub CI 彙整支援 check suites、latest check runs 與
combined statuses 的有界分頁，每集合最多 500 筆。每頁網址由
host 產生，分頁連結、筆數、狀態及兩次完整快照都會核對；
不完整、變動、超出上限或不可信連結不會產生 CI 結果。這仍是
單一分支已回報檢查的快照，不代表 required checks、PR 或未來
檢查，AUTO-03 維持 partial。

相關 CI verifier、routine matcher、ingress 及設定畫面測試通過；
新測試涵蓋 101／500 筆、跨頁 pending／failure、連結及快照錯誤，
並以假 API 驗證簽章事件經排程執行及重複通知去重。最後 source
的全新 arm64 Debug build 與 package deep strict 簽章驗證通過；
未連線真實 GitHub 帳號，無法以此取代 live 平台驗收。

## 本機跨程序優先級讓路（2026-10-28）

共用資料目錄的新版 host 可協作中止另一 host 的背景代理執行；
使用者工作不被中斷，執行鎖要等背景清理完成後才釋放。排程、
群組工具清理及 App host 回歸通過，兩個獨立 Swift 程序亦完成
實際交接；全新 arm64 Debug build、package verify 和 deep strict
簽章通過。初次測試輔助程序等待卡住及第二次測試替身缺少工具
目錄的失敗均保留紀錄，修正後整組通過。協定限制與剩餘工作見
[功能收尾清單](Parity-closeout.md)，AGENT-04 維持 partial。

## 群組文字連結的本機問題續接（2026-10-28）

從已連結群組的私聊提出選項問題後，使用者選擇、自訂回答或
略過，續接回合會取得來源群組目前的有界文字快照。快照沿用
原連結的 account、binding、persona 與 membership 生命週期，
不存進私聊歷史，也不升格為工具權限。已解除的連結不讀取；
等待模型期間解除或成員變更會拒絕晚到回覆，但保留已落盤的
人工回答。外部頻道來源的 card continuation 不使用群組連結，
其他背景或 credential 入口亦未擴權。

新增三 methods／七情境，包含真正 App question／answer、更新
後群組內容、解除、成員 ABA、晚到 provider 以及 incoming
channel listener 卡片隔離（使用 fake connector）。最後相關 37 methods／六 suites 通過；原
本機問題、連結、背景排程及 channel card cases 均保留。原程式
的 red v2 確認三種本機回答缺少快照，六項斷言失敗；初版 red
測試自身陣列越界的中止紀錄另保留。logs 前綴
`.build/validation/group-question-link-`。完整 fork、其餘 host 與
真人／外部模型驗收仍待，整體 partial。

全新隔離 arm64 Debug build、package verify／deep strict 簽章、
四個 executable／最低 macOS 14.0、126 bundle files 和七語
各 1894 keys 的 source／bundle maps 通過；790 份測試與建置
輸入、固定產物與日誌指紋於提交前後核對。未 launch 使用者
App 或重建 Release，沒有覆蓋先前 DerivedData。

## 本機跨程序代理執行互斥（2026-10-28）

共用資料目錄的新版 App host 對代理 ID 使用同一把 advisory
file lock，排程完成及取消清理之後才釋放；程序結束由 OS 釋放。
新流程與限制見[功能收尾清單](Parity-closeout.md)。測試涵蓋
真正獨立程序及兩個本機 App host、取消與本地 priority、不同
代理人並行、程序退出、符號連結與 hard link 拒絕。相關
80 methods／六 suites 通過；初版 test fixture 未等待第一個
host 開始即啟動第二個，留下兩個時序斷言失敗，修正 fixture
順序後原範圍全過。沒有以此表示跨程序 priority、資料儲存
一致性、跨主機或 live 模型驗收已完成。

原生 arm64 Debug 增量建置與原路徑 package verify、deep strict
簽章及七語 maps 通過；保存副本的 XPC Debug 路徑限制與上一批
bundle executable 被本次增量覆寫的事實，詳見收尾清單。本次
重新使用 DerivedData 是錯誤，上一批原日誌與指紋保留但原
executable 未找到。未將副本在其他路徑的 package 驗證失敗
當作通過，也未啟動使用者的 App。

## 人工確認的持續群組文字連結（2026-10-28）

成員私聊的 Model settings 可選擇來源群組，預覽目前完整文字、
來源、代理人與 provider／model，明確確認未來群組文字也會帶入。
保存只寫 IDs、成員與設定 digest，不保存 persona 或 source history。
每次新的本機人工 Send 才讀取最新文字；相同回合使用固定快照。
完整 context JSON 包括 group name 與 omission metadata，上限
64,000 bytes、40 entries。新的 assistant untrusted data 不成為
human request、引用位址、工具或記憶權限；背景、incoming、mailbox
及其他聊天不讀取這個連結，saved facts 同意亦不擴張。

連結可重開，解除會中止正使用它的回合；pending review 與實際
turn 皆保留原 account／persona／membership／binding。成員、
設定、reasoning、binding、duplicate binding 或隱藏變更會撤銷，
還原值不復活已成功移除的偏好。保存失敗保留舊偏好並顯示錯誤，
失敗的移除在當前 App 阻止繼續讀取，仍須重試完成持久化。
先前回覆中已分享的資訊保留。跨程序／離線編修的 ABA 未由這份
process-local 生命週期保證；此功能不等於完整統一 runtime。

新增九 methods／30 cases，包括完整保存、連續新文字、重開、
其他私聊隔離、解除／各種變更後還原、晚到回覆拒絕、儲存失敗、
完整 JSON 預算，以及 saved-facts false／true 的真正背景 routine。
最後 focused-v7 的九 methods／三 suites 全部通過；七語確認表單
14 張，繁中明色及法文暗色已抽查，真人／VoiceOver 仍待。

最後相關 scope 涵蓋 379 methods／35 suites：core 142／14、
App 180／13、agents 57／8。原生群組 unread sidebar 畫面測試
首輪 60 秒逾時，該 command exit 1；其餘 cases 通過。同一
當時相同的 787 份 source、不改時限／fixture／斷言，完整 GroupReadAppTests
十 methods 補驗全過，3.755 秒，不重複加入方法總數。初次逾時
原因尚未證實，不把重跑 green 當作產品修復或宣稱一次整批 green。
保存首輪 427 PNG 及補驗 14 PNG。

證據前綴 `.build/validation/group-context-`。最初缺少 persistence
import 的編譯錯誤、focused-v1／v2 正常 catalog loading guard
擋下測試送件，以及 v3 的一筆等待逾時均保留。Fixture 改為等待
真實 UI 所需 catalog readiness、在替換 provider 後重讀目錄，
保持八秒邊界、所有正反案例與完整資料斷言；v4／v5 通過。

第一份原生 Debug 完成後，最後複查發現「空白新分支繼承的
context」須同樣套用來源名稱與完整 JSON 預算。最終只改
GroupService.latestTextContext 與既有兩份測試，其他 784 份輸入
及 450 份產品輸入未變；最終 focused-v7 驗證所有新入口，未把
前面的 379-method 回歸冒稱為最後變更後重跑。v6 的測試在切換
peer chat 時尚未保存輸入；fixture 改為 explicit native selection
與單次 hydration，避免同時另開 view navigation task，原 Send、
保存與隔離斷言保留。其失敗日誌仍保存，不宣稱修復了產品導航。
最終原生 arm64 Debug 增量、package verify／deep strict 簽章、
四個 executable、最低 macOS 14.0 與 126 bundle files 通過；
七語各 1894 keys、零缺漏，bundle maps 一致。最終 787 份輸入、
451 份產品／建置輸入與固定畫面 inventory 在提交前後核對，
另重驗現有 package 與七語目錄，沒有再改來源或重複建置。
其後跨程序互斥批次誤用同一 DerivedData，覆寫該次 bundle 中
的 Filicon executable；本節建立時的 build log 和指紋仍保留，
原 bundle 現在無法依原完整指紋重驗，詳見上節。
精確範圍亦見[收尾清單](Parity-closeout.md)。未重新取得 reconstructed source，
沒有連線真實／付費模型；其餘共享方向、完整 session fork、
hidden fallback 及外部驗收仍待，AGENT-01／02／04 維持 partial。

## GitHub 分支已回報 CI 狀態彙整（2026-10-27）

先前 CI 條件只對每個 completed push workflow_run 分別比對。
新增路由可 opt in：指定單一 github.com repository、確切 branch，
在 Keychain 分開保存 signing secret 與 read token，刪除時清除兩者。
模型只能核准原 routine 條件，不能藉提案建立驗證路由、提供 token
或擴大連線權；手動編輯器與模型核准文案均揭露兩種 CI 模式。

簽章驗證後才處理 terminal workflow_run／check_suite／check_run／
status，固定 api.github.com 查 exact Git ref、suite、latest runs
與 combined statuses。兩份一致狀態及前後相同 head 為必要條件，
每個 suite 的 latest_check_runs_count 須與實際 runs 對應。任一
pending 都等待；terminal 失敗與尚未建 run 的 startup failure
保留。原批次每份 response 最多 1 MiB、每集合最多 100 筆且不接受
分頁；後續分頁範圍見上節。仍不接受 redirect，錯誤不回退成單一 workflow 結果，也不保留該次 nonce，
可由 sender 再送；沒有自動 polling。

邏輯 event ID 綁 repository／branch／SHA 與 reported identities，
不同 webhook kind／delivery 及重開後只執行一次；新的檢查 ID 可
產生新結果。去重沿用 automation history 保留期，不保證永久
收據。停止、移除、disable／enable 還原路由都會拒收原查詢。
原未配置路由、PR 及其他非 CI 事件保持原契約。

新 13 methods／68 parameter cases，涵蓋完整 signed webhook →
fake HTTP API → matcher → executor → durable history → reopen，
並驗證 invalid scope、pending／failed 混合、資料缺漏／變動、
token 隔離與刪除、簽章先行、撤銷及 rerun 新 ID。最後相關
167 methods／16 suites、零 issues，保存 224 PNG；其中新設定
表單 28 張為七語、明暗與兩種寬度。繁中明色及法文暗色窄版
已抽查；這不是完整頁面真人／VoiceOver 驗收。

證據前綴為 `.build/validation/github-ci-`。focused v1 的新測試
async autoclosure 編譯錯誤與 v2 的毫秒日期往返 fixture 差異保留，
v3／v4 聚焦通過。related 初次兩個 cases 仍斷言歷史「不彙整」
文案，因此新增兩模式與不能自行配置的完整語意斷言，原先核准、
保存、不立即執行與重開斷言保持；同 filter 的 related-v2 全過。
最終 784 份輸入與 450 份產品／建置輸入已凍結，原生 Debug
建置與資源結果接續記錄於[收尾清單](Parity-closeout.md)。

這是本機有界適配，沒有重新取得 reconstructed source，亦不等於
cloud 後端完整 all-checks 排程。未來檢查、required checks／分支
保護、PR-specific CI、GitHub Enterprise、live API／訂閱及其餘
Slack／Teams 身分工作仍待；AUTO-03 及整體維持 partial。

## 互動式工作流程全文檢視與版本改寫（2026-10-27）

模型原先只有自身可編輯工作流程的 metadata 目錄，現在可在
互動回合用 ReadOwnWorkflow 取得完整本文與 library revision。
更新可帶 expected_revision，讀後 library 變更會在核准前拒絕，
核准後仍由原生保存 revision 防護；完整 before／after 核准保留。
能力只讀自身本機手動單提示定義，不授予背景排程或新執行權。

新增六 methods／39 情境，三個 App 入口的完整流程皆通過。
最後相關 **1340 methods／138 suites＋16 XCTest** 全過、零
issues，一項外部 live 未啟用，保存 413 PNG；七個雙程序
情境／14 個 worker 的 125 個 artifacts 亦通過核對。

一次 arm64 Debug 建置／簽章／資源與七語各 1867 keys 的 maps
通過。其後只補正新增測試的正式執行紀錄路徑，該方法的 18
cases 重新驗證無 run；最終 781 份來源指紋及未變的 474 份
產品／建置輸入已核對，原生產物沿用，未重複計算方法數。
當前八類 native 狀態路由另已盤點，詳見[功能收尾清單](Parity-closeout.md)；
其餘參考操作、共用 persona／context 及外部驗收仍保留，
AGENT-01 與整體維持 partial。

## 隨附圖表引擎的類型盤點與原生顯示（2026-10-27）

固定引擎登記的 40 個 parser IDs 已對應至 30 個家族及控制／
診斷入口。每個家族都有真實私聊及群組代表例，新增類型另驗
figure／viewer；別名不重複計為家族。Architecture 有界巢狀
圖示及 Treemap 文字樣式的輸出拒絕已修正，Treemap 依畫布
補格線／文字描邊並保留原填色。缺少 viewBox 的 info 維持原文。

產品基線 `fcce403` 的正式 red 先重現四個 issues，修正後相同
32 個 cases 全過；早期探查的 fixture 預期錯誤另行保留。新增
六 methods／62 情境，另擴充 App 兩 methods／47 cases。
最後相關 **167 methods／22 suites** 全過，零 issues，保存
383 PNG；兩條聊天路由各 36 個案例覆蓋全部 30 家族及 fallback。

779 份最終來源保持凍結，一次 arm64 Debug 建置、deep strict
簽章、四個 executable、資源及七語各 1863 keys 的 bundle maps
全過。精確範圍見[功能收尾清單](Parity-closeout.md)。此批完成隨附版本的類型
盤點；完整語法、原版幾何、硬性資源隔離及真人驗收仍待，
UI-04 與整體維持 partial。

## GitGraph Sankey C4 與其他 Mermaid 圖表（2026-10-27）

修正 GitGraph 文字空白、Sankey 靜態繪圖屬性與 C4 既有圖示的
輸出拒絕，使這三類由原文 fallback 恢復為實際圖形；同批核對
原已能渲染的 XY、block、packet、Kanban，真實聊天覆蓋從十二類
擴為十九類，新增七類亦驗證 figure／viewer。C4 預設關係標籤及線條跟隨 CanvasText，
其餘配色保留；圖示只接受固定雜湊的 584-byte／48×48 PNG，
每圖最多 64 份，其他圖片及動態資源仍拒絕。

產品基線 `4e76407` 的 14 個 engine cases 先重現六 issues，
修正後相同案例通過。新增六 methods／44 cases，另擴充兩個
App methods／21 cases；最後相關 **161 methods／21 suites**
全過、零 issues，保存 263 PNG。暗色 C4 對比已目視及 computed
style 檢查，靜態 viewer 的人物圖示亦確認真正解碼。

相同 778 份凍結輸入的一次 arm64 Debug 建置／簽章／資源與
七語各 1863 keys 的 bundle maps 通過，沒有重建 Release 或
獨立 package。其餘圖形語法、版面差異、硬性資源隔離及真人
驗收仍見[功能收尾清單](Parity-closeout.md)，UI-04 與整體維持 partial。

## 人工訊息的已保存回覆恢復（2026-10-27）

Agents → Messages 新增「恢復已保存回覆」，把已結束的原人工
訊息所保存的 publications 依原 ID 補回收件人的唯一既有聊天。
包含明確 SendMessage、無工具模型 final reply 及驗證過的圖片；
不重跑推論、不重播工具核准、不建立新私人 context。原帳號與
參與者、原 context、唯一聊天、隱藏／刪除／退休及最終保存的
Stop／persona／binding 憑證皆檢查；已存在的回覆不重複加入。

新增六 methods／33 情境，最後相關 **1309 methods／138 suites
＋16 XCTest** 全過，零 issues，一項外部 live 未啟用，保存
133 PNG。七個雙程序情境／14 個 worker 的 125 個 artifacts 已
核對。相同 777 份凍結輸入的最終增量 arm64 Debug 建置／簽章／
資源與七語各 1863 keys 的 bundle maps 通過。

初次鎖定、日期 codec、重啟 fixture 快照及 binding fixture 的
失敗歷史保留；最終核對沒有降低檔案保護或省略欄位。即時撤銷
涵蓋原 host／repository，未提供跨程序 ABA 保證；初次 Debug
之後有產品修正，以上最終增量建置取代其驗收。此批完成手動
訊息的保存回覆恢復流程，AGENT-04 與整體仍為 partial，其餘
工作見[功能收尾清單](Parity-closeout.md)。

## 模型 Slack 名稱提案與完整核准（2026-10-27）

代理人可提出自身例行任務的 `#channel-name`，host 只從目前帳號
中該代理人的唯一已啟用 Slack 連線精確解析。核准畫面顯示名稱、
ID 與來源連線，單一或混合 OR 條件保存標準 ID；連線及憑證
變更會撤銷解析，直到最後同步保存仍受檢查。成功收據重播不再
查詢或建立第二份排程，保存失敗可重新核准重試。

新增九 methods／40 情境通過；最後相關 **1339 methods／141
suites＋16 XCTest** 全過，零 issues，一項外部 live 未啟用，
保存 252 PNG。七個雙程序情境／14 個 worker 的 125 個 artifacts
已核對。相同 776 份凍結輸入的一次 arm64 Debug 建置／簽章／
資源驗證，以及七語各 1860 keys 的 bundle maps 通過。

初次 focused 因系統鎖定無法重讀受保護 channels.json 的五個
失敗保留；解鎖後原來源及斷言重跑通過，未降低檔案保護。
這完成 AUTO-03 的模型名稱解析與核准流程；可信人類身分、
其餘平台後端及外部驗收仍見[功能收尾清單](Parity-closeout.md)，
整體與 48 項分類維持 partial。

## 手動 Slack 頻道名稱與排程條件（2026-10-26）

手動排程建立／編輯已接入既有 Slack 連線的頻道名稱查詢，選取
後填入並保存確切 ID。只查該連線設定內的 C／G 頻道 metadata，
不加入頻道、不取得新 scope、不送件或執行排程。帳號、設定、
憑證與 connector 變更及取消會拒收晚到結果，原 ID 比對契約保留。

新增八 methods／29 情境，最後相關 **224 methods／19 suites**
全過、零 issues，保存 238 PNG。一次 arm64 Debug 建置／簽章／
資源驗證及七語各 1855 keys 的 maps 通過，774 份輸入凍結。
這完成 AUTO-03 的手動名稱選取流程；模型名稱解析、可信人類
身分、其餘平台後端及真實帳號驗收仍見
[功能收尾清單](Parity-closeout.md)，整體與 48 項分類維持 partial。

## 群組文字討論分支（2026-10-26）

群組訊息選單新增「在新群組延續討論⋯」：預覽截至該則訊息的
有界文字脈絡及目前成員，另命名後建立獨立群組。原群組不變，
新分支先保持閒置，等新的 Send 才推論；舊提及、位址、反應、
媒體、工具與核准不轉成新群組的互動或授權。脈絡重開及再次
分支皆保留，取消或變更後的舊確認不能建立新群組。

新增六 methods／18 情境，最後相關加前批節錄分享補跑共
**1345 methods／144 suites＋16 XCTest** 全過，兩項外部 live
未啟用，保存 287 PNG。一次新的 arm64 Debug 建置／簽章／資源
驗證及七語各 1847 keys 通過，772 份輸入保持凍結。此批完成原生
文字討論分支，完整 session 執行狀態 fork、持續同步及統一 runtime
仍見[功能收尾清單](Parity-closeout.md)，整體與 48 項分類維持 partial。

## 人工確認的私聊文字分享（2026-10-26）

訊息的「分享到群組⋯」先預覽單段文字、來源標題、群組成員與
模型，再用獨立要求啟動群組。僅新要求的提及參與路由，附件、
推理、工具紀錄與私人記憶不帶過去。副本重啟後保留供後續回合
參考，來源聊天保持不變；同一確認只保存一次。帳號、成員及
私人設定變更撤銷舊確認，最終保存仍持有原生命週期憑證。

新增八 methods／24 情境通過；最後相關 **1339 methods／142 suites
加 16 XCTest** 全過，兩項外部 live 測試未啟用，保存 273 PNG。
一次新的 arm64 Debug 建置／簽章／資源驗證及七語各 1838 keys
通過，770 份輸入凍結。這是 AGENT-02／04 的人工節錄流程，完整
session fork、持續 context 同步與統一 runtime 繼續列於
[功能收尾清單](Parity-closeout.md)；整體與 48 項分類維持 partial。

## 功能收尾與人工訊息草稿恢復（2026-10-26）

五項 partial 的現況、程式工作與外部驗收改由[功能收尾清單](Parity-closeout.md)
集中追蹤。Agents → Messages 新增「重用為草稿」，可恢復失敗或中止
的原人工訊息；再次 Send 建立新 message／chain，原結果保留。
現有草稿須先清空，帳號切換、來源與收發代理人重驗及圖片完整性
檢查均保留。這是本機人工恢復流程，AGENT-04 其餘缺口仍見清單。

新增 16 個情境通過，最後相關 **1276 methods／136 suites＋16 XCTest**
全過；一次新的 arm64 Debug 建置、簽章／資源驗證及七語各 1826 keys
通過。實作前另完成 `b0143de` 的一次整批基準回歸：2532 methods／
272 suites＋135 XCTest；新增功能後以相關回歸為準。兩組證據各自
固定來源，整體與 48 項分類仍為 partial，後續按完整流程集中驗證。

## Quota 預留完成額度與刪除前檢查（2026-10-26）

接續 `731aa19`，重現只剩一次 ledger 持久化時 reserve 用盡額度，
native SQL 已寫入卻無法 commit quota；retire 也可能先刪 SQL，
再因已知容量不足而無法移除 charge。正式 red 兩 methods／16 cases
共 38 issues，產品與 baseline 相同；修正後原測試不改即通過。

Persist 為修改後每個 pending token 保留一次 commit／release
額度，新 reserve、remove 與保留 pending 的 reconcile 不可消耗它。
已達 max 沿用 corruptLedger，完成額度不足回 generationExhausted；
indexed retire 在 native 刪除前 preflight 並再檢查取消。無 record
的冪等移除維持可用，preflight 不構成跨 SQLite／ledger 原子交易。

**FiliconTests 1185 Swift Testing methods／122 suites，加 16 XCTest**
全過，零 issues，一個外部 live 方法未啟用，七個雙 Swift 程序情境／
14 個 worker 再次通過，來源與測試自最後 initial green 凍結。

相關 App **97 methods／八 suites、140 PNG** 通過，另核對八次
generation worker。Debug、雙架構 Release 與獨立 ad-hoc package
均驗證成功；原未完成的 Release log 留存，同來源接續建置完成。
十份固定 manifests／**1551 筆 SHA-256 entries** 在提交前後核對。

詳見[預留完成額度驗收](Quota-generation-headroom-validation.md)。
不提供跨程序多 ledger 交易或計數器重設；更早一次 data stage
corrupt 原因未確認，整體 partial／48 項分類不變。

## Quota ledger 計數器上限（2026-10-26）

接續 `c06f8ca`，新增一個 method／十 cases，檢查 global
ledgerGeneration 在 max-1／max 時的五種修改。只暫時移除五處
rollback 的負向控制回報 48 issues；產品完整還原後，三 methods／
17 情境全過，產品處理正確，本批只補測試與文件。

最後一次修改可達 max，後續修改回既有 corruptLedger，記憶體、
磁碟 bytes 與重新開啟的 ledger 一致。既有 token 重播與缺失項目的
冪等操作不需新持久化，仍可讀取；peer charge 與暫存清理正常。

**FiliconTests 1184 Swift Testing methods／122 suites，加 16 XCTest**
全過，零 issues，一個外部 live 方法未啟用，七個雙 Swift 程序情境／
14 個 worker 再次通過。472 份產品輸入未變，沿用前批三份原生
產物與結果，核對 376 個 bundle 檔案雜湊，沒有重跑原生建置。

相關 App **90 methods／七 suites** 全過，84 PNG；追加 channel
**六 methods／一 suite** 全過，56 PNG，本批相關 App 共 **96 methods／
八 suites、140 PNG**。八個 generation worker 另有 40 個 artifacts。
十份固定 manifests 共 1507 筆 SHA-256 entries 核對，其餘 App suites 未重跑。

詳見[ledger 計數器上限驗收](Quota-ledger-counter-limit-validation.md)。
不新增計數器重設或跨程序交易保證；更早一次 data stage corrupt
原因未確認，整體 partial／48 項分類不變。

## Quota record generation 上限（2026-10-26）

接續 `7775973`，重現合法 UInt64.max record 在 current + 1 處
溢位的風險。隔離 red worker 的 max／perform 以 signal 5 終止，
父 runner 完成另外七個情境；red 一 method／八 cases 回報一 issue。
只先宣告未使用的新錯誤，writer 維持 baseline；補上遞增前檢查後，
原測試不改即通過。

上限時回 generationExhausted，不建立預留、不執行 operation，
原 ledger bytes 與 usage 保留；max-1 可寫到 max，retire 可移除
最大值紀錄，同 writer 隨後仍可寫另一個 identity，peer charge 保留。

**FiliconTests 1183 Swift Testing methods／122 suites，加 16 XCTest**
全過，零 issues，一個外部 live 方法未啟用，七個雙 Swift 程序情境／
14 個 worker 再次通過。Parent 回報檢查補強前後，generation worker
共 48 次，46 次正常回報、兩次 red 重現 signal 5，保存 238 個固定
artifacts；正常退出卻缺少 response 的情況會明確失敗，不直接略過。
相關 App **90 methods／七 suites** 全過，84 PNG。

追加 channel **六 methods／一 suite** 全過，56 PNG；本批相關 App
合計 **96 methods／八 suites、140 PNG**，其餘 App suites 未重跑。
三份新原生產物的建置、簽章與七語資源驗證均通過；它們在 parent
檢查補強前完成，472 份產品輸入與最終版本相同，未重建產品。
十三份固定 manifests 共 2025 筆 SHA-256 entries 核對，初步與最終
回歸資料分開保留，不重複計為最終通過方法。

詳見[generation 上限驗收](Quota-generation-limit-validation.md)。
不重設或環繞 generation，也不提供自動遷移；更早一次 data stage
corrupt 原因未確認，整體 partial／48 項分類不變。

## Quota 寫入與退休邊界（2026-10-26）

接續 `4d9e5dd`，新增一個 method／18 cases，驗證退休在清理、
reserve、commit 六個等待時點，以及 SQL 前後刪除失敗時的順序。
只暫時移除三處退休檢查的負向控制回報 110 issues；產品完整還原
後，原三 methods／42 cases 全過。本批只補測試與文件，產品不改。

尚未儲存的操作與已排隊儲存被退休限制拒絕；commit 已開始時
完成後再刪除。刪除失敗保留 charge，可重試 retire；延後返回的
舊 inventory 不恢復已刪除 charge，peer 對話與容量保留。

**FiliconTests 1183 Swift Testing methods／122 suites，加 16 XCTest**
全過，零 issues，一個外部 live 方法未啟用，七個雙 Swift 程序情境／
14 個 worker 再次通過。472 份產品輸入未變，沿用前批三份原生
產物與驗證結果，核對 376 個 bundle 檔案雜湊，沒有重跑原生建置。

相關 App **89 methods／七 suites** 全過，84 PNG；追加 channel
**六 methods／一 suite** 全過，56 PNG，本批相關 App 共 **95 methods／
八 suites、140 PNG**。九份固定 manifests 共 1464 筆 SHA-256
entries 核對，其餘 App suites 未重跑。

詳見[寫入與退休邊界驗收](Quota-retirement-boundaries-validation.md)。
本批不擴大既有產品保證；更早一次 data stage corrupt 原因未確認，
整體 partial／48 項分類不變。

## Quota 預留返回後的取消（2026-10-26）

接續 `6e6cd8a`，重現 reserve 等待期間取消後仍執行新儲存。
正式 red 四 methods／35 cases 共 16 issues，產品與 baseline 相同；
只在 reserve 返回後補一行取消檢查，正式 red 測試不改即通過。

等待期間取消會回 CancellationError、釋放自己的預留，SQLite 與
quota 原 record／generation、peer charge 保留，同 writer 可重試。
進入時已取消的終止清理例外維持；SQLite 已寫入、quota commit
等待中取消的控制仍完成記錄容量，不回滾已接受的 native 儲存。

**FiliconTests 1183 Swift Testing methods／122 suites，加 16 XCTest**
全過，零 issues，一個外部 live 方法未啟用。766 份來源自 initial
green 凍結，七個雙 Swift 程序情境／14 個 worker 再次通過。
相關 App **88 methods／七 suites** 全過，84 PNG。

追加 channel **六 methods／一 suite** 全過，56 PNG；本批相關
App 合計 **94 methods／八 suites、140 PNG**，其餘 App suites 未重跑。
三份新原生產物的建置、簽章與七語資源驗證均通過，九份固定
manifests 共 1477 筆 SHA-256 entries 核對。

詳見[預留取消驗收](Quota-reservation-cancellation-validation.md)。
這是 reserve 返回後的取消邊界，沒有任意中止或跨程序恢復保證；
更早一次 data stage corrupt 原因未確認，整體 partial／48 項分類不變。

## 預留清理恢復後的取消（2026-10-25）

接續 `f3bde0a`，重現等待前次預留清理期間取消任務，perform／
retire 仍執行新 operation。正式 red 三 methods／23 cases 共
18 issues，產品與 baseline 相同；只加兩處清理返回後的取消
檢查，正式 red 測試完全不改即通過。

取消只影響進入時尚未取消的呼叫，已取消而用於保存終止狀態的
例外保留；取消後無新預留或 operation，原 record 保留且可重試。
另一 AppQuotaWriter 的同筆新預留控制也通過：舊 token 已釋放或
過期時，恢復清理不刪除 peer token，peer 完成後原 writer 可重試。

**FiliconTests 1183 Swift Testing methods／122 suites，加 16 XCTest**
全過，零 issues，一個外部 live 方法未啟用。766 份來源自 initial
green 凍結，七個雙 Swift 程序情境／14 個 worker 再次通過。
相關 App **87 methods／七 suites** 全過，84 PNG。

追加 channel **六 methods／一 suite** 全過，56 PNG；本批相關
App 合計 **93 methods／八 suites、140 PNG**，其餘 App suites 未重跑。
三份新原生產物的建置、簽章與七語資源驗證均通過，九份固定
manifests 共 1477 筆 SHA-256 entries 核對。

詳見[預留恢復取消驗收](Quota-recovery-cancellation-validation.md)。
本批只驗證清理返回後的取消邊界，恢復記錄仍限同一 writer，另一
writer 使用相同 ledger actor；不宣稱涵蓋所有非同步或跨程序邊界。
更早一次 data stage corrupt 原因未確認，整體 partial／48 項分類不變。

## 容量預留釋放失敗後的重試（2026-10-25）

接續 `c14c9b1`，重現 release 在持久化前失敗後 token 遺失，讓
同 writer 的重試撞 reservationConflict，retire 也可能留下預留。
正式 red 兩 methods／21 cases 共 34 issues；保留失敗 token 並
在同筆 permit 內先清理後，原測試不改即通過，其他 pending token
仍可提交。恢復記錄限同一 writer 記憶體，沒有跨程序清理。

解鎖後使用同一組凍結來源重跑，**FiliconTests 1183 Swift Testing
methods／122 suites，加 16 XCTest** 全過，零 issues，一個外部
live 方法未啟用。相關 App **85 methods／七 suites** 全過，84 PNG；
追加 channel **六 methods／一 suite** 全過，56 PNG。本批相關 App
合計 **91 methods／八 suites、140 PNG**，七個雙 Swift 程序情境／
14 個 worker 再次通過，其餘 App suites 未重跑。

三份新原生產物的建置、簽章與七語資源驗證均通過，十份固定
manifests 共 1619 筆 SHA-256 entries 核對。首次鎖定回歸的 361
issues／122 個程序 artifacts 仍保留，不計為通過；當時系統確認
IOConsoleLocked=Yes，data stage worker 為 locked／EPERM。解鎖
重跑的 12 個正常 worker 均 consoleLocked=false，兩個 holder 預期
終止，來源自 initial green 未變，整體仍 partial。

詳見[預留釋放恢復驗收](Quota-release-recovery-validation.md)。

## 附件來源變更後的索引與容量（2026-10-25）

接續 `3668378`，以兩個整合 methods／32 cases 補驗來源變更被
拒絕後的 SQLite、CAS 及 quota 狀態。刻意只移除前批來源檢查的
負向控制回報 158 issues；產品還原後原測試不改即通過。本批只
修改兩個 Tests 檔案與文件，現有產品處理不需修正。

Lifecycle 失敗不新增 upload／owner，空、未索引、staged、owned、
quarantined 狀態保留。AppQuotaWriter 包裝 Lifecycle 的通用合約
測試確認只釋放自己的預留、保留 peer charge，重新開啟 SQLite／
quota ledger 與同 writer 重試均正常；不將 wrapper 當成 Composer
匯入已採用的流程。

**FiliconTests 1183 Swift Testing methods／122 suites，加 16 XCTest**
全過，零 issues，一個外部 live 方法未啟用；相關 App **84 methods／
七 suites** 全過，84 PNG。追加 channel **六 methods／一 suite**
全過，56 PNG；本批相關 App 共 **90 methods／八 suites、140 PNG**。
七個雙 Swift 程序情境／14 個 worker 再次通過。

472 份產品／建置輸入與前批相同，沿用其三份原生產物與簽章／
資源結果，核對 376 個 bundle 檔案雜湊，沒有重跑原生建置。九份
固定 manifests 共 1465 筆 SHA-256 entries 核對，詳見
[來源變更後索引與容量驗收](Attachment-source-rollback-validation.md)。
來源快照、quota release 自身的持久化失敗及真人 GUI 仍有邊界；
更早一次 data stage corrupt 原因未確認，整體 partial／48 項分類不變。

## 附件來源複製期間變更（2026-10-25）

接續 `ec6d60a`，重現同 inode 改寫、截短或增長在 file ingest
串流中仍被接受，可能留下混合內容的 CAS。正式 red 七 methods／
102 cases 共 46 issues，產品只有 chunk 觀測點與尚未使用的錯誤
宣告／訊息；只改 Store，正式 red 測試不改即轉 green。

安裝或重用 CAS 前再次 fstat 開啟中的來源，要求已讀長度與初始
大小相同，最後大小與 mtime 秒／奈秒均未變，否則回可重試的
sourceChanged，清理自己的暫存並保留既有副本。Name、mode、nlink
與 ctime 不作內容依據，rename／unlink／chmod／hardlink 仍可匯入。

**FiliconTests 1182 Swift Testing methods／122 suites，加 16 XCTest**
全過，零 issues，一個外部 live 方法未啟用。766 份來源自 initial
green 凍結，七個既有雙 Swift 程序情境／14 個 worker 再次通過。
原相關 App **83 methods／七 suites** 全過，84 PNG。

追加 foreground channel publication **六 methods／一 suite** 全過，
56 PNG；本批相關 App 合計 **89 methods／八 suites、140 PNG**，
其餘 App suites 未重跑。三份原生 build／封裝／正式 verify、簽章
與七語各 1822 keys／values 全過；九份固定 manifests 共 1477 筆
SHA-256 entries 核對，包含 red log 中的混合內容 digest。

詳見[附件來源穩定性驗收](Attachment-source-stability-validation.md)。
這是長度與 mtime 的前後檢查，保留相同大小／mtime 的改寫及最後
檢查後的寫入仍有邊界，沒有不可變快照保證。更早一次 data stage
corrupt 原因仍未確認；真人 UI／VoiceOver、macOS 14 實機、外部
帳號／公證仍待，整體 partial／48 項分類不變。

## 附件來源父目錄固定（2026-10-25）

接續 `df29d5d`，重現 leaf 開啟前父目錄或祖先被移走、改成目錄
或 symlink，仍可能讀入另一個同名檔案。正式 red 五 methods／54
cases 共 28 issues，產品只加兩個觀測點；只改 Store，正式 red
測試不改即轉 green。

File ingest 在建立 CAS root／暫存檔前，以 O_SEARCH／O_CLOEXEC
固定解析到的父目錄，之後用 openat 開啟安全檔名，保留 leaf 的
O_NOFOLLOW、O_NONBLOCK、型別與大小驗證。固定後的目錄換名不會
改讀外部來源，既有 symlink 父目錄與 chmod 0100 搜尋權限均可用。

**FiliconTests 1180 Swift Testing methods／122 suites，加 16 XCTest**
全過，零 issues，一個外部 live 方法未啟用。766 份來源自 initial
green 凍結，七個既有雙 Swift 程序情境／14 個 worker 再次通過。
原相關 App **83 methods／七 suites** 全過，84 PNG。

追加 foreground channel publication **六 methods／一 suite** 全過，
56 PNG；本批相關 App 合計 **89 methods／八 suites、140 PNG**，
其餘 App suites 未重跑。三份原生 build／封裝／正式 verify、簽章
與七語各 1822 keys／values 全過；九份固定 manifests 共 1477 筆
SHA-256 entries 核對。

詳見[附件來源父目錄驗收](Attachment-source-parent-validation.md)。父目錄
第一次解析仍接受該時點的目錄，沒有逐層綁定歷史身分；固定目錄
內的合規 leaf 替換與同 inode 並行改寫仍有邊界。更早一次 data
stage corrupt 原因仍未確認；真人 UI／VoiceOver、macOS 14 實機、
外部帳號／公證仍待，整體 partial／48 項分類不變。

## 附件來源開啟與型別驗證（2026-10-25）

接續 `7c4b2ca`，重現 URL metadata 檢查後、FileHandle 開啟前換入
symlink／FIFO，其他來源的 bytes 會被匯入；換入過大檔案則先
複製到上限再拒絕。正式 red 三 methods／96 cases 共 11 issues，
產品只加兩個來源觀測點；只改 Store，正式 red 測試不改即轉 green。

File ingest 改用 O_NOFOLLOW／O_NONBLOCK／O_CLOEXEC 開啟來源，
再以 fstat 檢查實際 inode 的 regular file 型別與大小，通過才
複製。Leaf symlink 拒絕；來源開啟的缺失／拒絕讀取保留 POSIX
code。合規 regular file 在開啟前替換可接受，開啟後換名仍讀
原 descriptor，沒有要求綁定 preflight 時的 inode。

**FiliconTests 1177 Swift Testing methods／122 suites，加 16 XCTest**
全過，零 issues，一個外部 live 方法未啟用。766 份來源自 initial
green 凍結，七個既有雙 Swift 程序情境／14 個 worker 再次通過。
原相關 App **83 methods／七 suites** 全過，84 PNG。

追加 foreground channel publication **六 methods／一 suite** 全過，
56 PNG；本批相關 App 合計 **89 methods／八 suites、140 PNG**，
其餘 App suites 未重跑。三份原生 build／封裝／正式 verify、簽章
與七語各 1822 keys／values 全過；九份固定 manifests 共 1477 筆
SHA-256 entries 核對。

詳見[附件來源開啟驗收](Attachment-source-open-validation.md)。父目錄
解析未新增逐層固定，同 inode 並行改寫不具不可變快照保證；早期
URL preflight 的錯誤仍沿用 Foundation。更早一次 data stage
corrupt 原因仍未確認；真人 UI／VoiceOver、macOS 14 實機、外部
帳號／公證仍待，整體 partial／48 項分類不變。

## 附件 ingest 自身暫存清理（2026-10-25）

接續 `6062d34`，重現三個 ingest 入口結束時直接依名稱 unlinkat，
會刪除已替換成其他 inode 的暫存項目。正式 red 三 methods／126
cases 共 57 issues，產品只有清理觀測點及格式變更；只改 Store，
原正式 red 測試完全不改即轉 green。

自身清理改在 writer descriptor 仍開啟時，以 fstat 與固定 root
的 fstatat(AT_SYMLINK_NOFOLLOW) 核對 regular file、device／inode，
符合才刪除，之後才關閉 writer。外部 regular file、link、FIFO
與目錄保留，原 inode hardlink 可清理；成功與兩種早期失敗均驗證。
保護設定失敗分支也共用清理，保留原 errno；本批未強制重現該分支。

**FiliconTests 1175 Swift Testing methods／122 suites，加 16 XCTest**
全過，零 issues，一個外部 live 方法未啟用；原相關 App **83 methods／
七 suites** 全過，84 PNG。766 份來源自 initial green 凍結，七個
既有雙 Swift 程序情境／14 個 worker 再次通過。

追加 foreground channel publication **六 methods／一 suite** 全過，
56 PNG；本批相關 App 合計 **89 methods／八 suites、140 PNG**，
其餘 App suites 未重跑。三份原生 build／封裝／正式 verify、簽章
與七語各 1822 keys／values 全過；九份固定 manifests 共 1477 筆
SHA-256 entries 核對。

詳見[附件自身暫存清理驗收](Attachment-owned-temporary-cleanup-validation.md)。
Fstatat／unlinkat 之間仍有 syscall 邊界；後續 maintenance 沿用
既有暫存政策，不宣稱永久保留或任意外部 writer 的全域原子性。
更早一次 data stage corrupt 原因仍未確認；真人 UI／VoiceOver、
macOS 14 實機、外部帳號／公證仍待，整體 partial／48 項分類不變。

## 附件暫存 inode 與發布後驗證（2026-10-25）

接續 `d347d09`，重現暫存名稱在安裝前被換成其他 inode 或內容
被改寫，Store 仍回原 digest metadata；link 成功後也沒有再驗證
新目的地。正式 red 兩 methods／45 cases 回報 57 issues，產品
只增加觀測點；只改 Store，原測試完全不改即轉 green。

三種入口把開啟中的 writer descriptor 傳給安裝器，安裝前核對
device／inode／大小與 SHA-256，新 link 後再檢查預期 inode 與
內容。EEXIST 的有效競爭勝出者依既有完整內容規則重用；無法證明
的新目的地回錯並保留現場，避免誤刪後來出現的有效副本。壞 CAS
修復不會自動執行，測試只在狀態 assertion 後修復自己的 sandbox。

**FiliconTests 1174 Swift Testing methods／122 suites，加 16 XCTest**
全過，零 issues，一個外部 live 方法未啟用；原相關 App **83 methods／
七 suites** 全過，84 PNG。766 份來源自 initial green 凍結，七個
既有雙 Swift 程序情境／14 個 worker 再次通過。

追加 foreground channel publication **六 methods／一 suite** 全過，
56 PNG；本批相關 App 合計 **89 methods／八 suites、140 PNG**，
其餘 App suites 未重跑。三份原生 build／封裝／正式 verify、簽章
及七語各 1822 keys／values 全過；九份固定 manifests 共 1483 筆
SHA-256 entries 核對，詳見
[附件暫存身分驗收](Attachment-temporary-identity-validation.md)。
任意協定外 writer 的所有 syscall 邊界、不同 authority、完整
transition generation、跨主機／雙 GUI App 仍有邊界。更早一次
data stage corrupt 原因仍未確認；真人 UI／VoiceOver、macOS 14
實機、外部帳號／公證仍待，整體 partial／48 項分類不變。

## 附件 inventory descriptor 掃描（2026-10-25）

接續 `1241dfa`，重現 inventory 在 URL metadata 檢查與 pathname
列目錄之間，目錄重新命名／替換導致盤點錯誤；預取的 leaf metadata
也可能過時，且掃描原本沒有等待另一 Store 的 root 獨占鎖。正式
red 三 methods／25 cases 回報 26 issues，產品只增加觀測點；只改
Store 後，原測試完全不改即轉 green。

Root／quarantine／shard 現在以 O_NOFOLLOW descriptor 固定，掃描
全程持 root LOCK_SH，目錄列舉使用獨立 description 的 fdopendir／
readdir，leaf 則用 fstatat(AT_SYMLINK_NOFOLLOW) 讀目前狀態。真正
ENOENT 略過，link／存取錯誤拒絕，其他非 regular file 保留略過語意。
目錄替換不會改掃到外部 witness；修復後正常盤點、還原及精確讀取。

**FiliconTests 1172 Swift Testing methods／122 suites，加 16 XCTest**
全過，零 issues，一個外部 live 方法未啟用；原相關 App **83 methods／
七 suites** 全過，84 PNG。766 份來源自 initial green 凍結，七個
既有雙 Swift 程序情境／14 個 worker 再次通過。

追加 foreground channel publication **六 methods／一 suite** 全過，
56 PNG；本批相關 App 合計 **89 methods／八 suites、140 PNG**，
其餘 App suites 未重跑。三份原生 build／封裝／正式 verify、簽章
與七語各 1822 keys／values 全過；九份固定 manifests 共 1477 筆
SHA-256 entries 核對，詳見
[附件 inventory 驗收](Attachment-inventory-descriptors-validation.md)。
共享 ingest writer 仍可並行，沒有宣稱檔案／SQLite 全域原子快照；
協定外寫入、不同 authority、完整 transition generation 仍有邊界。
更早一次 data stage corrupt 原因仍未確認；真人 UI／VoiceOver、
macOS 14 實機、外部帳號／公證仍待，整體 partial／48 項分類不變。

## 附件暫存建立與 descriptor 寫入（2026-10-25）

接續 `c6f206c`，重現 data／file 在暫存建立前 root 被移走或改成
symlink 時，仍重開 pathname 寫入，正常 ingest 失敗，外部目錄另
留下暫存檔。正式 red 兩 methods／14 cases 共六 issues，產品只
增加觀測點；prepared 與安裝前替換、原 Foundation 保護類別作 controls。

三入口現在共用 openat 獨占建立，直接以同一 descriptor 寫入與同步，
安裝／清理沿用固定 root。Data 在寫第一個 byte 前設 Class B，兩種
大小的正式對照確認 F_GETPROTECTIONCLASS 與 Foundation 原選項相同。
保護類別設定失敗即清理空檔並回傳系統錯誤；CAS 的 linkat 原子發布
與共享 root 鎖保留。原測試不改轉 green，14 cases 全過。

**FiliconTests 1170 Swift Testing methods／122 suites，加 16 XCTest**
全過，零 issues，一個外部 live 方法未啟用；766 份來源自 initial
green 凍結，七個既有雙 Swift 程序情境／14 個 worker 再次通過。
原相關 App **83 methods／七 suites** 全過，84 PNG。

追加 foreground channel publication **六 methods／一 suite** 全過，
56 PNG；本批相關 App 合計 **89 methods／八 suites、140 PNG**，
其餘 App suites 未重跑。三份原生 build／封裝／正式 verify、簽章
及七語各 1822 keys／values 全過；九份固定 manifests 共 1486 筆
SHA-256 entries 核對，詳見
[附件暫存寫入驗收](Attachment-descriptor-write-validation.md)。
來源 fileURL 替換、不同 authority、不支援 Data Protection 的檔案
系統、完整 transition generation、跨主機／雙 GUI App 仍有邊界。
更早一次 data stage corrupt 原因仍未確認；真人 UI／VoiceOver、
macOS 14 實機、外部帳號／公證仍待，整體 partial／48 項分類不變。

## 附件 CAS 副本驗證與獨占安裝（2026-10-24）

接續 `0ffb223`，重現 data／file ingest 接受同長度損壞與截短的既有
副本，data 在安裝競爭時也只憑目的地存在就回報成功；有效競爭副本
則可能讓 file 入口回覆 FileManager 衝突。正式 red 兩 methods／54
cases 共 28 issues，產品只增加安裝觀測點，prepared 作既有控制。

三種入口改共用固定 shard descriptor 的 regular file／長度／完整
SHA-256 驗證，linkat 獨占安裝；EEXIST 必須重驗勝出者。有效副本的
inode／mode／大小保留，無效副本拒絕而不覆寫，其他系統錯誤保留
code。暫存以 root 相對 unlinkat 清理；Data 保護與共享 root 鎖保持。
原 54 cases 完全不改即轉 green，產品及測試自 initial green 凍結。

**FiliconTests 1168 Swift Testing methods／122 suites，加 16 XCTest**
全過，零 issues，一個外部 live 方法未啟用；原相關 App **83 methods／
七 suites** 全過，84 PNG，766 份來源相同。七個既有雙 Swift 程序
情境／14 個 worker 再次通過。

追加 foreground channel publication **六 methods／一 suite** 全過，
56 PNG；本批相關 App 合計 **89 methods／八 suites、140 PNG**，
其餘 App suites 未重跑。三份原生 build／封裝／正式 verify、簽章
及七語各 1822 keys／values 全過；九份固定 manifests 共 1477 筆
SHA-256 entries 核對，詳見
[附件 CAS 安裝驗收](Attachment-cas-installation-validation.md)。
協定外寫入、不同 authority、原始路徑替換與完整 transition
generation 仍有邊界；拒絕損壞副本不代表自動修復。更早一次 data
stage 的 corrupt 原因仍未確認；真人 UI／VoiceOver、macOS 14 實機、
外部帳號／公證仍待，整體 partial／48 項分類不變。

## 附件 ingest 暫存存續協調（2026-10-24）

接續 `909a27c`，重現另一 Store 的清理會刪掉仍在 ingest 寫入或
等待安裝的暫存檔，正常 stage 因路徑消失失敗。三種 ingest 也會
略過獨立程序的 root 鎖。正式 red 三 methods／15 cases 回報
46 issues，產品只有觀測點變更；只改 Store 加入共享 root 鎖後，
原測試完全不改轉 green。

三種入口在暫存建立前取得 LOCK_SH，安裝及自身清理結束後才釋放，
maintenance 的 LOCK_EX 須等待。File／prepared 開啟 handle 尚未
寫入與三種入口安裝前，均覆蓋成功／注入失敗；失敗無 token／容量
殘留，可正常重試並提交一個 owner。三種 ingest 另確認會等待真正
獨立 Python process 的 root LOCK_EX，既有兩搬移 controls 也保留。
Data 保護選項不變，root descriptor 在進入 upload-index SQL 前關閉。

**FiliconTests 1166 Swift Testing methods／122 suites，加 16 XCTest**
全過，零 issues，一個外部 live 方法未啟用；相關 App **83 methods／
七 suites** 全過，84 PNG。766 份來源自 initial green 凍結，七個
既有雙 Swift 程序情境／14 個 worker 再次通過；其餘 App suites 未重跑。

Debug／雙架構 Release build／正式 verify、獨立 ad-hoc Release
package 與七語各 1822 keys／values 全過。八份固定 manifests 共
1412 筆 SHA-256 entries 核對，詳見
[附件 ingest 協調驗收](Attachment-ingest-coordination-validation.md)。
協定外檔案操作、不同 authority、吞吐量／公平性與完整 transition
generation 仍有邊界。更早一次 data stage 的 corrupt 原因仍未確認；
真人 UI／VoiceOver、macOS 14 實機、外部帳號／公證仍待，整體 partial／
48 項分類不變。

## 附件暫存清理與根目錄替換（2026-10-24）

接續 `4bc3795`，重現 inventory 暫存 URL 的根目錄被替換後，清理
會刪到 CAS 外同名檔案；字串前綴也允許巢狀檔案及遞迴刪除目錄。
正式 red 四 methods／38 cases 回報 36 issues，產品只增加觀測點。
Store 改用固定 root descriptor、LOCK_EX 與單層 unlinkat，只接受
根目錄直接子項，拒絕目錄；symlink 只移除連結本身。Lifecycle
依實際 unlink 成功增加計數，已消失的項目不再被誤計。

原測試不改即轉 green，38 cases 全過。首次完整核心在系統鎖定時
回報 278 issues，原件保留；data worker 明確記錄 consoleLocked=true、
open errno=1，56 bytes 檔案仍在。解鎖後以相同 766 份來源完整重跑，
**FiliconTests 1164 Swift Testing methods／122 suites，加 16 XCTest**
全過，零 issues，一個外部 live 方法未啟用；相關 App **83 methods／
七 suites** 全過，84 PNG。七個跨程序情境／14 個 worker 再次通過，
正式正常回報均為 consoleLocked=false；其餘 App suites 未重跑。

Debug／雙架構 Release build／正式 verify、獨立 ad-hoc Release
package 與七語各 1822 keys／values 全過。八份固定 manifests 共
1560 筆 SHA-256 entries 核對，詳見
[附件暫存清理驗收](Attachment-temporary-cleanup-validation.md)。
沒有修改檔案保護或啟動真實 App。跨 Store ingest 暫存寫入者的持有
登記仍有邊界；更早一次 data stage 的 corrupt 未捕捉當時 errno，
原因仍未確認。真人 UI／VoiceOver、macOS 14 實機、外部帳號／公證
仍待，整體 partial／48 項分類不變。

## 附件缺檔退休與復原競爭（2026-10-24）

接續 `5c83ed4`，重現 reconcile 的空 inventory 已過時，卻清除後來
恢復的無 owner 索引、新 quarantine 期限及容量；原本已有 owner／
upload 的 SQL 保護仍有效，但報告會把未刪除 row 算成已清除。
只加觀測點的正式 red 兩 methods／25 cases 回報 71 issues，修正
Store／Lifecycle／repository 後，原測試不改轉 green。

缺檔退休改在同一 BEGIN IMMEDIATE 交易內核對完整觀測索引、目前
持有者及 active／quarantine 的實際存在狀態。Descriptor 及 root 鎖
檢查的權限／結構錯誤直接回傳，檔案恢復或新索引出現就保留原 row；
只依實際 SQL 退休增加 removedMissingRecords。三種 stage 可先完成
ingest，登錄則等退休交易結束，新的 quarantine 期限與容量保留。

**FiliconTests 1161 Swift Testing methods／122 suites，加 16 XCTest**
全過，零 issues，一個外部 live 方法未啟用；相關 App **83 methods／
七 suites** 全過，84 PNG。766 份來源自 initial green 凍結，七個
雙程序情境／14 個 worker 再次通過；其他 App suites 未重跑。

Debug／雙架構 Release build／正式 verify、獨立 ad-hoc Release
package，以及七語各 1822 keys／values 全過。八份固定 manifests
共 1421 筆 SHA-256 entries 核對，詳見
[附件缺檔退休驗收](Attachment-missing-retirement-validation.md)。先前
首次 data stage 失敗原因仍未確認；真人 UI／VoiceOver、macOS 14
實機、外部帳號／公證仍待，整體 partial／48 項分類不變。

## 附件讀取與無法存取的庫存（2026-10-24）

接續 `a5a121b`，重現 CAS 父目錄不可存取時 inventory 回空，reconcile
因而退休仍有檔案的 quarantine index；原 state、deadline 與容量在
重開 SQLite 後消失。直接讀取／存在檢查也會將權限拒絕當成缺檔，
一般讀取會接受 root／shard symlink。正式 red 五 methods／49 cases
共 28 issues，修正只改 Store，原測試不改即轉 green。

Inventory／存在檢查現在只將 ENOENT 視為不存在；其他失敗保留錯誤。
兩個讀取入口共用固定 descriptor，檢查 safe metadata、regular file、
長度與 SHA-256，各自容量限制不變。權限恢復後可正常 reconcile、
新增 owner 並精確讀取；權限拒絕不再導致 index 被當成缺檔清除。

**FiliconTests 1159 Swift Testing methods／122 suites，加 16 XCTest**
全過，零 issues，一個外部 live 方法未啟用；原相關 App **83 methods／
七 suites** 全過，84 PNG。766 份來源自 initial green 凍結，七個
雙程序情境／14 個 worker 再次通過。

追加頻道發布、原生檢視器及明確缺檔 **40 methods／三 suites** 全過，
71 PNG；本批相關 App 合計 **123 methods／10 suites、155 PNG**，
其他 App suites 未重跑。三份原生建置／封裝、正式 verify／簽章／
資源及七語各 1822 keys／values 全過。九份固定 manifests 共
1493 筆 SHA-256 entries 核對，詳見
[附件讀取與庫存驗收](Attachment-read-access-validation.md)。先前首次
data stage 失敗原因仍未確認；真人 UI／VoiceOver、macOS 14 實機、
外部帳號／公證仍待，整體 partial／48 項分類不變。

## 附件檔案系統錯誤分類（2026-10-24）

接續 `aaef5a7`，以暫存 CAS 的權限控制獨立重現存取失敗被誤報為
corrupt。五 methods／26 cases 的正式 red 共 26 issues；只改 Store
共同 descriptor 路徑，保留 POSIX code 及原 FileHandle 讀取錯誤，
原測試不改即轉 green。Symlink／非目錄、非 regular file、長度與
SHA-256 不符仍維持原有拒絕，檔案保護與 root／SQLite 協調未改。

重開 repository 後核對原 token、metadata、stagedAt、容量及 owner，
確認 stage／commit／引用失敗不留下新所有權；恢復權限後可正常重試。
搬移保留恢復所需副本，GC 的 unlink 被拒時 SQL rollback 保留 index
與 deadline。狀態保留本來已正確，本批修正的是錯誤分類。

**FiliconTests 1155 Swift Testing methods／122 suites，加 16 XCTest**
全過，零 issues，一個外部 live 方法未啟用；相關 App **83 methods／
七 suites** 全過，84 PNG，766 份來源自 initial green 凍結。七個
跨程序情境／14 個 worker 再次通過；其他 App suites 未重跑。

Debug／雙架構 Release build／verify、獨立 ad-hoc Release package
及七語各 1822 keys／values 全過。首輪 Release 續接時已中斷，沒有
成功摘要或結束碼，原件保留；改用新 DerivedData 的正式 Release
成功。八份固定 manifests 共 1421 筆 SHA-256 entries 核對，詳見
[附件檔案系統錯誤分類驗收](Attachment-access-error-validation.md)。
先前首次 data 入口失敗原因仍未確認；真人 UI／VoiceOver、macOS 14
實機、外部帳號／公證仍待，整體 partial／48 項分類不變。

## 附件雙 Swift 程序 Lifecycle（2026-10-24）

接續 `94bb7f6`，本批只增加測試與文件，472 份產品／建置輸入不變。
兩個獨立原生 XCTest worker 各自執行實際 Lifecycle／Store／repository，
共用 CAS 與 SQLite；七個情境涵蓋引用反向交錯、終止持鎖者後恢復、
GC 與三種 stage＋commit，核對 owner、token、內容、容量與完整 grace。

根鎖停用控制回報 18 issues，不同 index 控制回報 32 issues；產品碼
已精確還原。最終核心情境啟動 14 個 worker，12 個正常回報、兩個預期
終止，並驗證同一 CAS／index。初版零項 worker 選擇器已修正；首次
data 入口的 corrupt 原因未確認，原件與診斷保留，未以重試或降級保護
選項掩蓋。其後原碼 GC 重跑、加診斷完整情境及正式回歸均通過。

**FiliconTests 1150 Swift Testing methods／122 suites，加 16 XCTest**
全過，零 issues，一個外部 live 方法未啟用；相關 App **83 methods／
七 suites** 全過，84 PNG，766 份來源相同，其他 App suites 未重跑。
沿用 `94bb7f6` 的三份原生 bundle，正式重新 verify／架構／簽章／資源
及七語各 1822 keys／values 均通過，未重新建置產品。八份固定 manifests
共 1914 筆 SHA-256 entries 核對，見
[附件雙程序驗收](Attachment-process-lifecycle-validation.md)。
雙 GUI App、macOS 14 實機、首次 data 失敗診斷、真人 UI／VoiceOver、
外部帳號／公證仍待，整體 partial／48 項分類不變。

## 附件跨 Store 根目錄協調（2026-10-24）

接續 `07aefca`，以控制點重現兩個 Store 反向搬移各刪一份有效來源，
造成 active／quarantine bytes 全失。正式 red 只加觀測 API／callback，
四 methods／10 cases 共 30 issues。改以共同 root directory descriptor
的 flock 協調，原測試不改即轉 green；產品與測試自 initial green 凍結。

搬移、GC 與直接刪檔用 LOCK_EX，stage／commit／addReference 的內容
validator 用 LOCK_SH；檔案操作關閉 descriptor 後才返回下一段 SQL，
維持 SQLite → root 的取鎖順序。反向搬移、三種刪檔與三種登錄均等待
前一檔案操作，WAL observer 可確認登錄未提前提交。獨立 Python process
持有同一 flock 的兩 cases 通過；完整雙 process Swift Lifecycle 仍待。

Red v1 的 Foundation waitUntilExit 停滯經程序取樣定位，改為非同步
terminationHandler，原始中斷證據保留；續接時另發現 Core v1 在 183
methods 中斷，沒有結束碼或摘要，未計為驗收。完整重跑 **FiliconTests
1148 Swift Testing methods／122 suites，加 16 XCTest** 全過，零 issues，
一個外部 live 方法未啟用；相關 App **83 methods／七 suites** 全過，
保存 84 PNG，766 份來源與 initial green 相同。其他 App suites 未重跑。
Debug／雙架構 Release build／verify、獨立 ad-hoc Release package 與七語
各 1822 keys／values 全過；七份固定 manifests 共 1291 筆 SHA-256 entries
核對，詳見[附件根目錄協調驗收](Attachment-root-coordination-validation.md)。
Advisory 協定外的檔案操作與所有權政策仍有邊界；真人 UI／VoiceOver、
macOS 14 實機、外部帳號／公證仍待，整體 partial／48 項分類不變。

## 附件搬移與副本完整性（2026-10-23）

接續 `79e2a58`，重現 quarantine／restore 因只檢查 regular file 而刪除
唯一有效來源，保留損壞目的地並完成錯誤狀態；root／shard symlink 也可
導向 CAS 外目標。正式 red 三 methods／46 cases 共 77 issues，只改
AttachmentStore，原測試不改即轉 green。

搬移改用固定目錄 descriptor、SHA-256 驗證與 exclusive rename；只在
有效目的地保留下才移除重複來源，錯誤目的地會保留副本及 SQL 待重播
意圖。覆蓋空檔、多區塊、超大 sparse file、symlink、FIFO／目錄，
並在重開 SQLite、清除測試壞副本後成功重播、以 owner 精確讀取。

**FiliconTests 1144 Swift Testing methods／122 suites，加 16 XCTest**
全過，零 issues，一個外部 live 方法未啟用；相關 App **83 methods／七
suites** 全過，保存 84 PNG，766 份來源與 initial green 相同。其他 App
suites 未重跑。Debug／雙架構 Release build／verify、獨立 ad-hoc Release
package 與七語各 1822 keys／values 全過；七份固定 manifests 共 1278 筆
SHA-256 entries 核對，詳見[附件搬移完整性驗收](Attachment-transfer-integrity-validation.md)。
跨 Store／獨立 process 同時反向搬移仍待協調；真人 UI／VoiceOver、
macOS 14 實機、外部帳號／公證仍待，整體 partial／48 項分類不變。

## 附件提交完整性與 token 保留（2026-10-23）

接續 `150bbbe`，重現 stage 後的 bytes 遺失、損壞或路徑替換，commit
仍先消耗 token、建立引用，之後才在還原或讀取失敗。正式 red 兩
methods／24 cases 產生 110 issues；只改 Lifecycle／repository，將
內容驗證放入讀取 token metadata 的同一寫入交易，原測試不改即轉 green。

Active／quarantine 各九種替換確認拒絕時不留下引用，原 metadata、
stagedAt、容量與 token 在重開 SQLite 後仍保留；修復 bytes 後原 token
可成功重試。另六 cases 確認驗證依 persisted metadata，呼叫端另一份
有效 blob 或非法 ID 都不能改變驗證對象，CAS 外測試目標內容及目錄清單
維持原值。

**FiliconTests 1141 Swift Testing methods／122 suites，加 16 XCTest**
全過，零 issues，一個外部 live 方法未啟用；相關 App **83 methods／七
suites** 全過，保存 84 PNG，766 份來源與 initial green 完全相同。其他
App suites 未重跑。Debug／雙架構 Release build／verify、獨立 ad-hoc Release
package 與七語各 1822 keys／values 全過；七份固定 manifests 共 1277 筆
SHA-256 entries 核對，詳見[附件提交完整性驗收](Attachment-commit-integrity-validation.md)。
SQL 後故障仍採 DB-first／reconcile；原始檔案操作、低層空 validator 等
仍有邊界。真人 UI／VoiceOver、macOS 14 實機、獨立 process、外部帳號／
公證仍待，整體 partial／48 項分類不變。

## 附件登錄內容完整性（2026-10-23）

接續 `aba4eda`，重現 ingest／reference preflight 後的 regular file 被
錯誤內容取代，交易仍接納 token／owner；兩 methods／40 cases 的正式
red 產生 24 issues。只改 AttachmentStore，將存在檢查補為同一 descriptor
的長度與完整 SHA-256 串流驗證後，原測試不改即轉 green。

三種 stage 與 active／quarantine 引用涵蓋正確 atomic replacement、
同長度錯誤內容、截短、leaf／shard／root symlink、FIFO、目錄。再補
空檔、256 KiB 邊界、尾端損壞與非法容量 metadata，共四 methods／48
cases；拒絕時不留下新 owner、token 或 blob row，外部目標內容不變。

**FiliconTests 1139 Swift Testing methods／122 suites，加 16 XCTest**
全過，零 issues，一個外部 live 方法未啟用；相關 App **83 methods／七
suites** 全過，保存 84 PNG。兩次回歸的 766 份來源相同，其他 App suites
未重跑。Debug／雙架構 Release build／verify、獨立 ad-hoc Release package
與七語各 1822 keys／values 均通過。七份固定 manifests 共 1277 筆 SHA-256
entries 核對，詳見[附件登錄完整性驗收](Attachment-admission-integrity-validation.md)。
交易後的原始檔案修改、低層無 validator 呼叫等仍有邊界；真人 UI／
VoiceOver、macOS 14 實機、獨立 process、外部帳號／公證仍待，整體
partial／48 項分類不變。

## 附件 GC 與持有者登錄交易（2026-10-23）

接續 `6bb4d7e`，重現最後 SQL 重驗後的新 reference 已提交，舊 GC 卻刪掉
唯一 bytes；data／file／prepared stage 在 ingest 到登錄之間失去 bytes，
仍回傳 token。正式 red 只增加觀測點，兩 methods／七 cases 共 11 issues，
三個保留 active 副本的 controls 通過。Sendable 編譯失敗的第一版保留，
改用不可變 URL 的 descriptor 能力後，原測試不改的 initial green 全過。

GC 重驗、同步刪檔與 SQL 退休現在在同一 BEGIN IMMEDIATE 寫入交易內，
沒有 actor suspension；Lifecycle 的三種 stage 與 addReference 在寫入交易
內驗證 bytes 後才登錄。GC 先完成時，晚到的請求以 missing 失敗而不留下
缺檔 owner／token；有效 active 副本仍可正常登錄與 commit。

擴充同一／不同 repository 連線控制，既有刪檔後 fixture 配合新的入場
順序，保留 bytes、精確 token、容量與完整 grace 檢查。刪檔後 fault 仍可
rollback SQL，由正常 reconcile 清理缺檔 index，未宣稱 unlink 可 rollback。

**FiliconTests 1135 Swift Testing methods／122 suites，加 16 XCTest**
terminal exit 0、零 issues，一個外部 live 方法未啟用。相關 App **83
methods／七 suites** 全過，保存 84 PNG，Core／App 的 766 份來源相同。
原解析器漏計 Selected tests 的 XCTest，保留修正歷程並只重解析原日誌；
其他 App suites 未重跑，未把歷史全套結果算成本批結果。

獨立 DerivedData 的 Debug／雙架構 Release build／verify、全新 ad-hoc
Release package 與七語各 1822 keys／values 全過。七份固定 manifests 共
1283 筆 SHA-256 entries 核對，見
[附件 GC／登錄交易驗收](Attachment-gc-transaction-validation.md)。未驗證 bytes 的
低層 repository 呼叫、原始檔案改動、不同 index authority 與完整 generation
仍有邊界；真人 UI／VoiceOver、macOS 14 實機、獨立 process、外部帳號／
公證仍待，整體 partial／48 分類不變。

## 附件 GC 刪檔前的快照重驗（2026-10-23）

接續 `88f0067`，重現 GC 已選中舊隔離後，新引用先提交 SQL 但尚待
restore，舊 GC 仍刪掉唯一 quarantine bytes，導致新還原 missing；新隔離
尚未到期與 index 已退休時的 bytes 也被刪除。正式 red 只增加刪檔前觀測
callback，一 method／六 cases 共 13 issues，正常未變更的回收控制通過。

原測試不改的 green 六 cases 全過。現在進入檔案 store 前，以單一 SQL
查詢重驗原隔離狀態、時間及當下沒有 reference／upload，改變則跳過。
Upload、reference、pending、quarantined 與退休 index 均有控制，新引用
可正常還原，後續 grace 保留與回收亦驗證。

本批按影響範圍執行完整 attachment lifecycle／quota 與相關 App 回歸：
**127 methods／九 suites** terminal exit 0、零 issues，保存 84 PNG；
766 份來源與定向 green 相同。未重跑跨功能全套測試，也未將歷史完整
回歸算成本批結果。

獨立 DerivedData 的 Debug／雙架構 Release build／verify、全新 ad-hoc
Release package 與七語各 1822 keys／values 全過。七份固定 manifests 共
1271 筆 SHA-256 entries 核對，見
[附件 GC 刪檔前驗收](Attachment-gc-predelete-validation.md)。SQL SELECT 與刪檔
之間仍有 await；檢查後的新持有者、相同時間值的不同 transition、stage
token 登錄與跨 process 共同交易仍有邊界。真人 UI／VoiceOver、macOS 14
實機、外部帳號／公證仍待，整體 partial／48 分類不變。

## 附件 GC 刪檔後的 index 退休（2026-10-23）

接續 `00d6ea8`，重現 GC 刪除舊隔離檔案後，新同內容上傳已建立新的
pending／quarantined transition，舊 GC 仍刪除新 row，使 50 bytes 與
uniqueBlobCount 記帳歸零；有新持有者或另一 collector 已退休時也錯報
deleted。正式 red 一 method／六 cases 共 19 issues，產品完全等於 parent；
未發生新工作的正常隔離控制通過。

原測試不改的 green 六 cases 全過。SQL 現在只刪除仍符合原隔離狀態與
時間、且沒有 reference／upload 的 row；只有真正退休時才增加 deleted。
新 upload、reference、pending、quarantined 與另一 collector 都有控制，
驗證 bytes、精確 token、容量、新 grace 與不重複計數。

本批按影響範圍執行完整 attachment lifecycle／quota 與相關 App 回歸：
**126 methods／九 suites** terminal exit 0、零 issues，保存 84 PNG；
766 份來源與定向 green 相同。未重跑跨功能全套測試，也未將歷史完整
回歸算成本批結果。

獨立 DerivedData 的 Debug／雙架構 Release build／verify、全新 ad-hoc
Release package 與七語各 1822 keys／values 全過。七份固定 manifests 共
1271 筆 SHA-256 entries 核對，見
[附件 GC 退休驗收](Attachment-gc-retirement-validation.md)。只處理刪檔後的 SQL
退休，未建立共同 generation；刪檔前的新持有者交錯、stage token 登錄與
跨 process 共同交易仍有邊界。真人 UI／VoiceOver、macOS 14 實機、外部
帳號／公證仍待，整體 partial／48 分類不變。

## 附件新 pending 期限與舊隔離盤點（2026-10-23）

接續 `a44f58c`，重現 reconcile 在檔案移動後暫停，新引用出現再移除，
建立第 30 秒的 pending 標記。舊盤點回呼雖在第 40 秒恢復，仍把 SQL 時間
改回原值，第 61 秒提前回收。正式 red 兩 methods／五 cases 共五 issues，
產品完全等於 parent；只有新的 pending case 失敗，其餘四個 controls 通過。

原測試不改的 green 全過。SQL 隔離發布現在以目前資料列標記與呼叫端
提供時間的較大值保護未完成 transition，已完成隔離的期限仍保留。控制
另證明首個 abort／remove 完成回呼可採用較晚時間，沒有固定所有 pending。

本批按影響範圍執行完整 attachment lifecycle／quota 與相關 App 回歸：
**125 methods／九 suites** terminal exit 0、零 issues，保存 84 PNG；
766 份來源與定向 green 相同。未重跑跨功能全套測試，也未將歷史完整
回歸算成本批結果。

獨立 DerivedData 的 Debug／雙架構 Release build／verify、全新 ad-hoc
Release package 與七語各 1822 keys／values 全過。七份固定 manifests 共
1271 筆 SHA-256 entries 核對，見
[附件新 pending 期限驗收](Attachment-pending-deadline-validation.md)。檔案與 SQL
仍分開操作；後續 transition、GC 刪檔、stage token 登錄與跨 process
共同交易仍有邊界。真人 UI／VoiceOver、macOS 14 實機、外部帳號／公證
仍待，整體 partial／48 分類不變。

## 附件已完成隔離的期限重播（2026-10-23）

接續 `f0ee609`，重現單一引用的重複移除，以及較晚完成的 abort／remove
callback，把已完成隔離的時間延後 30 秒，原期限到達後無法回收。正式
red 兩 methods／五 cases 共 12 issues，產品完全等於 parent；訊息／聊天
批次移除的兩個 controls 通過，原測試不改的 initial green 通過。

現在同一 transaction 中未實際刪除引用、且 row 已 quarantined 時保留
完成狀態；SQL 隔離發布也保留當下已完成的非 NULL 時間。新的 pending
transition 仍會重新設定期限。最後四 methods／八 cases 全過，另證明新
reference／upload 取得新 grace，以及 SQL 已完成但檔案未移動時仍可重試。

本批按影響範圍執行完整 attachment lifecycle／quota 與相關 App 回歸：
**123 methods／九 suites** terminal exit 0、零 issues，保存 84 PNG；
766 份來源與定向 green 相同。未重跑跨功能全套測試，也未以歷史完整
回歸結果替代本批結果。

獨立 DerivedData 的 Debug／雙架構 Release build／verify、全新 ad-hoc
Release package 與七語各 1822 keys／values 全過。七份固定 manifests 共
1275 筆 SHA-256 entries 核對，見
[附件隔離重播驗收](Attachment-quarantine-replay-validation.md)。舊 snapshot 與
新 pending 交錯、GC 刪檔、stage token 登錄及跨 process 交易仍有邊界；
真人 UI／VoiceOver、macOS 14 實機、外部帳號／公證仍待，整體 partial／48
分類不變。

## 附件引用提交後的晚到還原（2026-10-23）

接續 `246f56c`，重現 commit／addReference 已提交 SQL 引用、檔案尚未
還原時，另一個正常 lifecycle 移除最後引用。舊還原把 bytes 放回 active，
index 保持 quarantined，grace 後回收留下 active 孤兒；新 upload 接手時
也可能保留舊 index 狀態並錯報刪除。

正式 red 兩 methods／八 cases 共 18 issues，產品完全等於 parent；保留
引用的 controls 通過。原測試不改的 green 通過，兩個入口現在都於 restore
後使用既有 SQL guard 重驗 reference／upload，不可達則完成 quarantine。
原 bytes、確切新 token、退休 index 與後續 grace 回收均有控制。

本批按影響範圍執行完整 attachment lifecycle／quota 與相關 App 回歸：
**119 methods／九 suites** terminal exit 0、零 issues，保存 84 PNG；
766 份來源與定向 green 相同。未重跑跨功能全套測試，也未將 parent 的
2462 methods／135 XCTest 計為本批結果。

獨立 DerivedData 的 Debug／雙架構 Release build／verify、全新 ad-hoc
Release package 與七語各 1822 keys／values 全過。七份固定 manifests 共
1270 筆 SHA-256 entries 核對，見
[附件引用提交後還原驗收](Attachment-reference-restore-validation.md)。GC 判定到
刪檔、stage 寫檔到 token 登錄及跨 process 交易仍有邊界；真人 UI／
VoiceOver、macOS 14 實機、外部帳號／公證仍待，整體 partial／48 分類不變。

## 附件 orphan 盤點與有效上傳（2026-10-23）

接續 `8d196ff`，重現 reconcile 把仍有有效 upload token 的正常 stage
或同內容重 stage 搬到隔離區，原 bytes 無法讀取。在公開設定 staged
lifetime 600 秒／grace 60 秒的控制下，第 61 秒 GC 還會刪除 bytes，SQL
commit 已完成卻無法還原；未將此刪除時序套用到預設 24 小時／七天。

正式 red 兩 methods／五 cases 共 26 issues，產品與 parent 完全相同；
三個 upload cases 失敗，保留 reference 與真正 orphan 的 controls 通過。
原測試不改的 initial green 通過。Orphan 採納現在以 SQL 原子排除目前
reference／upload，既有 row 不覆寫；兩個 reconcile 隔離分支改用既有
owner guard，一般分支保留原 quarantine deadline。

最後四 methods／十一 cases 全過，另驗證新 index／大小／時間／token
不被舊盤點改寫、真正 orphan 仍可回收。擴充測試曾因 internal initializer
編譯失敗，紀錄保留；只改逐欄位比較，產品未再修改。Focused 117 methods／
九 suites、related 441 methods／36 suites 全過，保存 694 PNG。

首次 full 中斷後沒有結束碼，保留 2364 個完成 methods 的原日誌與 2333
PNG，不計為通過。同來源完整 v2 串行 **2462 Swift Testing methods／272
suites，另 135 XCTest** terminal exit 0、零 issues，兩個外部 live methods
未啟用，保存 2361 PNG。最後各階段 766 份來源相同。

獨立 DerivedData 的原生 Debug／雙架構 Release build／verify、全新 ad-hoc
Release package 與三份 bundle 七語各 1822 keys／values 全過。九份固定
manifests 共 6598 筆 SHA-256 entries 核對，見
[附件 orphan 與有效上傳驗收](Attachment-adoption-validation.md)。寫檔到 token
登錄之間、GC 刪檔與跨 process 的共同交易仍有邊界；真人 UI／VoiceOver、
macOS 14 實機、外部帳號／公證仍待，整體 partial／48 分類不變。

## 附件維護還原的可達性（2026-10-23）

接續 `69dd126`，重現 reconcile／collectGarbage 在還原 bytes 的 await
期間，最後 reference 被正常移除，舊工作仍無條件 markActive，造成 active
index／quarantined bytes 並跳過 grace 回收。正式 red 四 cases 共八 issues，
保留 reference 的 controls 通過；只在 reconcile 增加既有 restore fault
callback 作觀測。原測試不改的 initial green 通過，兩個維護入口現在都以
既有 SQL guard 原子重驗 reference／upload，不可達則完成 quarantine。

最後兩 methods／八 cases 涵蓋保留／移除 reference、新 upload 接手與
index 已退休，檢查精確 token、bytes、兩個 namespace 與 grace 刪除。最初
replacement upload fixture 過早要求隔離副本消失，四 issues 與修正歷程
保留；只改暫態期待值，並新增正常 commit 後副本必須消失的斷言。

Focused 113 methods／九 suites、related 437 methods／36 suites 全過，
保存 694 PNG。首輪 related／full 中斷，沒有結束碼，原始日誌與 84／830
PNG 保留，不計為通過。相同凍結來源完整 v2 串行 **2458 Swift Testing
methods／272 suites，另 135 XCTest** terminal exit 0、零 issues，兩個
外部 live methods 未啟用，保存 2361 PNG。最後各階段 766 份來源相同。

原生 Debug／雙架構 Release build／verify、全新獨立 ad-hoc Release package
與三份 bundle 七語各 1822 keys／values 全過。十份固定 manifests 共 5185
筆 SHA-256 entries 核對，見 [附件維護還原驗收](Attachment-maintenance-validation.md)。
只處理 restore 後發布 active；unindexed adoption、其他 quarantine／刪檔
競態及共同交易仍有邊界。真人 UI／VoiceOver、macOS 14 實機、外部帳號與
公證仍待，整體 partial／48 分類不變。

## 圖片審核 OCR 完整文字驗收（2026-10-22）

接續 `d0b5c8f`，對原先失敗的繁中 dark 原生 PNG 穩定重現 Vision 語言
校正把 EXACT 辨為 EXAT，連續五次相同。只停用校正又在日文畫面產生
西里爾 lookalike 字母，指定 en-US 仍失敗；原圖、日誌與探索結果均保留。
現在保留原 corrected reading，必要時增加 raw reading，每一份必須獨立
符合 filename、完整 task、英文 heading 與外部 destination 的所有原
斷言；不跨 reading 拼字、不提供 customWords、不替換 Unicode 或模糊比對。

只改測試辨識，產品 UI／字型／語系與權限未變。新增真正 hidden native
view 的十 cases：兩種語系／外觀 × 完整／缺字／錯字／缺尾段／無 task，
八個負對照仍拒絕。72 張不變原圖、152 observations 的每組皆有一份
reading 獨立通過所有檢查。最後 targeted 五 methods／82 cases、related
54 methods／八 suites 全過，分別保存 72／422 PNG。

首輪完整試跑因 turn 中斷後沒有結束碼，保留原始截斷日誌與 830 PNG，
不計為通過。相同來源完整 v2 串行 **2456 Swift Testing methods／272
suites，另 135 XCTest** terminal exit 0、零 issues，兩個外部 live methods
未啟用，保存 2361 PNG。所有 82 個圖片審核與負對照 cases 在完整環境
亦通過，最後各階段 766 份來源相同。

產品來源未改，沿用 `d0b5c8f` 的三份建置，原 bundle hashes、正式 verify、
簽章／metadata 與七語各 1822 keys／values 複核全過，不宣稱重新建置。
十三份固定 manifests 共 5064 筆 SHA-256 entries 核對，含 23 files 原
建置 provenance，見 [圖片審核 OCR 驗收](Image-review-ocr-validation.md)。
其他 OCR、先前圖片核准／Mermaid 未就緒及真人 UI／VoiceOver、macOS 14
實機、外部帳號／公證仍有邊界，整體 partial／48 分類不變。

## Quota 失敗回復與附件取消清理（2026-10-22）

接續 `a50b1e3`，穩定重現 reserve／commit／release 在 rename 前失敗後，
原 actor 留下 phantom reservation／completed receipt，或把 release 重試
誤判為 no-op。正式 red 六 cases 共 13 issues；原測試不改的 initial green
通過。現在只在 persist 拋錯時回復完整 State，落盤後 fault 仍保留真正
durable 結果。原生 writer 的 reserve／commit 四 cases 證明同一 writer
可明確重試、peer 保留、最終零 reservations。

完整回歸另抓到附件清理競態：舊 abort 恢復新 upload 的 bytes 後，該
upload 已退休，仍無條件 markActive。先只補既有 restore fault callback，
定向 red 兩 cases 三 issues；原測試不改的 green 通過。現在 SQL 原子重驗
reference／upload 可達性，無 owner 就完成 quarantine，index 已退休則
不恢復舊 row。擴充 reference／upload／retired 與 index-deleted controls，
有效 bytes 保留，零 owner 不再被舊 callback 留在 active。

原生卡片 generation 舊固定 +4 改為未落盤 +2／落盤後 +4；附件 fixture
在原期限內等 quarantine。兩次中止的嚴格失敗、其後完整輪次的圖片核准／
Mermaid 三 issues 及不變原方法重驗均保留，沒有把中止輪次當成通過。
最後 targeted 六 methods／52 cases、focused 111 methods／九 suites、
related 435 methods／36 suites 全過，保存 694 PNG。

最後完整 v4 全 runners 跑完：**2455 Swift Testing methods／272 suites，
另 135 XCTest**，terminal exit **1**，只有一個未修改 OCR 方法把 EXACT
辨識為 EXAT；直接檢視原 PNG 可見完整文字。原方法 28 cases 不改重跑通過，
另保存 28 PNG，但完整輪次仍記為未全綠。其餘案例通過，原生卡片、quota、
附件清理、LocalFormats 160 cases 與 Mermaid appearance 同輪通過，保存
2361 PNG；兩個外部 live methods 未啟用。最後各階段 766 份來源相同。

Debug／雙架構 Release build／verify、獨立 ad-hoc Release package 與三份
bundle 七語各 1822 keys／values 全過。十五份固定 manifests 共 11042 筆
SHA-256 entries 核對，見 [Quota 回復與附件清理驗收](Quota-rollback-validation.md)。
Quota／SQLite 共同交易、所有 projector／reconciliation、持續 I/O failure
政策及 OCR 穩定性仍有邊界；真人 UI／VoiceOver、macOS 14 實機、外部帳號
與公證仍待，整體 partial／48 分類不變。

## Quota 讀取器與活躍暫存檔（2026-10-20）

接續 `f2db868`，追查先前 reservation 偶爾未歸零，穩定重現 fresh ledger
reader 清理到另一個 commit 已 fsync、尚未 rename 的暫存檔。正式 red
一 method／兩 cases 共十 issues：rename 失敗，durable reservation 仍在，
記憶體卻已完成；原測試不改的 initial green 通過。現在 persist 與 loader
清理共用安全的 0600 regular lock file／BSD flock；writer 持有至 rename
結束，reader 在 writer 活躍時跳過清理、直接讀最後的 canonical snapshot，
閒置時仍回收 crash 暫存檔。只協調暫存檔生命週期，不把多個 ledger 的
記憶體 state 當成共同交易。

最後 targeted 五 methods／九 cases 通過，涵蓋一次／八次 reader、lock
釋放後回收、unsafe symlink／hardlink／directory、權限，以及真正 SQL
刪除＋quota finalization 的成功／晚期錯誤。首輪控制只有 fixture Date
精度兩 issues，保留紀錄，只改固定時間、完整內容比對不變；產品自 initial
green 後未改。Focused 98 methods／七 suites、相關 430 methods／36 suites
全過，保存 694 PNG。

最後同來源完整串行 **2451 Swift Testing methods／272 suites，另 135
XCTest** terminal exit 0、零 issues，兩個外部 live methods 未啟用，保存
2361 PNG。原初始輸入取消／刪除 32 cases、原刪除／root reload 四 cases
同輪全過；各階段 766 份來源相同。歷史失敗缺少當時 tempfile／rename
trace，未將所有舊 issue 一概歸因於這次重現。

原生 Debug／雙架構 Release build／verify 與全新獨立 ad-hoc Release package
全過，三份 bundle 七語各 1822 keys／values 完全對應來源。八份固定 manifests
共 4260 筆來源／render／bundle／歷程 SHA-256 entries 核對，見
[Quota live reader 暫存檔驗收](Quota-live-reader-validation.md)。多個 writer
的邏輯 state、跨版本交易與其他 I/O 失敗恢復仍有邊界；真人 UI／VoiceOver、
macOS 14 實機及外部驗證等仍待，整體 partial／48 分類不變。

## 輸入欄附件匯入帳號身分（2026-10-19）

接續 `3d94fc4`，以實際 stage barrier 重現帳號切換後，晚到的檔案匯入寫入
新輸入欄、繼續舊批次下一檔，以及晚期錯誤覆蓋新狀態。正式 red 一 method／
四 cases 共 16 issues；原測試不改的 initial green 通過。現在檔案、語音
接受與剪貼簿圖片共用獨立匯入 UUID，帳號 teardown 在 await 前撤銷，舊
adoption／錯誤／完成回呼不能修改新輸入；busy 依仍有效的匯入身分計算。
輸入欄清理只 abort 當時持有的確切 upload tokens，已交給 Send 的附件不
列入清空集合，不按 blob ID 消耗新匯入或第三方 upload。

擴充為五 methods／十 cases，涵蓋帳號切回、重疊匯入、明確取消、部分成功／
重複檔案，以及同內容重匯時新 token、第三方 token、canonical 訊息與共用
bytes 保留。控制擴充的同步 autoclosure／await 編譯失敗與修復紀錄保留，
只修測試先取值再比較，產品未再改。最後 focused 57 methods／九 suites、
相關 426 methods／36 suites 全過，保存 694 PNG。

完整 v1 只有原初始輸入刪除一 case 最後觀察到 reservation 1／預期 0；原
方法未改的 32 cases 定向重跑通過，未宣稱根因已定位。同來源完整 v2 串行
**2447 Swift Testing methods／272 suites，另 135 XCTest** terminal exit 0、
零 issues，兩個外部 live methods 未啟用，保存 2361 PNG，原 32 cases 在
同輪亦通過。最後各階段 766 份來源相同，首次完整失敗與兩輪證據均保留。

原生 Debug／雙架構 Release build／verify 與全新獨立 ad-hoc Release package
全過，三份 bundle 七語各 1822 keys／values 完全對應來源。九份固定 manifests
共 6631 筆來源／render／bundle／歷程 SHA-256 entries 核對，見
[輸入欄附件匯入帳號驗收](Composer-import-account-validation.md)。真人語音／
剪貼簿、聊天切換、完整 voice controller、已送出附件的跨帳號 ownership／
recovery 與跨 process 交易仍有邊界；真人 UI／VoiceOver、macOS 14 實機與
外部驗證仍待，整體 partial／48 分類不變。

## 初始人工輸入帳號切換（2026-10-18）

接續 `ff6b450`，重現 account generation 改變後，已提交但尚未開始推論的
人工回覆留在 queued。正式 red 原 32 cases 中八個 account cases 出現八
issues；原測試不改的 initial green 通過。現在帳號切換同步取消 pending
輸入並釋放其 running reservation，初始普通輸入的 SQL commit 持有原帳號
lease，與既有 context lease 合併後一次鎖定。舊等待者不能撤銷新 admission，
切換後只依原聊天／binding／assistant ID 作原生精確退休，不回存舊內容或
還原新帳號的 composer。

原 32 cases 的 account 分支現在也檢查 durable cancelled；新增 12 cases
涵蓋綁定／未綁定、提交前／提交後，以及同 owner／換 binding／刪除重建。
新回合恰好一次推論、舊回合不進推論，原內容／新 owner 保留、reservations
為零。Targeted v1 八個 addressing／Date 精度 fixture issues 與修正紀錄
保留，產品未再改。最後 targeted 44 cases、focused 44 methods／七 suites、
相關 421 methods／35 suites 全過，保存 694 PNG。

完整 v1 只有既有刪除／root reload 一 case 的三個 issues；原方法未改的四
cases 定向重跑通過，未宣稱根因已定位。同來源完整 v2 串行 **2442 Swift
Testing methods／271 suites，另 135 XCTest** terminal exit 0、零 issues，
兩個外部 live methods 未啟用，保存 2361 PNG。首次失敗與兩輪完整證據均保留，
最後各階段 765 份來源相同。

原生 Debug／雙架構 Release build／verify 與全新獨立 ad-hoc Release package
全過，三份 bundle 七語各 1822 keys／values 完全對應來源。九份固定 manifests
共 6629 筆來源／render／bundle／歷程 SHA-256 entries 核對，見
[初始人工輸入帳號切換驗收](Input-account-transition-validation.md)。本批不
宣稱 account staged attachment ownership／回收、binding ABA 或跨 process
交易已統一。真人 UI／VoiceOver、macOS 14 實機及外部驗證等仍待，整體
partial／48 分類不變。

## 初始人工回合取消退休（2026-10-17）

接續 `2ed6a4b`，重現一般人工輸入已提交、推論尚未開始時，Stop／取代／刪除
可能留下永久 queued 回覆，並還原已提交草稿。正式 red 四 cases／四 issues，
原測試不改的 initial green 通過。現在以精確 SQL transaction 核對原聊天、
binding（含 nil）、assistant ID／role 與 queued 狀態，只更新 cancelled 與
清除 error；主機原 account lease 防護實際 write，不保存舊 UI snapshot。
一般輸入只在 canonical 確認完全未提交時回復草稿，已提交附件維持 reachability；
啟動推論前也重驗原 IDs。優先入站人工回合保留既有協定。

擴充為 32 App cases 與 18 底層 cases，涵蓋綁定／未綁定、文字／附件、正常
保存／晚期錯誤、Stop／立即取代／account／原生刪除，及 terminal／換 owner／
刪除／SQL trigger 失敗等 controls。一般成功保存＋delete 另重現八 issues，
補上正常推論前的原 IDs 檢查。Related v1 只有一 case 在 canonical 已更新但
獨立 delete Task 的配額尚未結算時看見 reservation 1；原期限／斷言不變，
fixture 改讀新 ledger 等完成，產品未再改。編譯與試跑歷程完整保留。

最後 focused 43 methods／七 suites、相關 420 methods／35 suites 全過，
保存 694 PNG。最後同來源完整串行 **2441 Swift Testing methods／271
suites，另 135 XCTest** terminal exit 0、零 issues，兩個外部 live methods
未啟用，保存 2361 PNG。最後各階段 765 份來源相同。Stop 後八個組合以原生
resend 重試，沿用原 IDs、恰好一次推論且無第二份輸入。

原生 Debug／雙架構 Release build／verify 與全新獨立 ad-hoc Release package
全過，三份 bundle 七語各 1822 keys／values 完全對應來源。九份固定
manifests 共 4970 筆來源／render／bundle／歷程 SHA-256 entries 核對，見
[初始人工回合取消退休驗收](Input-retirement-validation.md)。本批不宣稱跨
account generation、owner 變更或 storage 不可讀時的 queued 退休皆已完成，
也不擴大為所有 projector 或跨 process 交易。真人 UI／VoiceOver、macOS 14
實機及外部驗證等仍待，整體 partial／48 分類不變。

## 人工輸入晚期保存錯誤（2026-10-17）

接續 `59f1133`，重現一般人工輸入已保存、quota commit 才拋錯時，推論未
開始、回覆 queued、草稿還原而可能重送。正式 red 一 case／五 issues，
原測試不改的 initial green 通過。現在以這次實際同步 storage write 成功
返回的獨立回條辨認提交，再重驗 admission／generation／取消狀態及原兩個
訊息 IDs，通過後沿用原 CAS／inference 流程，避免重新建立相同輸入。
刪除 control 另重現一 issue，補上晚期恢復前的原 IDs 存在檢查。

新六 cases 包含文字／附件完成同一回合，以及 Stop、立即取代、帳號切換
與原生刪除。首輪完整試跑輸出停滯，保留零 reported issues 的中止紀錄、
830 PNG 與 stack sample，不宣稱確定停滯位置；審閱後將恢復明確限於一般
人工輸入，優先入站回合維持原嚴格失敗／退休協定。原優先人工保存失敗
24 cases 未改，最後與六個新 cases 定向全過；focused 35 methods／六
suites、相關 412 methods／34 suites 全過，保存 694 PNG。

最後同來源完整串行 **2440 Swift Testing methods／271 suites，另 135
XCTest** terminal exit 0、零 issues，兩個外部 live methods 未啟用，保存
2361 PNG；原優先人工 24 cases 同輪亦通過。最後各階段 765 份來源相同。
原生 Debug／雙架構 Release build／verify 與全新獨立 ad-hoc Release package
全過，三份 bundle 七語各 1822 keys／values 完全對應來源。十份固定
manifests 共 5807 筆來源／render／bundle／歷程 SHA-256 entries 核對，見
[人工輸入晚期保存錯誤驗收](Input-commit-receipt-validation.md)。

回條不是 quota journal 修復或跨 repository／process 交易保證；優先入站
協定與明確 Stop／刪除後既有 queued UI 的完整退休語意未擴大宣稱。真人
UI／VoiceOver、macOS 14 實機及外部驗證等仍待，整體 partial／48 分類不變。

## 人工輸入首次保存回復（2026-10-17）

接續 `da9b6cc`，重現一般人工輸入在提交前保存失敗後，user／queued
assistant 仍留在 UI，後續卡片保存將兩筆夾帶寫入 canonical。正式 red 兩
cases／四 issues，原測試不改的 initial green 通過。現在初始輸入先取得
同聊天保存權，持有至首次保存／CAS 或回復路徑結束；只有 canonical 確認
兩個 IDs 都不存在時才移除暫存訊息，並保留原草稿、附件、reply 與其他歷史。
等待另有 admission UUID／generation／取消狀態，舊等待者不能清掉後來工作。

新增三 methods／九 cases 涵蓋文字／附件失敗後重試、真實 SQLite writer
lock 下的卡片排隊、取消、立即取代、正常成功與晚期提交保留。編譯隔離錯誤、
一次草稿完成觀察失敗、主動停止以補強 running 清理條件等紀錄均保留。
最後 focused 34 methods／六 suites、相關 410 methods／34 suites 全過，
保存 694 PNG。完整首份完成試跑有兩個既有案例 issues：OCR 少辨識一字，
及歷史導覽保存／配額等待逾時；原 32 cases 未改定向重跑通過，未宣稱根因
已定位。最後同來源完整串行 **2439 Swift Testing methods／271 suites，
另 135 XCTest** terminal exit 0、零 issues，兩個外部 live methods 未啟用，
保存 2361 PNG。最後各階段 765 份來源相同。

原生 Debug／雙架構 Release build／verify 與全新獨立 ad-hoc Release package
全過，三份 bundle 七語各 1822 keys／values 完全對應來源。十二份固定
manifests 共 8137 筆來源／render／bundle／歷程 SHA-256 entries 核對，見
[人工輸入首次保存回復驗收](Initial-input-persistence-validation.md)。本批
只移除確認未提交的初始輸入，不宣稱晚期錯誤的 queued UI、所有 projector
或跨 repository／process 交易已統一。真人 UI／VoiceOver、macOS 14 實機
及外部驗證等仍待，整體 partial／48 分類不變。

## 原生卡片與直接發布保存（2026-10-16）

接續 `7f55f2d`，以 reservation barrier 重現卡片保存整份聊天時，夾帶尚未
由發布提交的遠端附件，並使失敗被誤認成成功收據。正式 red 一 case／四
issues，原測試未改的 initial green 通過。現在每個聊天的快照保存先取得
獨立 FIFO 保存權；遠端／圖庫／檔案／文字發布持有至原提交或回復路徑結束，
其他保存在取得權利後才擷取快照，既有帳號／binding／取消清理防護保留。

新增九 cases 涵蓋三種附件的保留失敗、晚期提交與成功，以及多張卡片排隊與
另一聊天卡片保存。Fixture 編譯及第二 live store 的 recovery／replica
觀察錯誤均保留紀錄；最後改為寫入前開啟的 canonical SQL reader，原期限與
斷言不變，產品自 initial green 後未改。最後 focused 31 methods／六 suites、
相關 407 methods／34 suites 全過，保存 694 PNG。最後完整串行
**2436 Swift Testing methods／271 suites，另 135 XCTest** terminal exit 0、
零 issues，兩個外部 live methods 未啟用，保存 2361 PNG。原遠端 14 cases
與新增九 cases 在完整測試中亦通過；各階段 765 份來源相同。

原生 Debug／雙架構 Release build／verify 與全新獨立 ad-hoc Release package
均通過，三份 bundle 七語各 1822 keys／values 完全對應來源。八份固定
manifests 共 4271 筆來源／render／bundle／歷程 SHA-256 entries 核對，見
[原生卡片與直接發布保存驗收](Publication-card-persistence-validation.md)。
只協調同一 AppModel 的這些保存入口，不宣稱跨 live store／process 交易已
統一；真人 UI／VoiceOver、macOS 14 實機與外部驗證等仍待，整體 partial／48
分類不變。

## 背景 admission 聊天身分（2026-10-16）

接續 `a085a42`，實際重現等待取消清理時，loaded binding 或原生 reasoning
改動再還原仍讓舊 workflow 推論並修改設定。正式 red 四 cases／16 issues；
原測試不變的 initial green 全過。現在每次 admission 以獨立 UUID 保留聊天
身分票證，metadata 發布不相符身分即同步撤銷，還原不能復活；只補入 execution
lease，原 canonical 精確退休路徑保留。新增三 methods／32 cases，涵蓋兩種
背景來源的五種身分欄位、改名／metadata 暫缺／其他聊天不誤撤銷，並比對
原訊息／peers、無 text-only 降級與零 reservations。Focused v1 一 issue 為
原生非同步保存尚未完成；v2 八 issues 為 fixture 重用 ledger 快照。保留紀錄，
只補保存完成邊界與重讀快照，原期限／斷言與產品不變；最後 targeted 32 cases、
focused v3 的 28 methods、相關 351 methods／25 suites 全通過，保存 638 PNG
與 hashes。完整 v1 只有既有遠端發布一 case／三 issues，原 14 cases 未改
定向重跑通過；同來源完整 v2 串行 **2435 Swift Testing methods／271 suites，
另 135 XCTest** terminal exit 0、零失敗，兩個外部 live methods 未啟用，保存
2361 PNG。各階段的 765 份來源完全相同；首輪遠端發布原因仍未定位。
原生 Debug／雙架構 Release build／verify 與全新獨立 ad-hoc Release package
均通過，三份 bundle 七語各 1822 keys／零缺漏。10 份固定 manifests 共
6577 筆來源／render／bundle／歷程 SHA-256 entries 核對，見
[背景 admission 聊天身分驗收](Background-chat-identity-validation.md)。
仍不宣稱所有 durable owner／跨 repository 交易已統一；整體 partial／48 分類不變。

## 背景 admission 私人身分（2026-10-16）

接續 `2e4a844`，實際重現等待舊取消清理時，私人 persona／模型改動再還原
仍讓舊 workflow 進入推論並修改設定。正式 red 四 cases／16 issues；原測試
不變的 initial green 全過。現在 AgentService 原子取得 profile 與既有私人
turn identity lease，workflow／routine 在 metadata／清理等待前取得並合併
原帳號／run lease，等待後及後續執行沿用。新增四 methods／20 cases，包含
封存還原、presence／unread 不誤撤銷、session 更換拒絕舊 admission 與新 run
恢復，並檢查無 text-only 降級與零 reservations。最後 focused 整個 workflow
suite 的 25 methods、相關 348 methods／25 suites 全通過，保存 638 PNG 與
hashes。最後完整串行 **2432 Swift Testing methods／271 suites，另 135 XCTest**
terminal exit 0、零失敗，兩個外部 live methods 未啟用，保存 2361 PNG；
三階段的 765 份來源完全相同。原生 Debug／雙架構 Release build／verify 與
全新獨立 ad-hoc Release package 均通過，三份 bundle 七語各 1822 keys／
零缺漏。9 份固定 manifests 共 4193 筆來源／render／bundle／歷程 SHA-256
entries 核對，見
[背景 admission 身分驗收](Background-identity-validation.md)。
整體 partial／48 分類不變。

## Workflow 等待期間的撤銷（2026-10-16）

接續 `813fa65`，新增三 methods／八 cases 補驗手動／排程工作等待取消清理時，
配方／啟用狀態或引用改動再還原，原工作仍取消；無關配方改動不撤銷原工作。
原產品 baseline 與 controls 均通過，確認既有 WorkflowService 會取消受影響
執行；沒有宣稱找到新產品缺陷。暫時略過核心取消呼叫的負對照，使六個應撤銷
cases 出現 24 issues，兩個無關 cases 仍通過；之後產品逐位元還原。最後
focused 21 methods、相關 344 methods／25 suites 全通過，保存 638 PNG 與
hashes。最後完整串行 **2428 Swift Testing methods／271 suites，另 135 XCTest**
terminal exit 0、零失敗，兩個外部 live methods 未啟用，保存 2361 PNG；
三階段的 765 份來源完全相同。產品來源未改，沿用 `813fa65` 的原生 Debug、
雙架構 Release 與獨立 package；原 bundle hashes、簽章與 metadata 複核
全通過，三份七語各 1822 keys／零缺漏，沒有宣稱重新建置。10 份固定
manifests 共 4221 筆 SHA-256 entries 核對，含 19 files 的沿用 provenance，見
[Workflow 等待撤銷驗收](Workflow-admission-validation.md)。永久變更只有測試
與文件；整體 partial／48 分類不變。

## 背景工作等待取消清理（2026-10-16）

接續 `b90c95e`，隔離案例重現同聊天舊取消清理尚未完成，新的 workflow 已
開始推論／核准，之後被舊 coordinator cancel 取消。現在 workflow／routine
直接執行入口先等待該聊天目前及後續排隊清理完成，再檢查取消、原帳號權限
與既有執行前防護。正式 red 兩 cases／10 issues；原測試不變的 initial green
全過。新增三 methods／七 cases 涵蓋兩種背景來源的手動／排程、再次排隊清理、
明確取消與隔離帳號失效。最後 focused 整個 workflow suite 的 18 methods、
相關 341 methods／25 suites 全通過，保存 638 PNG 與 hashes。最後完整串行
**2425 Swift Testing methods／271 suites，另 135 XCTest** terminal exit 0、
零失敗，兩個外部 live methods 未啟用，保存 2361 PNG；三階段的 765 份來源
完全相同。原生 Debug／雙架構 Release build／verify 與獨立 ad-hoc Release
package 均通過；三份 bundle 七語各 1822 keys／零缺漏。9 份固定 manifests
共 4201 筆來源／render／bundle／歷程 SHA-256 entries 核對，見
[背景取消清理驗收](Background-cancellation-validation.md)。上一批單次 workflow
逾時的確切原因仍不宣稱已定位；整體 partial／48 分類不變。

## 頁外歷史導覽（2026-10-16）

接續 `2de748b`，Back／Forward 先提交選取與歷史卻未補回頁外 metadata，
導致空白對話。現在精確查找成功才提交位置並載入正常視窗；pending history
支援快速連按，導覽／歷史／帳號變更使舊 callbacks 失效。缺失只移除該目的地，
讀取錯誤保留已提交畫面、歷史與 composer；既有視窗重用，不覆蓋未保存修改。

正式 red 一 method／四 cases／四 issues；原測試不變的 initial green 全過。
Focused v1 八 methods 通過，新增五 methods／16 參數 cases 涵蓋兩方向、
20／240 則歷史與原生改名、草稿／缺失／錯誤修復、快速操作／帳號／刪除
失效、快取與 SQL 完整歷史；原三個 methods 保留。Related v1 的 323 methods／
24 suites 全通過，保存 638 PNG 與 hashes，765 份來源完全相同。完整 v1
只有既有 workflow 的一 case 等待逾時／兩 issues，原 72 cases 定向重跑全過；
helper 僅補呼叫位置、原期限與斷言不變，三次 72 cases 全過，未宣稱定位或
修復原逾時。最後 focused v2 九 methods／兩 suites、related v2 的 338
methods／25 suites 全過，保存 638 PNG 與 hashes。最後完整 v2 串行
**2422 Swift Testing methods／271 suites，另 135 XCTest** terminal exit 0、
零失敗，兩個外部 live methods 未啟用，保存 2361 PNG；三階段的 765 份來源
完全相同。原生 Debug／雙架構 Release build／verify 與獨立 ad-hoc Release
package 均通過；三份 bundle 七語各 1822 keys／零缺漏。12 份固定 manifests
共 7225 筆來源／render／bundle／歷程 SHA-256 entries 核對，見
[頁外歷史導覽驗收](Historical-navigation-validation.md)。仍不宣稱所有導覽
入口或全 snapshot／交易隔離完成；整體 partial／48 分類不變。

## Root 重載保留頁外選取（2026-10-16）

接續 `5df648d`，目前選取若不在第一頁，Reload／Retry 仍會留下指向缺失 UI
物件的 selection／route。現在以精確 metadata 查找補入目前選取，保留原
訊息視窗、composer 與分頁 cursor；查找期間重驗 selection／root／account。
明確缺失才切換對象，保存舊 composer、恢復新草稿，只移除該失效導覽 ID；
查找錯誤則保留舊 UI 並回報失敗。原最後聊天替代草稿防護保留。

正式 red 一 method／四 cases／四 issues。首次修正驗證一個未定位的等待
逾時保留；只改善測試逾時位置資訊、維持原期限與斷言，原四 cases 重跑通過。
Focused v1 四 methods／兩 suites／12 cases 通過，涵蓋 50＋1 metadata／
下一頁去重、20／240 則完整 SQL 歷史、草稿／缺失與失敗恢復、精確 typed
metadata 錯誤及不解碼其他訊息／不改壞資料。Related v1 的 318 methods／24
suites 通過，保存 638 PNG 與 hashes。追加排序比對另重現四 cases／四 issues；
現在下一頁依 repository 的更新時間／ID 順序合併，視窗與 cursor 保留。
最後 focused v2 四 methods／兩 suites／12 cases、related v2 的 318 methods／
24 suites 全通過，保存 638 PNG 與 hashes。最後完整串行 **2417 Swift Testing
methods／271 suites，另 135 XCTest** terminal exit 0、零失敗，兩個外部 live
methods 未啟用，保存 2361 PNG；三階段的 765 份來源完全相同。原生 Debug／
雙架構 Release build／verify 與獨立 ad-hoc Release package 均通過；三份
bundle 七語各 1822 keys／零缺漏。11 份固定 manifests 共 4849 筆來源／
render／bundle／歷程 SHA-256 entries 核對，見
[頁外選取驗收](Root-selection-validation.md)。仍不宣稱所有 root／history
都有 snapshot／交易隔離；整體 partial／48 分類不變。

## Root metadata 更新不能清空已載入歷史（2026-10-16）

接續 `3c60547`，Reload／Retry 的 metadata page 將 messages 清空，但原 loaded
IDs／完整歷史標記仍在，下一次原生改名將其當成刪除。隔離 fixture 真正重現
20 則變零、240 則只剩未載入 140 則，兩入口均成立。現在保留同 ID 的目前
訊息視窗與短位址保留紀錄，metadata 照常更新；移出本輪頁面的聊天清除失效
載入狀態，分頁回訪可重新讀取。原退休 UUID 與最後聊天替代草稿防護保留。

正式 red 兩 methods／六 cases／14 issues；四個改名 cases 的原測試不變即
通過。分頁 fixture 另補等原生 loading 結束，完整訊息與 peers 比對未放寬。
Focused v1 三 methods／八 cases 通過，涵蓋完整／分頁、回訪與 older page、
未保存修改／串流草稿／短位址、新 canonical metadata、真正原生改名與完整
SQL history。Related v1 的 310 methods／23 suites 全通過，保存 638 PNG 與
hashes，765 份來源相符。完整 v1 揭露舊人工工作取消清理可影響新核准，兩個
issues 後僅中止自己的測試，保留 1381 PNG／exit 130；未改來源的原 60 cases
定向重跑亦有 10 issues。現在同聊天的取消清理依序完成，新人工送出先等待
既有清理，UUID owner 防止舊工作釋放新 slot；原 60 cases 不變全通過。最後
focused v2 七 methods／兩 suites／136 cases、related v2 的 314 methods／24
suites 全通過，保存 638 PNG 與 hashes。最後完整 v2 串行 **2413 Swift Testing
methods／271 suites，另 135 XCTest** terminal exit 0、零失敗，兩個外部 live
methods 未啟用，保存 2361 PNG；三階段的 765 份來源完全相同。原生 Debug／
雙架構 Release build／verify 與獨立 ad-hoc Release package 均通過；三份
bundle 七語各 1822 keys／零缺漏。13 份固定 manifests 共 6254 筆來源／
render／bundle／歷程 SHA-256 entries 核對，見
[Root 訊息視窗驗收](Root-transcript-window-validation.md)。本批不宣稱所有
metadata／message window 已有 snapshot／交易隔離；整體 partial／48 分類不變。

## Reload／Retry 共用工作區執行流程（2026-10-15）

接續 `5b2fdfa`，已連線 Reload 直接 begin／perform，繞過 retry task，等待
配額恢復時另一個 Reload／Retry 能同時開始讀取。現在兩個入口共用 owned
task，待重載由同一 task 依序合併處理；既有 UUID／root／account fences 保留。
已連線且閒置的 Reload 等待完成，載入中／重試中的請求仍立即返回；失敗
保留 queued reload，刪除日誌修復後的 bootstrap 也交回 owner 處理，避免自等。

正式 red 四 cases／四 issues，原測試不變的 initial green 通過。最後 focused
兩 methods／14 cases 通過，涵蓋取消等待者、兩入口交錯、落盤後失敗／再試、
排隊請求保留及 bound／unbound bootstrap 恢復；完整 target／peer／intent／
charge 與零 reservations 核對。相關回歸 267 methods／21 suites 通過，保存
638 PNG 與 hashes；765 份來源逐份相符。完整 v1 唯一失敗為舊 routine fixture
在卡片入庫前就 stop；未改產品的原 44 cases 定向重跑通過。fixture 的 approval
階段現等待原 waiting card 入庫，原 terminal／history／profile 比對與 card-save
階段未放寬。Focused v2 六 methods／154 cases 通過；相關 v2 納入整個
routine suite，305 methods／22 suites 通過，保存 638 PNG 與 hashes，765 份
來源相符。完整 v2 僅舊配額刪除兩 methods 各一 issue；未改來源的原 12 cases
定向重跑通過。fixture 現等待刪除完成與 root connected，原 charge／完整
history／附件／零 reservations 比對保留；產品未再改。最後 focused v3
八 methods／三 suites／166 cases 通過；最後相關 v3 的 305 methods／22
suites 通過，保存 638 PNG 與 hashes。最後完整 v3 串行 **2410 Swift Testing
methods／271 suites，另 135 XCTest** terminal exit 0，零失敗；兩個外部 live
methods 未啟用，保存 2361 PNG；三階段的 765 份來源完全相同。原生 Debug／
雙架構 Release build／verify 與獨立 ad-hoc Release package 均通過；三份
bundle 七語各 1822 keys／零缺漏。17 份固定 manifests 共 10227 筆來源／
render／bundle／歷程 SHA-256 entries 核對，見
[工作區共用載入驗收](Root-reload-single-flight-validation.md)。
本批未宣稱整個初始 bootstrap 與所有 metadata／message window 的 snapshot／
交易隔離；整體 partial／48 分類不變。

## 舊工作區重試不能釋放新工作的標記（2026-10-15）

接續 `3b01fe7`，coordinator 在 invalidate／account generation 切換後開始新
重試，舊工作較晚返回仍無條件清掉目前 retryTask，導致第三次 Retry 同時
啟動。現在 completion 必須持有目前 task UUID 才能釋放；既有 succeed／fail
ticket 防護保留。兩 methods／八 cases 涵蓋直接 invalidate／account 切換、
舊成功／失敗、三世代的返回順序、queued reload、最新成功／失敗與後續正常
Retry。正式 red 四 cases／四 issues，原測試不變的 initial green 與最後
focused 全通過；相關回歸 265 methods／21 suites 全通過，保存 638 PNG
與 hashes；765 份來源逐份相符。最後完整串行 **2408 Swift Testing methods／
271 suites，另 135 XCTest** terminal exit 0，兩個外部 live methods 未啟用，
保存 2361 份 full PNG。原生 Debug／雙架構 Release build／verify 與獨立
ad-hoc Release package 均通過；三份 bundle 七語各 1822 keys／零缺漏，
來源／render／bundle hashes 與固定證據共 4187 entries 核對，見
[工作區重試歸屬驗收](Root-retry-ownership-validation.md)。
這批僅關閉 coordinator 的舊工作清除新 slot 競態，未宣稱所有 workspace
reload 有完整 snapshot／交易隔離；整體 partial／48 分類不變。

## 修復配額檔後恢復現有視窗（2026-10-15）

接續 `b590648`，真正 AppModel 重現 quota authority 初始化失敗後，即使原檔
已修復，明確盤點／重新載入仍無法恢復 writer。現在共用一次 recovery，在
發布 writer 前恢復原持久刪除防護、完整盤點並補入期間新增的退休 UUID；
失敗仍拒絕原生寫入。健康 writer 不替換，取消單一呼叫者不取消共享恢復；
成功只清除此呼叫持有且未被替換的 quota 提示，不清除其他操作的新錯誤。

新增六 methods／27 cases。產品未改的正式 red 八 cases／34 issues，原測試
不變的 initial green 通過；擴充後 focused 六 methods／兩 suites 全通過。
涵蓋同模型真正 rename／agent create、bound／unbound 原刪除 Retry、共享／
獨有附件實體 bytes、同步／取消／late deletion、盤點落盤失敗再重試、canonical
超過 8 MiB、提示 ownership、peer 完整 history／charge 與零 reservations。
完整納入 21 個相關 suites，263 methods 全通過，保存 638 份既有 UI PNG
與 hashes；765 份來源逐份相符。最後完整串行 **2406 Swift Testing methods／
271 suites，另 135 XCTest** terminal exit 0，兩個外部 live methods 未啟用，
保存 2361 份 full PNG。原生 Debug／雙架構 Release build／verify 與獨立
ad-hoc Release package 均通過；三份 bundle 七語各 1822 keys／零缺漏，
來源／render／bundle hashes 與固定證據共 4194 entries 核對，詳細見
[現有視窗的配額恢復驗收](Quota-inplace-recovery-validation.md)。
這批不宣稱跨 store 原子交易、任意外部變更後替換健康 writer、實際 App
強制終止／斷電、最低 macOS 14 runtime、外部帳號、公證或完整真人 UI／
VoiceOver；整體 partial／48 分類不變。

## 配額 authority 不可用時拒絕原生 fallback（2026-10-15）

接續 `3f9ea49`，真正 AppModel 重現 ledger 初始化失敗後，rename／agent create
仍直接落盤，delete 略過 quota、刪掉 canonical／projection／意圖，reconcile
無聲返回。現在 nil writer 的保存／quotaWrite 拒絕 operation；delete 只持久
保存原意圖，保留 canonical／附件／projection 與 Retry。正常 writer 的原
退休與排隊防護不變，reconcile unavailable 使用原 banner／error 路徑。

新增五 methods／20 cases，正式 red 八 cases／28 issues，原測試不變的 initial
green 通過；focused 六 methods／三 suites 含舊 avatar fixture，全通過。壞
JSON／directory、foreign quota symlink、修復後的新模型、真正 8 MiB 上限、
bound／unbound deletion 與 shared／unique bytes、peer 完整 history／charge
與零 reservations 核對。舊 avatar fixture 在正常 authority 下先建立 owner，
原 image 拒絕比對未改；正常 rename 的等待亦涵蓋 quota commit 完成。

最後相關 v2 的 143 methods／21 suites 通過，含整個 local gallery helper。
完整 v1 唯一失敗為舊 gallery fixture 在 unavailable 後才建立 sender 的十個
cases；改於正常 quota 建立 sender／destination，再切換受測模型，原圖片／
正式發佈比對未改，原 80 cases 通過。最後完整串行 **2400 Swift Testing
methods／271 suites，另 135 XCTest** terminal exit 0，兩個外部 live methods
未啟用。原生 Debug／雙架構 Release build／verify 與獨立 ad-hoc Release
package 均通過；三份 bundle 七語各 1822 keys／零缺漏、765 sources／2361
full PNG／三份 bundle hashes 與固定證據保存，見
[配額不可用驗收](Quota-unavailable-authority-validation.md)。
這批僅關閉上述 nil fallback；其他 store operations、啟動後外部變更 ledger、
nested operations、跨 repository／程序 ownership、最低 macOS 14 runtime、
外部帳號、公證及完整真人 UI／VoiceOver 等仍待，整體 partial／48 分類不變。

## 刪除意圖在重新開啟後的恢復（2026-10-15）

接續 `e22ee4d`，真正 AppModel 重現 SQL／quota／附件清理失敗後，重新建立
模型即失去原 Retry，未刪除 SQL row 再次顯示。schema 19 的獨立 pending 表
在 projection／SQL 刪除前保存原 UUID／title／binding；bootstrap／root retry
恢復退休防護與原側欄入口，直到 quota、附件 index／file transitions 及 completion
都成功才移除意圖。意圖入庫失敗不開始刪除；journal 不可信時停止開啟 workspace。
有效 recovery 保留原 pending authority；缺失 ledger 可重建仍存在 target 的 charge，
storage deletion 成功後禁止舊 inventory 再 seed。附件 replay 限已索引 pending blobs，
conditional quarantine completion 保護新 references／uploads 與 peer bytes。

新增 12 methods／57 cases；正式 red 六 cases／八 issues，原測試不變的 initial
green 通過。最後 focused 12 methods／三 suites、相關 128 methods／19 suites
通過，涵蓋原 context／peer 完整歷史、原 bytes、共享／未索引附件、late quota
error、SQLite migration／故障／recovery 及另一唯讀程序。七語明暗／224 與
260 寬的實際側欄保存 28 PNG、OCR 核對原標題，八張七語代表已目視。
原 quarantine recovery 兩輪失敗、Date fixture 精度修正與完整 v1 舊 schema
預期失敗／中止均保留。只更新兩處 supported schema 預期後，external／journal
八 methods 與 unread 28 methods 通過；產品／歷史／未讀比對未改。

最後完整串行 **2395 Swift Testing methods／271 suites，另 135 XCTest**
terminal exit 0，兩個外部 live methods 未啟用。原生 Debug／雙架構 Release
build／verify 與獨立 ad-hoc Release package 均通過；三份 bundle 的七語各
1822 keys／零缺漏、765 sources／2361 full PNG／三份 bundle hashes 與固定
證據保存，見 [刪除重啟恢復驗收](Conversation-deletion-restart-validation.md)。
額外 catalog checker 的空鍵／UTF-16 初版失敗與修正亦保留，未改產品或翻譯。
這批關閉上述跨重開意圖入口；不宣稱實際 App 強制終止／斷電或跨 store 原子交易。
未保存替代草稿跨重啟、其餘 metadata／message cache、nested operations、跨
repository ownership、quota fallback、最低 macOS 14 runtime、外部帳號、公證
及完整真人 UI／VoiceOver 等仍待，整體 partial／48 分類不變。

## 配額盤點與保存／刪除交錯（2026-10-14）

接續 `8551f27`，真正 writer／SQLite 重現舊盤點重新計入已刪除聊天、移除
active first-save reservation；真正 ledger JSON 亦重現 reconcile 在 rename 前
失敗後 memory／disk 不同。現在從掃描開始追蹤 writer revisions，在 ledger
transaction 內保留 active／期間已完成／retired identities 的 actual record 或
absence，其他 rows 正常採用 authoritative inventory。保存改讀 ledger actual
generation；AppModel 完整掃描位於 writer closure，canonical 讀取／編碼失敗
中止並報錯。rename 前恢復原 State，成功落盤後的錯誤保留已完成結果。

新增六 methods／14 cases：writer 原 red 四 cases／八 issues、storage 原 red
兩 cases／六 issues，同份原測試的 initial green 三 methods／六 cases 通過。
另六個掃描／已完成操作與兩個真正 AppModel 失敗情境，peer 完整 history／
replica、target charge／generation、後續 inventory／保存、memory／disk／
原 bytes 與零 reservations 核對。focused v2 六 methods／三 suites、相關
75 methods／11 suites 通過；測試編譯失敗另外留證，不混作產品 red。

完整串行回歸 **2383 Swift Testing methods／271 suites，另 135 XCTest**
terminal exit 0，兩個外部 live methods 未啟用。原生 Debug／雙架構 Release
build／verify、獨立 ad-hoc Release package 均通過；七語各 1822 keys／零缺漏、
765 sources／2333 full PNG／三份 bundle hashes 與固定證據保留，見
[配額盤點交錯驗收](Quota-reconciliation-overlap-validation.md)。
防護限同一 writer 與開始 revision 後的實際掃描；其他 ledger operations、
跨程序／repository ownership、nested operations、跨重啟 state、最低 macOS 14
runtime、外部帳號、公證及完整人工 UI／VoiceOver 等仍待，整體 partial／48 不變。

## 刪除中的聊天與 reload／分頁／搜尋（2026-10-14）

接續 `917188f`，真正 AppModel 重現刪除失敗的 SQLite row 在 root reload／
分頁及搜尋中再次出現、舊入口重新開啟它，以及最後聊天的未保存替代 metadata
被 reload 丟掉。現在以目前已退休 UUID 過濾首批／root retry／分頁／navigation
與三種搜尋結果及入口；保留最後聊天替代 UUID 到真正保存完成，再接受新
canonical metadata。pending SQL row／charge 仍計入 quota，直到真正刪除成功。

新增四 methods／16 cases：visible／hidden 與最後聊天、舊 route／search、
54 筆實際分頁、三種搜尋與共享真實 PNG。基線八個 red cases 共 28 issues，
測試不變的 initial green 通過；root 修正後另取 search red 六 cases／12 issues，
原 search source 不變的四 methods 全通過。peer 完整 history／共享附件 bytes、
正常 peer 開啟、替代保存後 canonical 更新與零 reservations 均核對。

相關 69 methods／11 suites 通過；完整串行回歸 **2377 Swift Testing methods／
271 suites，另 135 XCTest** terminal exit 0，兩個外部 live methods 未啟用。
原生 Debug／雙架構 Release build／verify、獨立 ad-hoc Release package 均通過。
七語各 1822 keys／零缺漏、765 sources／2333 full PNG／三份 bundle hashes
與固定證據保留，見 [刪除與重新載入驗收](Conversation-deletion-reload-validation.md)。
這批取代下節上述 reload／搜尋的缺口；跨重啟 queue、其餘生命週期、fallback、
最低 macOS 14 runtime、外部帳號、公證及完整人工 UI／VoiceOver 等仍待，
整體 partial／48 分類不變。

## 原生刪除的故障恢復入口（2026-10-14）

接續 `2559a12`，真正 AppModel 重現刪除失敗後原 binding 遺失、quota 已刪除卻
顯示舊 usage，以及重試成功後保留舊錯誤。現在保存原 ID／標題／binding 的
intent，失敗側欄保留 Retry，dismiss alert 後仍可操作；同 ID 一次一個 attempt，
retry 中停用按鈕。成功／失敗均更新真正 usage；只清除自己的 deletion error，
不因相同文字清掉另一份錯誤。原 writer 退休與晚到保存防護保留。

新增六 methods／41 cases：六個正式 red cases 共 10 issues，相同測試來源的
initial green 全通過；另七個 SQL／附件故障、重複 retry／同文 unrelated error／
兩份 deletion 情境，peer／原 history／replica、quarantine 實體移動、唯一最後
聊天替代 UUID 與零 reservations 核對。七語明暗／224 與 260 寬的實際側欄
28 cases／56 PNG 通過，OCR 確認原 title，八張七語代表畫面目視。

相關 60 methods／九 suites 通過；完整串行回歸 **2373 Swift Testing methods／
271 suites，另 135 XCTest** terminal exit 0，兩個外部 live methods 未啟用。
原生 Debug／Release build／verify、獨立 ad-hoc Release package 均通過，
七語各 1822 keys／零缺漏、765 sources／2333 full PNG／三份 bundle hashes
與固定證據保留，見 [原生刪除恢復驗收](Conversation-deletion-retry-validation.md)。
intent 限目前 AppModel；跨重啟 queue、其他 reload routes、fallback、最低
macOS 14 runtime、外部帳號、公證及完整人工 UI／VoiceOver 等仍待，整體 partial／48 不變。

## 配額刪除落盤故障與重試（2026-10-14）

接續 `fc4fa95`，真正 quota JSON 重現 remove 在 rename 前失敗時，記憶體提前
回收 charge／前進 generation、重試未更新磁碟的問題。現在 persist 失敗會恢復
原 State；成功落盤後回報錯誤則保留已刪除結果，重試不再寫檔或重建 target。

新增四 methods／12 cases：unique／CAS shared、generation guards、未完成
reservation、超額容量拒絕、completed receipt replay，以及真正 writer／SQLite
刪除的兩種落盤故障。正式 red 六個 fault cases／36 issues、兩個 stale 對照無
issue；相同測試來源的八 cases green 通過，後續全部新 cases 與 peer 完整 history／
replica、memory／disk charge／generation、fresh UUID 保存均核對。

相關 54 methods／九 suites 通過；完整串行回歸 **2367 Swift Testing methods／
271 suites，另 135 XCTest** terminal exit 0，兩個外部 live methods 未啟用。
原生 Debug／Release build／verify、獨立 ad-hoc Release package 均通過，
765 source files／2277 render PNG／三份 bundle hashes 與固定證據保留。
Debug 補充檢查誤用 Release runtime 要求的初版結果保留，正式 Debug verifier
一直通過；Release 八 slices／standalone 四 slices 的 runtime 旗標正常核對。
見 [配額刪除故障驗收](Quota-removal-failure-validation.md)。
AppModel 刪除 retry UX、fallback、其他 ledger operations 的故障語意、最低
macOS 14 runtime、外部帳號、公證及人工 UI／VoiceOver 等仍待，整體 partial／48 不變。

## 刪除回收配額與拒絕晚到保存（2026-10-14）

接續 `ba9f21e`，真正 AppModel 重現刪除後仍占配額、排隊 rename 把已刪除聊天
寫回 SQLite。AppQuotaWriter.retire 先拒絕原 UUID 的尚未開始保存，再等待 active
保存收尾，成功刪除後才回收 charge／cache 並更新 usage；刪除失敗保留 charge，
重試可回收。bound projection retirement／附件參考清理保留。

新增五 methods／12 cases：AppModel bound／unbound 與最後聊天四 cases，
reservation／commit 暫停兩 cases，writer active 成功／失敗、SQL 前／後刪除錯誤、
重複 retire／取消等待者六 cases。正式 red 六 cases／14 issues，測試不變的 green
全數通過，peer／其 quota、SQL／replica、generation／bytes 與零 reservations 核對。

相關 43 methods／七 suites 通過；修正後完整回歸 **2363 Swift Testing methods／
271 suites，另 135 XCTest** terminal exit 0，兩個外部 live methods 未啟用。
原生 Debug／Release build／verify、獨立 ad-hoc Release package 均通過，
765 source files／2277 render PNG／三份 bundle hashes 與固定證據保留，
見 [聊天刪除配額驗收](Conversation-quota-deletion-validation.md)。
沒有 push／launch／改真實資料，保留 file protection；fallback、最低 macOS 14
runtime、外部帳號、公證及人工 UI／VoiceOver 等邊界仍待，整體 partial／48 不變。

## 聊天盤點與保存的配額鍵值（2026-10-14）

接續本機提交 `0714325`，以真正 AppModel 重現聊天 UUID 大小寫分成兩筆配額。
盤點現在使用與原生保存相同的 UUID.uuidString；舊小寫紀錄由 authoritative
inventory 取代。新增一 method／四 cases，含字母兩 cases 修正前 red、純數字對照
沒有 issue，修正後全數通過；連續保存、再盤點、完整原輸入／完成回覆／approved
review、peer、SQLite／replica、byteCount／generation 與零 reservations 均核對。

相關 20 methods／三 suites 通過；修正後全專案明確 --no-parallel 回歸
**2358 Swift Testing methods／270 suites，另 135 XCTest** terminal exit 0，
兩個外部 live methods 未啟用。原生 Debug／Release build／verify 與獨立 ad-hoc
Release package 均通過，來源／2277 render PNG／bundle hashes 與固定證據清單保留。
詳見 [聊天配額鍵值驗收](Conversation-quota-identity-validation.md)。

修正前完整回歸的唯一 AVIF 像素 issue 及相同來源重跑結果均保留；修正後完整
回歸包含未改動的 AVIF 比較並通過，首次失敗原因尚未確定。
沒有 push／launch／改真實資料，保留 file protection；最低 macOS 14 runtime、
Developer ID／公證、外部帳號及人工 UI／VoiceOver 仍待，整體 partial／48 分類不變。

## 多份排隊保存與保存後故障（2026-10-14）

接續 `0b6c210`，產品 Sources 零差異。新增 writer 兩 methods／14 cases：三份等待者的首／中／尾取消 × predecessor 成功／SQL 後失敗六 cases，完整／分頁 × 保存前／SQL 後／quota commit 後／release 後錯誤八 cases。被取消的等待者在 predecessor 仍暫停時退出，其餘 FIFO、各執行一次；已落盤 reply／approved review 不因晚到錯誤消失，release 故障保留原錯誤，重開 ledger 確認 commit 後 generation 已前進，後續與 fresh bound saves 使用正確下一代。canonical／replica、完整原 history／human inputs／completed result／review／peer、完整 payload byteCount 與零 reservations 均核對。

首次完整 writer focused 九 methods／43 cases terminal exit 0，來源 hashes／staged diff check／固定證據均通過，見 [多份排隊與保存故障驗收](Quota-queue-failure-validation.md)。先提交這批測試／文件，再繼續當前版本的全專案串行回歸；沒有新 native／standalone build，未 push／launch／改真實資料，整體 partial／48 分類不變。

## 配額排隊後的原始保存檢查（2026-10-14）

接續 `c2b8f67`，產品 Sources 零差異。新增 writer 三 methods／24 cases，真正 quota reservation 暫停於 SQL 完成後、quota commit 前，讓同筆保存自然排隊；完整／分頁快照下的原 turn／account／binding／hidden ABA 十 cases 拒絕舊寫入，四個 unchanged／unrelated-chat 對照及全部 20 份新 dispatch 可保存，舊 lease 不因恢復原值或新 lease 而復活。六個呼叫前已取消的模型保存，雖進入 writer 的既有 cleanup admission，仍在原 commit guard 拒絕。另四個取消清理 cases 核對較新 input／unrelated review／human reaction、原完整完成紀錄與 peer；只清理自己的 unfinished run／review，保留較新 succeeded／denied 結果，binding 已改變或聊天已刪除時不寫入或重建。canonical／replica／unread state 與零 reservations 均核對。

首次 focused 與最後明確 --no-parallel 相關回歸皆 terminal exit 0；最後 **92 methods／六 suites** 全數通過，包含完整 writer／代理管理／啟動恢復、core commit guards／binding persistence／storage quota。保存 371 份原生管理 UI PNG、最後 source hashes／staged diff check／固定證據清單，見 [排隊保存期限驗收](Quota-queue-lifetime-validation.md)。本批為儲存串接測試，完整 AppModel Send／帳號切換 UI 的新矩陣仍待；沒有新 native／standalone build 或全專案無 filter 驗收，未 push／launch／改真實資料，整體 partial／48 分類不變。

## 第二次接手收訊與配額寫入排序（2026-10-14）

接續 `4a5b0b1`，新增兩個實際 App methods／64 cases，先經真正核准完成第一次設定，再由第二次 native Send 接手唯一 redrive，涵蓋既有／新建聊天、Stop／binding／hidden ABA／task cancellation／rename、工具前／等待核准／quota 等待、通知兩方向及四個真正 approved-card writer-lock cases。第一次完整輸入／成功 anchor／approved review、原 source／history 均保留；第二次與 fresh 核准獨立，沒有第三個 incoming run 或外送。首次 focused 128 cases 通過，但完整 incoming 抓到兩個 rename／quota cases 的第二次 assistant／tool activity 未完成，四個 issues 留證。獨立實際 quota writer 測試穩定重現同筆 reservationConflict，現在依 scope／key 排序預留到 commit／release，保留不同 records 並行、排隊取消與呼叫前已取消的 native terminal cleanup；唯一產品變更為 StartupCoordinator。新增 writer 四 methods／五 cases，前次成功／失敗接續、canonical／replica 完整保存、取消清理及零 reservations 均通過。

最後明確 --no-parallel 完整相關回歸 terminal exit 0，**258 methods／16 suites** 全數通過；中間並行逾時／pixel 失敗、主動中止、Swift 型別推斷、日期 fixture 與取消清理紅燈日誌均保留，不混作成功。最後 source 的 native arm64 Debug／獨立 verify、全新 standalone Debug／內建 verify、七語各 1,821 keys／0 missing、source hashes／staged diff check 通過；保留各輪 72／418／405／443 份 PNG 與最後四份 gallery PNG hashes，見 [第二次接手與配額排序驗收](Settings-second-priority-approval-validation.md)。未重跑全專案無 filter suite，未 push／launch／改真實資料，整體 partial／48 分類不變。

## 使用者接手收訊回合的設定核准（2026-10-14）

接續 `d2316e7`，新增兩個實際 App methods／64 cases：既有／新建聊天、Stop／binding／hidden ABA／task cancellation／rename、工具前／等待核准／quota 等待、通知兩方向及四個真正 approved-card SQLite writer-lock cases。工具前 queued／streaming fixture 修正後，原產品仍有 32 cases／36 issues，重現已接受核准遺失與舊卡片 timestamp 在 fresh turn 改寫；舊設定已有拒絕，新輸入與 redrive 次數也正確。現在 review 第一次 await 前保留原 context run 的 human-turn reference，成功 claim 後保留 exact approved card，沿用既有 repository 清理及精確 lifecycle／updatedAt 同步。64 cases 修正後全數通過，原人類輸入／incoming source／完整 anchors／review／peer／unrelated、fresh approval、取消不 redrive、對照只一次 local redrive、零外送與 quota reservations 均核對。

首輪相關回歸跨越夜間睡眠，出現 protected agents.json 讀取拒絕與等待逾時，保留失敗／Sleep-Wake 日誌；不改 file protection，同 source 重跑，僅在測試命令期間暫時防止閒置睡眠／螢幕關閉。v2 其餘 186 methods／九 suites 通過，唯一既有 workflow 案缺卡，其 fixture 在 Stop 前未確認 SQL 保存；補上 canonical card existence 等待，維持所有原嚴格結果，完整 workflow 15 methods／一 suite 重跑通過，合計 201 methods／十 suites。保留兩輪 392／443 份 render PNG 與 hashes；native arm64 Debug／獨立 verify、全新 standalone Debug／內建 verify、七語各 1,821 keys／0 missing、最終 source hashes／staged diff check 通過，見 [前景接手設定核准驗收](Settings-priority-approval-validation.md)。未重跑全專案無 filter suite，未 push／launch／改真實資料，整體 partial／48 分類不變。

## 收訊互動卡回覆後的設定核准（2026-10-13）

接續 `4f6b9e4`，新增兩個實際 App methods／78 cases，涵蓋問題回答／提供及略過憑證、Stop／binding／hidden ABA／rename、工具前／等待核准／quota 等待、通知兩方向及六個真正 approved-card SQLite writer-lock cases。原產品 42 cases／60 issues 重現已接受核准丟失、卡片 timestamp 與取消工具結果在 fresh turn 被重寫；舊設定已有拒絕。現在 review 於第一次 await 前保留原 context run 的 continuation，成功 claim 後保留原 exact approved card，沿用既有 repository 清理；只同步原 run 的 durable cancellation metadata／tool activities 與 exact terminal card lifecycle／updatedAt。78 cases 修正後全數通過，原 accepted reply／native card／完整 history／review／anchor、fresh approval、原 incoming run、唯一 fake credential writer 次數及零外送逐一核對。

首輪相關回歸唯一 existing native image OCR 的 zh-Hant／320／dark case 將 EXACT 辨識為 EXAT；保留失敗日誌，其餘 151 methods／九 suites 通過。同 source 完整收訊重跑 terminal exit 0，48 methods／一 suite 全數通過，合計 199 methods／十 suites；未放寬原比對。保存 72 張 native render PNG 與 hashes，原規格重跑圖肉眼核對文字完整；原次 bitmap 未保存，根因未確定。同一產品 source 的 native arm64 Debug／獨立 verify、全新 standalone Debug／內建 verify、七語各 1,821 keys／0 missing、source hashes／staged diff check 通過，見 [卡片回覆設定核准驗收](Settings-card-response-approval-validation.md)。未重跑全專案無 filter suite，未 push／launch／改真實資料，整體 partial／48 分類不變。

## 活動通知確認回合的設定核准（2026-10-13）

接續 `0721340`，產品程式未變。新增兩個實際 App methods／52 cases：恢復／繼續暫停、Stop／binding／hidden ABA／rename、工具前／等待核准／quota 等待、通知兩方向，另含四個真正 approved-card SQLite writer-lock cases。36 個撤銷矩陣與四個鎖定 cases 拒絕舊設定，12 個 rename 對照及全部 fresh human turns 成功；每份設定仍須自己的明示核准。原已接受活動選擇、prompt／system receipt、確認 anchor／完整 review timestamps、automation definitions／原 automations.json bytes、原 consent 及 unrelated history 全部保留，重點擊舊活動卡不再喚醒，新回合也不借用舊核准；零 quota reservations。

最後 related terminal exit 0，完整 routine／workflow、failure follow-up 與 background channel 共 68 methods／四 suites 通過；新 52 cases、source hashes／staged diff check 均通過，見 [活動確認設定核准驗收](Settings-activity-approval-validation.md)。新測試的 async autoclosure 編譯失敗日誌保留，改為先讀取 canonical result 再完整比較；產品相對基線 Sources 零差異。只有測試／文件，未作新 native／standalone build 或全專案無 filter suite，不借前批結果；未 push／launch／改真實資料，整體 partial／48 分類不變。

## 頻道失敗喚醒的完成核准紀錄（2026-10-13）

接續 `2a60ff8`，新增兩個實際 App methods／26 cases，涵蓋 Stop／binding ABA／確認失敗通知／rename、工具前／等待核准／quota 等待、通知兩方向及真正 approved-card SQLite writer lock。原產品已有正確設定與核准決定，但 14 cases 抓到下一個人類回合把暫存 UI 時間寫回，改動完整舊 review row。兩個背景取消收尾分支現在一起同步 exact canonical terminal card 的 lifecycle／updatedAt；原 account／binding／ID／payload 檢查保留。26 cases 修正後全數通過，逐一核對原 canonical human／terminal publication／anchor／完整 review、獨立 fresh human approval、唯一原 outbound／dead-letter delivery、不可 replay、重開持久資料與零 quota reservations。

最後 related terminal exit 0，共 195 methods／十 suites 通過，包括完整設定、routine／workflow、incoming、failure follow-up、background channel、core 與 channels 持久回歸。同一最後產品 source 的 native arm64 Debug／獨立 verify、全新 standalone Debug／內建 verify、七語各 1,821 keys／0 missing、source hashes／staged diff check 通過，見 [失敗喚醒核准紀錄驗收](Settings-failure-approval-validation.md)。原產品紅燈日誌完整保留；未重跑全專案無 filter suite，未 push／launch／改真實資料，整體 partial／48 分類不變。

## 頻道收訊的已核准設定卡保存競爭（2026-10-13）

接續 `f61045c`，48 個新 incoming settings cases 在 fixture 修正後抓到兩個真正 approved → cancelled 差異；真正 SQLite writer lock 的四個 cases 亦全數穩定重現。設定寫入已有拒絕，但已接受的同意紀錄尚未保存便被取消清理。現在 single-use claim 與原 review 檢查成功後，於下一次 await 前在原 execution 保留 exact approved card，原生收尾依原 durable owner／registered review IDs／card ID／payload 保存同意；不新增列或 grant，不改寫既有 terminal 決定、其他卡片或 history。新兩個 App methods／52 cases 加 core 一 method／15 cases，共 67 cases，涵蓋 Stop／connection／binding ABA、rename、existing／新對話、工具前／核准中／quota 等待、通知兩方向、固定 approved-card writer lock、fresh envelope、原輸入與完整 unrelated／peer 保存、SQL rollback。

收尾把卡片來源固定為註冊時的原始卡片；最後 related v2 terminal exit 0，共 178 methods／八 suites 通過，包括完整設定、routine／workflow、incoming、failure follow-up、background channel 與 core 回歸。同一最後產品 source 的 native arm64 Debug／獨立 verify、全新 standalone Debug／內建 verify、七語各 1,821 keys／0 missing、source hashes／staged diff check 通過，見 [頻道通知核准保存驗收](Settings-inbound-approval-validation.md)。fixture timeline 假設、真正卡片決定遺失及第一版修正的完整日誌均保留；未重跑全專案無 filter suite，未 push／launch／改真實資料，整體 partial／48 分類不變。

## Workflow 第二步核准與第一步完成紀錄（2026-10-13）

接續 `365d9d0`，產品程式未變。新增一 method／72 cases，涵蓋 manual／schedule、原代理／peer／delegated group、Stop／rename、工具前／核准中／quota 等待與通知兩方向。先經獨立原生核准完成第一步並真正保存回覆，再到第二步；核對第二步 assistant message ID 不同於 runtime run ID、第一步與自己的第二步核准共用原 runtime fence、轉交 child fence 獨立。36 個 Stop cases 拒絕舊寫入且只取消第二步 timeline；第一步完整成功回覆、timeline 與 approved review rows 在收尾及 fresh run 後都不變。36 個對照及全部 fresh runs 可保存，舊 ID 不影響新核准；原 consent、history、原 owner、canonical delegation、實際 origin 及零 reservations 均核對。首次 focused 72 cases 通過，最後 related v1 terminal exit 0，共 57 methods／三 suites（workflow／routine／background channel）通過，保留上一批完整 144 cases。原產品 Sources 零差異、source hashes／staged diff check 通過，見 [Workflow 第二步設定驗收](Settings-workflow-step-validation.md)。本批僅測試／文件，未作新 native／standalone build 或全專案無 filter suite；未 push／launch／改真實資料，整體 partial／48 分類不變。

## Workflow 四種入口的通知設定核准（2026-10-13）

接續 `ab86eef`，產品程式未變。新增兩 methods／144 cases，涵蓋 manual／event／schedule／replay、原代理／peer／delegated group、Stop／rename、工具前／等待核准／quota 等待與通知兩方向。全部使用實際 runner；重播先完成真正 seed run，再依既有一次規則重播，quota 使用真正 recipient reservation barrier。72 個 Stop cases 拒絕舊寫入，原 run／timeline cancelled；24 個未點選核准 cancelled 落盤，保留 approved delegation／設定卡與成功送達。72 個對照及全部 fresh runs 可保存，舊 ID 不影響新核准；完整原 owner／history、canonical delegation、實際 origin、原 consent 與零 reservations 均核對。初次 fixture 編譯的 async autoclosure 錯誤已修正並保留日誌；focused v2 的 144 cases 通過，最後 related v1 terminal exit 0，共 56 methods／三 suites（workflow／routine／background channel）通過。原產品 Sources 零差異、source hashes／staged diff check 通過，見 [Workflow 通知設定驗收](Settings-workflow-approval-validation.md)。本批僅測試／文件，未作新 native／standalone build 或全專案無 filter suite；未 push／launch／改真實資料，整體 partial／48 分類不變。

## 背景通知核准卡的 SQLite 保存競爭（2026-10-13）

接續 `fddeff0`，產品程式未變。補入 manual／schedule × 原代理／peer／delegated group × Stop／rename × 通知兩方向共 24 cases，在 native pending publication 同步取得真正 SQLite writer lock，確認 waiting 卡片已顯示且尚未落盤後停止或改名。12 個 Stop cases 拒絕舊設定，取消 UI 卡片與原 timeline，尚未發表的卡片可保持缺席；保留 approved delegation 與成功送達。12 個對照及全部 fresh runs 可保存，舊 ID 點擊不影響新核准；history、完整原 owner、canonical delegation、原 consent 及零 reservations 均核對。首次 focused terminal exit 0，最後 related v1 terminal exit 0，共 93 methods／兩 suites 通過，產品 source hashes 與 staged diff check 通過，見 [核准卡保存競爭驗收](Settings-card-write-validation.md)。本批僅測試／文件，未作新 native／standalone build 或全專案無 filter suite；未 push／launch／改真實資料，整體 partial／48 分類不變。

## 背景任務轉交的通知核准收尾（2026-10-13）

接續 `cfa9d1e`，真正 routine SendToAgent 的 peer／delegated group 設定使用獨立 child run ID，Stop 雖拒絕舊寫入，未點選核准仍可留 waiting。現在 settings proposal 在首次 await 前保留原 background execution reference，註冊與保存核對原 lease／同一 execution，只把真正屬於原任務的 child review ID 加入既有精確清理。新增 manual／schedule × peer／group × Stop／rename × 工具前／核准中／quota 等待 × 通知兩方向共 48 cases，核對 fresh run、延遲舊點擊、兩份 canonical delegation、完整原 owner／history、零 reservations，保留已核准轉交及成功送達結果。原產品最後 red 48 cases 僅八個 waiting 卡片缺陷；修正後 related v1 terminal exit 0，共 120 methods／六 suites 通過。同一產品 source 的 native arm64 Debug／獨立 verify、全新 standalone Debug／內建 verify、七語各 1,821 keys／0 missing、source hashes／staged diff check 通過，見 [背景子回合通知核准驗收](Settings-child-approval-validation.md)。紅燈與成功送達 fixture 修正均保留；未重跑全專案無 filter suite，未 push／launch／改真實資料，整體 partial／48 分類不變。

## 背景任務停止後的原生核准卡收尾（2026-10-13）

接續 `956c804`，新 routine Stop／enabled／definition ABA 測試確認設定寫入已拒絕，但取消後的原生核准與執行卡可仍留 waiting／running。兩秒 durable polling 原產品仍八個核准卡缺陷，core 亦重現 timeline 未取消。現在 background execution 記錄原 origin／run 實際註冊的 review IDs，撤銷後沿用原生 storage-only exact-ID 清理，保留原 owner、已保存回覆、approved 人類決定、其他卡片及 history；卡片 snapshot 即使 finalizing 也維持原 execution lease，修正最後回歸抓到的 late snapshot 覆寫。新增 44 個 App cases 與一個 published core case，共 45 cases，包含 fresh request、舊 consent 在 provider 前被拒絕後重新人工檢視、其他 routine 對照及 SQL rollback。最後 related v3 terminal exit 0，119 methods／六 suites 通過，包含完整 workflow／background channel 回歸。同一產品 source 的 native arm64 Debug／獨立 verify、全新 standalone Debug／內建 verify、七語各 1,821 keys／0 missing、source hashes／staged diff check 通過，見 [背景任務卡片收尾驗收](Settings-task-retirement-validation.md)。紅燈、proposal failed／task cancelled 的 fixture 修正及 late snapshot 失敗均保留；未重跑全專案無 filter suite，未 push／launch／改真實資料，整體 partial／48 分類不變。

## 背景任務與代理轉交的設定原始對話驗證（2026-10-13）

接續 `b6d90fc`，產品程式未變，新增兩 methods／60 cases 驗證原 lease 的共用接線：真正 native Send → peer／delegated group 36 cases，已人工保存 consent 的 routine manual／schedule 24 cases，皆涵蓋工具前／核准中／quota 等待、通知兩方向、ABA 與對照、fresh request 及延遲舊點擊。原 owner／私人指令、canonical 卡片／delegation、完整原人類與其他聊天 history、實際 run trigger／executor 結果及零 reservations 均核對。完整 related v1 的 60 個新 cases 通過，但既有 Honolulu fixture 因系統顯示 HAST 而非寫死的 HST 失敗；保留失敗日誌，改為精確檢查當地最後開啟及到期時間。最後 related v2 terminal exit 0，完整 AgentManagementAppIntegrationTests 57 methods＋RoutineDirectSessionTests 33 methods，共 90 methods／兩 suites 通過。source hashes／staged diff check 通過，見 [背景與轉交設定驗收](Settings-background-approval-validation.md)。本批僅測試／文件，不宣稱新 native／standalone／全專案驗收；未 push／launch／改真實資料，整體 partial／48 分類不變。

## 原生對話設定請求的原始綁定（2026-10-13）

接續 `d7869bf`，真正 native Send 重現原對話 account／agent binding ABA 讓舊 notification-only request 保存；工具呼叫前、核准等待與核准後 quota 等待皆受影響。現在 Send admission 捕捉原 origin lease，沿用至 review／最後同步保存，不重新取得；未點選失效核准自動取消，approved 保留人的同意紀錄，保存完成後的真實收據保留。新增兩 methods 及擴充兩 receipt methods，共新增 44 cases；解鎖後原產品紅燈 30 cases 中 12 個 ABA 共 48 issues、18 對照通過。最後 related v1 terminal exit 0，共 94 methods／六 suites 通過，fresh request、peer／rename／duplicate controls、atomic service guard 與保存後撤銷／quota 故障均核對。同一產品 source 的 native arm64 Debug／獨立 verify、全新 standalone Debug bundle／內建 verify、七語各 1,821 keys／0 missing、source hashes 與 diff check 通過，見 [原始對話綁定驗收](Settings-origin-approval-validation.md)。macOS 鎖定失敗另記為環境阻擋並保留 protection。本輪未重跑全專案無 filter suite，未 push／launch／改真實資料，整體 partial／48 分類不變。

## 單獨通知核准的自動收尾（2026-10-13）

接續 `94126ae`，單獨通知偏好 ABA 仍留下舊 pending，且不同同值 proposal 可混用 no-op 保存收據。現在每次請求保留暫存 proposalID，共用 settings review 的 exact reference／broker 收尾；通知核准不取得 sidebar lease，含 visibility 的原 binding 規則保留。新四個 App methods、一個 core method及原 SQLite method 的兩個新 cases，共新增 36 cases；同 run profile 核准、fresh request、canonical 卡片、通知保存後 quota 故障與 mailbox 原 routing 拒絕均核對。最後 related v2 terminal exit 0，共 92 methods／六 suites 通過，真正紅燈及 fixture 路由／Date 精度修正保留。同一產品 source 的增量 native arm64 Debug build／獨立 verify、全新 standalone Debug bundle／內建 verify、七語各 1,821 keys／0 missing、source hashes 與 diff check 通過，精確紀錄見 [單獨通知核准收尾驗收](Notification-approval-retirement-validation.md)。本輪未重跑全專案無 filter suite，未 push／launch／改真實資料，整體 partial／48 分類不變。

## 人工設定衝突的側欄核准收尾（2026-10-13）

接續 `232d5f3`，手動 visibility 保存與代理通知偏好 ABA 已被最終 CAS 拒絕，但舊核准仍可殘留。現在依原完整 settings change／snapshot revision 自動撤銷失效 review，保留通知值未變與其他代理更新的正案；同步保存收據保護自己的成功提交及保存後 quota 故障。新兩 methods／38 cases 涵蓋 group／direct／mailbox、兩方向、fresh approval 與原生 cancelled／approved 保存。最後 related v2 terminal exit 0，共 74 methods／五 suites 通過，先前新 fixture 的 quota 自我等待失敗與修正保留。同一產品 source 的增量 native arm64 Debug build／獨立 verify、全新 standalone Debug bundle／內建 verify、七語各 1,821 keys／0 missing、source hashes 與 diff check 通過，精確紀錄見 [人工設定衝突驗收](Sidebar-manual-review-retirement-validation.md)。本輪未重跑全專案無 filter suite，未 push／launch／改真實資料，整體 partial／48 分類不變。

## 失效側欄核准的自動收尾（2026-10-13）

接續 `931c073`，已失效 lease 不會保存設定，但舊 broker waiter／核准卡仍可殘留到逾時。現在 exact review ID／fence 自動取消該等待，原生卡片保存 cancelled，後到的註冊／waiting 保存亦重驗原 reference；同 origin／run 的其他核准保持獨立。新三 methods／21 cases 覆蓋 group／direct／mailbox、fresh approval、延遲舊點擊及真正 SQLite writer lock 下的原保存競爭。最後 related v3 terminal exit 0，共 72 methods／五 suites 通過；同一產品 source 的增量 native arm64 Debug build／獨立 verify、全新 standalone Debug bundle／內建 verify、七語各 1,821 keys／0 missing、source hashes 與 diff check 通過。紅燈與 fixture 修正均保留，見 [失效側欄核准收尾驗收](Sidebar-approval-retirement-validation.md)。本輪未重跑全專案無 filter suite，未 push／launch／改真實資料，整體 partial／48 分類不變。

## 側欄核准的記憶體變更撤銷（2026-10-13）

接續 `ea7d4bf`，實際 App group Send 的原產品紅燈確認等待核准與核准後 sidebar quota 等待皆會漏掉未落盤的 binding／legacy visibility／duplicate ABA：16 cases 共 96 issues，其餘 12 正案通過。現在載入的聊天 metadata 變更同步關閉原 review lease，分頁未載入／卸載仍依 durable repository binding 判定，改名與新訊息不撤銷。最後 related v2 terminal exit 0，共 65 methods／四 suites、新 32 cases 通過，完整 management、人工與資料庫 ABA 範圍保留。同一產品 source 的增量 arm64 native Debug build／獨立 verify、全新 standalone Debug bundle／內建 verify、七語各 1,821 keys／0 missing、source hashes 及 diff check 均通過。精確範圍及 fixture 補強見 [側欄設定核准驗收](Sidebar-settings-approval-validation.md)。本輪未重跑全專案無 filter suite，未 push／launch／改真實資料，整體 partial／48 分類不變。

## 手動側欄儲存等待期間的撤銷（2026-10-12）

接續 `8dde9d3`，實際 quota 預留暫停測試重現人工隱藏／還原等待時，AppModel binding 或 legacy hiddenAt 變更後還原仍會保存。現在原人工儲存 lifetime 同步撤銷並保護至最後保存，改名、新訊息、重複聊天逐一管理及已封存歷史還原保留。原產品 source 的 red v3 六個 ABA cases 共 12 issues，其餘十個 cases 通過；修正後 regression v1 terminal exit 0，共 64 methods／四 suites，含上批完整 related 範圍。同一產品 source 的增量 arm64 native Debug build／獨立 verify，以及全新 standalone Debug bundle／內建 verify、七語各 1,821 keys／0 missing 均通過。精確證據與先前 fixture 錯誤見 [手動側欄隱藏／還原驗收](Sidebar-manual-visibility-validation.md)。未重跑全專案無 filter suite，未 push／launch／改真實資料，整體 partial／48 分類不變。

## 側欄設定等待期間的綁定撤銷（2026-10-12）

基線 `624fe9e`；既有 `hidden_from_sidebar` App 入口在核准後才取 binding lease，會漏掉等待期間 binding／legacy hiddenAt／unique binding 改變後還原。新 actual App 紅燈八 cases 的六個 ABA cases 產生 36 issues，兩個 rename 正案通過；現在核准前捕捉原 lease 並保持至保存，拒絕／中斷／帳號／刪除及收尾同步清理。最後 regression v3 terminal exit 0：core 13 methods／兩 suites＋App 50／兩 suites，合計 63 methods／四 suites，包括 direct／mailbox 拒絕後 fresh approval 與重開保存、原完整 management suite。兩種同一產品 source 的隔離 Debug build／verify、七語各 1,821 keys／0 missing 通過；未重跑全專案無 filter suite，不借前一批 full green。README／協作矩陣修正已過時的「側欄設定未支援」說明；完整重現、測試準備錯誤及保留邊界見 [側欄設定核准驗收](Sidebar-settings-approval-validation.md)。未 push／launch／改真實資料，48 分類與整體 partial 不變。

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
| AUTO-03／Slack 名稱與自身反應 | relay 訂閱 channel 文字，後端回報 unresolved／bot membership；wire event 的 channelName／channelId 與 isSelf 由後端供應，cloud trigger 使用 onlyOwnerReactions | 本機入口接受明確 conversation ID 或 *，沒有可信的人類登入身分／名稱目錄，bySelf true 仍拒絕。`SlackChannelConnector.profile` 的 auth.test 回報配置 token 所屬 bot，不能冒充人類 owner。下一步須有帳號＋workspace 綁定的使用者授權／可信目錄及撤銷策略，不接受 webhook 自報 isSelf 或猜測名稱。 |
| AUTO-03／Teams 已登入使用者限制 | cloud trigger 傳 tenant／team／channel、literal／regex 及 blockUnauthenticatedTeamsUsers；reference matcher 在 platformMatched 邊界依賴後端驗證 | Filicon outgoing HMAC 僅證明傳輸，aadObjectId 不證明登入 Filicon。預設登入限制下事件仍 fail closed；模型／人工只能保存受限定義。須補可信 tenant＋application-user 綁定、登入驗證與撤銷／帳號切換，不能把簽章、AAD 字串或 payload authenticated=true 當作該權限。 |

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
