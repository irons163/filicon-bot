# 收訊互動卡回覆後的設定核准驗收（2026-10-13）

## 問題與修正

基線 `4f6b9e4`。實際 incoming native card 的問題回答、提供憑證與略過憑證，
會保存人類回覆後，以自己的 DirectChannelCardContinuation 啟動新的原 owner 回合。
原產品已拒絕撤銷後的設定寫入，但這條續接路徑還有三個收尾差異：

- 已接受的 settings review 尚未保存時，取消清理仍可能把原 durable running 卡片寫成 cancelled。
- UI 只同步 cancelled lifecycle，保留暫存 updatedAt；下一個合法回合保存聊天時又改動舊卡片。
- binding／hidden ABA 的等待核准案例，canonical 原 run 的工具結果為 Cancelled，
  UI 留下另一次 broker cancellation 的文字；下一回合把原終態工具紀錄改寫。

原產品 78 cases 中 42 cases、60 issues 重現這些差異。
其中六個真正 SQLite writer-lock cases 均穩定重現 approved 決定遺失；
原已接受卡片回覆、credential writer 次數、舊設定拒絕、fresh 設定成功、原 incoming run
與未外送的檢查皆通過，未修改新測試斷言或排除時間／工具結果欄位。

settings review 現在於第一次 await 前捕捉 context run ID 相符的原 continuation，
保持同一 reference 至核准／settings guard／撤銷收尾，不重新取得目前的回合。
single-use execution claim 與原 review／continuation 檢查成功後，於下一次 await 前，
把原註冊 native card 的 approved 決定保留在原 continuation。
取消時沿用既有 repository 的 exact accepted-card 清理入口，原 durable owner、
registered review IDs、card ID／payload 及既有 terminal／human rows 的規則不變。

原 account generation／binding 相符時，只同步該 assistant run ID 已保存的 cancelled
delivery metadata／tool activities，以及 exact terminal card 的 lifecycle／updatedAt。
沒有新增卡片、載入整份 canonical snapshot、重播 callback、恢復 execution lease、
放寬設定的最後保存條件或新增外送許可；沒有資料庫 schema／repository 修改。

## 新測試範圍

新增兩個實際 App methods／**78 cases**。
一般矩陣 72 cases：問題回答／提供憑證／略過憑證 × Stop／binding ABA／hidden ABA／rename 對照 ×
工具前／等待明示核准／核准後 quota 等待 × 通知開／關。
另六個 cases 為三種回覆 × 通知兩方向，在核准已接受但卡片保存尚未完成時，
以真正 SQLite writer lock 固定時序再 Stop。

fixture 使用既有 canonical own chat、真正 incoming feed／ChannelService admission／native runner，
先以真正 SendMessage 產生問題或憑證卡。之後經 native question／secret-card callback
保存精確 resolved card 與人類 response，再讓獨立 provider 提出 notification-only 設定。
沿用只計次的 AppInboundSecretWriter，提交值只存在隔離測試記憶體，沒有真實 Keychain 寫入。

- 54 個撤銷矩陣與六個 writer-lock cases 拒絕舊設定；18 個 rename 對照保存成功。
  一般 auto-review 雖開啟且 update_state 在 allow rule 內，每次設定仍須自己的明示核准。
  工具前 gate 故意忽略取消並仍呼叫真正 executor；quota barrier 暫停真正 owner agent record 預留。
- 核對 original incoming run／source message origin、原 owner／binding、resolved card／精確回覆文字，
  續接 assistant run ID 不同於 original incoming run／人類 response ID；原 settings fence 使用續接 run ID。
  問題回答 succeeded、憑證 provided／cancelled，draft 清空；writer 只在提供憑證時呼叫一次。
- 未接受的舊 pending 自動消失並 cancelled 落盤，quota 時已接受的核准保留 approved。
  續接 run 嚴格 cancelled／succeeded，原本沒有 workflow timeline；原卡片／人類回覆不回滾。
- 重點擊已回答問題不再次啟動 inference；已 resolved secret card 不可重新開啟。
  接著用真正 native Send 建立另外的新的人類回合，取得新 run／review ID；
  延遲舊 review 點擊不消耗新 pending，全部 78 案的新明示核准均可保存設定。
- 原全部 canonical rows（含 resolved native card／incoming source／original run／人類 history）
  與已接受 response、完整續接 anchor、完整舊 review row，在 fresh turn 後逐一相等，
  包含 timestamps 與 tool activities。新輸入恰好一份，新核准 approved；私人草稿不公開保存。
- 憑證測試值不進入任何 inference 或序列化聊天；owner 私人指令、完整 peer profile、
  unrelated conversation／group、binding 保留。sidebar visibility／agent delegation／running groups 為空，
  真正 connector sends／outgoing queue 均為空，quota reservations 為零。
  原 incoming run 完整不變，ChannelService 重開後按同一毫秒 codec 相符。
- writer-lock cases 同步觀察 exact UI approved publication，取得真正 `BEGIN IMMEDIATE`，
  核對同一 transaction 的 durable card 仍為 running、真正 quota reservation 已等待才 Stop，
  再 rollback 空 transaction。沿用兩秒 SQLite busy timeout／十秒 quota timeout，
  沒有額外 writer、合成工具成功結果、授權收據或 native card。

## 證據

忽略的 `.build/validation/` 保留完整日誌與 source snapshots：

- `settings-card-response-baseline-source.sha256` 固定五個原產品 source，
  `settings-card-response-baseline-commit-verified.log` 與 Git `4f6b9e4` 比對相符。
- `settings-card-response-focused-v1-product-verified.log`、`settings-card-response-focused-v1-source.sha256`
  與 `settings-card-response-focused-v1.log`：原產品相符，建置 22.97 秒，terminal exit 1。
  72-case matrix 10.553 秒，36 cases／48 issues；六個 writer-lock cases 13.640 秒，六 cases／12 issues。
  合計兩 methods／78 cases（24.194 秒）中 42 cases／60 issues 失敗，其餘 36 cases 通過。
  36 個矩陣卡片時間差異、12 個矩陣工具結果差異；六個固定鎖定 cases 各有決定遺失及 fresh row 差異。
- `settings-card-response-fixed-v1-source.sha256` 與 `settings-card-response-fixed-v1.log`：
  修正後建置 35.26 秒，terminal exit 0；兩 methods／78 cases（25.580 秒）全數通過。
  72-case matrix 11.916 秒，六個 writer-lock cases 13.663 秒。
- `settings-card-response-final-source.sha256` 固定五個產品 source、新測試及兩個既有 barrier／lock helpers；
  `settings-card-response-pre-regression-source-verified.log` 核對最後 source。
- `settings-card-response-regression-v1.log`：建置 0.90 秒，terminal exit 1。
  core 12 methods／兩 suites（0.384 秒）、channels 十 methods／一 suite（0.283 秒）通過；
  App 177 methods／七 suites（336.702 秒）只有既有 incoming image native OCR 的一個 case 失敗。
  zh-Hant／320／dark 的辨識輸出為 EXAT_CURRENT_IMAGE_PEER_TASK，缺少預期 EXACT 的 C；
  圖片像素／檔名檢查通過，該 method 的其他 27 cases 通過。
  首輪未啟用 render output，沒有原失敗 bitmap 可作肉眼確認；保留辨識文字與失敗日誌，
  不將它當成設定／核准回歸成功。新 78 cases 全數通過，矩陣 10.577 秒、writer-lock cases 13.571 秒。
  其餘九個 suites／151 methods 全數通過；完整失敗的 ChannelInboundAppTests 另作同 source 重跑。
- `settings-card-response-native-v1.log`：同一產品 source、隔離 SidebarReviewNativeV1 DerivedData，
  native arm64 Debug build terminal exit 0／BUILD SUCCEEDED；
  `settings-card-response-native-verify-v1.log` 的獨立 `--xcode-debug` verify terminal exit 0。
  既有 AppIntents dependency warning、ad-hoc signing 與 resource-signing script notes 保留。
- `settings-card-response-pre-inbound-retry-source-verified.log` 與
  `settings-card-response-inbound-regression-v2.log`：source 完全相同，未修改 OCR／容錯或排除 C。
  完整 ChannelInboundAppTests 建置 1.41 秒，terminal exit 0；48 methods／一 suite（125.724 秒）全數通過。
  新 72-case matrix 11.203 秒、六個 writer-lock cases 13.717 秒。
  原失敗的 image-review method 全部 28 cases（13.389 秒）亦通過。
  首輪其餘 151 methods／九 suites，加上同 source 重跑的完整 48 methods／一 suite，
  合計 **199 methods／十 suites** 通過；不宣稱首輪單一命令全綠。
- v2 啟用既有 render output 至全新 SettingsCardResponseImageReviewV1，保存 72 張
  PNG／GIF／WebP 原生 preview 渲染 PNG。`settings-card-response-image-review.sha256`
  固定所有 72 份圖檔；`settings-card-response-image-review-visual-check.log` 記錄
  zh-Hant／320／dark 的 1280 × 2484 重跑圖肉眼核對，EXACT_CURRENT_IMAGE_PEER_TASK
  跨兩行完整可見，原圖片、review body 與兩個決策按鈕完整。推測首輪為一次 OCR 差異，
  但沒有原失敗 bitmap，無法確定根因；重跑圖不能取代原次失敗證據。
- `settings-card-response-pre-package-source-verified.log` 與 `settings-card-response-package-v1.log`：
  同一最後 source、事先不存在的 SettingsCardResponsePackageV1/Filicon.app，
  standalone Debug build／封裝／內建 verify terminal exit 0；七語各 1,821 keys／0 missing。
  四個 executables、app／XPC entitlements、deep strict signature、
  KaTeX 0.16.45／20 fonts／MIT、Mermaid 11.16.0／72 notices／MIT 通過。

最後 source hashes 與 staged diff check 通過，保留於 `settings-card-response-final-source-verified.log`
與 `settings-card-response-final-diff-check.log`；固定 20 份日誌／hash files 清單保存於
`settings-card-response-evidence.sha256` 並逐一驗證，另核對全部 72 份渲染圖 hashes。
原產品與回歸失敗證據不覆寫。

## 邊界

本批新矩陣只涵蓋既有聊天、三種 incoming native card 回覆、原 owner notification-only proposals。
未新增自動建立聊天、card-response delegation、connection／account／persona／model ABA、
卡片分頁卸載、第一份 waiting-card writer lock、其他設定或保存完成後故障的獨立矩陣。
未重跑全專案無 filter suite，不借先前 full green；離線 connector 不代表真實外部帳號、
Slack／Discord 傳輸或 webhook 認證完成驗收。
未 push、launch、重啟使用者 App／Xcode 或改真實資料，保留 file protection。
整體 partial／48 分類不變，Release／公證、外部帳號與最低 macOS 14 仍待。
