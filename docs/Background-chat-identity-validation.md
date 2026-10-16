# 背景 admission 聊天身分驗收（2026-10-16）

接續 `a085a42`。等待同聊天舊取消清理時，agent 的私人身分 lease 已保留，但
已載入聊天的綁定或 reasoning 改動再還原，最終 binding digest 仍能通過，
舊 workflow 仍可進入推論與修改設定。本批補聊天端 metadata 的生命週期。

每次 workflow／routine admission 以獨立 UUID 登記聊天 ID、binding、provider、
model、reasoning 與 legacy hiddenAt 的原值，並取得 scope lease。conversations
發布同 ID 的不相符身分時，同步撤銷該票證；原值還原亦不能恢復舊 lease。
Workflow 在後續 library actor hop 前登記，兩入口都在清理等待後重驗，並將
票證加入實際 execution lease。每次退場只移除自己的 UUID，避免舊工作清掉
另一個等待者。

Account／私人身分 lease 保持原角色，聊天票證只補入 execution lease；原
精確 canonical 退休路徑仍使用既有帳號／私人身分防護，不改成保存舊 UI
整份 snapshot。Metadata 分頁暫缺不能證明 durable owner 已變，缺少該列時
不直接撤銷；刪除沿用原退休 UUID 與執行前驗證。標題、updatedAt、訊息及
其他聊天不屬於這個身分比對。

## 重現與定向驗證

正式 red 一 method／四參數 cases／16 issues（0.998 秒），terminal exit 1。
以真正 LocalToolRuntime／具 receipts 驗證的 LocalToolProcessHost，把舊清理
暫停在 local helper cancel 完成、coordinator cancel 之前。手動／排程的新
workflow 已進入等待，再讓 loaded binding 離開並還原，或透過原生
setReasoningEffort 選 high 再還原。Reasoning capability 與中間 high 值均比對，
不是無效設定造成的假陽性；最終 binding 身分仍匹配，舊工作卻繼續推論並
完成通知設定修改。765 份來源逐份核對，當時產品未改。

原四 cases 不改的 initial green 全過（0.816 秒），terminal exit 0、765
份來源核對；沒有放寬等待或原訊息／profile／run 比對。

擴充為三 methods／32 參數 cases，包含 workflow／routine 的手動／排程：

- 二十 cases 分別改動並還原 loaded binding、provider、model、reasoning 或
  legacy hiddenAt；舊工作取消，無新推論／核准與設定效果，不降級為 text-only。
  Reasoning 使用原生設定入口，其他身分欄位以受控 loaded metadata burst 驗證。
- 十二 controls 分別原生改名、同一 MainActor burst 暫時移出再還原 metadata
  列，以及其他聊天身分改動還原。原工作仍能取得自己的人工核准並成功。
  改名等待 canonical 與 quota 完成，原完整訊息及 peers 比對保留。

Focused v1 跑完整個 workflow suite，28 methods／一 suite，只有一個原生
reasoning case 在末尾看見 reservationCount 1（64.382 秒），terminal exit 1；
完整 log／來源／結果保留。兩次 setReasoningEffort 會各自排入非同步保存，
fixture 原本尚未等兩個保存完成便檢查配額及移除暫存目錄。現於原生操作後
先等該記錄 generation 增加兩代、canonical reasoning 已還原且 reservations
為零，再釋放舊清理；原等待期限、取消／歷史／profile 與最終零 reservations
斷言保留，產品程式未再修改。

Focused v2 的四個 reasoning cases 另因 fixture 重用建立時的唯讀 ledger
快照，無法觀察後續 generation 而逾時，共八 issues（103.934 秒），log／
來源／結果亦保留。輪詢現每次重新讀取磁碟快照；session 恢復後的配額比對
也改讀完成後的新快照。原條件與期限不變，沒有將此 fixture 問題當成產品 red。

修正 fixture 後 targeted 三 methods／32 cases 全通過（6.623 秒），terminal
exit 0；最後 focused v3 整個 WorkflowDirectSessionTests 的 28 methods／一
suite 全通過（66.566 秒），terminal exit 0、零 issues。兩輪均逐份核對
765 份來源；產品自 initial green 後未改。

最後相關回歸沿用 root／分頁／導覽、quota／刪除、routine／workflow、背景
工作、圖庫與核准範圍，351 methods／25 suites、四 runners 全通過，terminal
exit 0、零 issues；App 300 methods／18 suites（362.551 秒），保存 638 PNG
與 hashes。Targeted／focused／related 的 765 份來源完全相同。

完整 v1 跑完全部 runners，terminal exit 1；只有既有 GroupFilePublicationAppTests
的 directMainPublishesReviewedRemote 中 direct-message-reserve／非 gallery
一 case 出現三 issues，附件實際已保存、工具回報成功，與該 fault case 的
預期不符。App 979 methods／108 suites（773.690 秒），保存 2361 PNG 與
hashes；其餘 runners 通過，135 XCTest 零失敗，兩個 live methods 未啟用。
該遠端發布測試原文未改的 14 cases 定向重跑全過（0.829 秒）。本批尚未定位
此交錯的確切原因，不將重跑通過當成已修復，也沒有放寬原發布／收據斷言。

最後完整 v2 串行 2435 Swift Testing methods／271 suites，另 135 XCTest，
terminal exit 0、零 issues；Swift Testing 與 XCTest 各 17 runners，兩個
外部 live methods 未啟用。App 979 methods／108 suites（769.627 秒），保存
2361 PNG 與 hashes。原遠端發布 14 cases 與新增 32 cases 在這輪皆通過；
首輪遠端發布交錯仍列為未定位。Targeted／focused／related／full v1／full v2
的 765 份來源完全相同，完整 v2 未再改來源。

## 建置、語系與固定證據

macOS 26.7／25G229、Xcode 27.0／27A266a、Swift 6.4。原生 Debug、雙架構
Release build／verify，以及全新獨立 ad-hoc Release package 全部 terminal
exit 0，建置前後的 765 份來源核對一致。四個執行檔為 App、local tool helper、
update helper 與 local tool XPC service：

| Bundle | 架構 | 執行檔 slices | hardened runtime slices | regular files |
| --- | --- | ---: | ---: | ---: |
| 原生 Debug | arm64 | 4 | 0 | 126 |
| 原生 Release | arm64、x86_64 | 8 | 8 | 126 |
| 獨立 Release | arm64 | 4 | 4 | 124 |

全部 slices 的 minos 為 14.0，ad-hoc flags 與 deep／strict codesign 檢查通過；
這是 metadata 與簽章驗證，不代表已在 macOS 14 實機執行。三份 bundle 的
七語 catalog 各 1822 keys、零缺漏，逐份解碼 map 與來源完全相同。
Debug／Release／獨立 package 的 warning lines 分別為 1／13／6，建置無
errors；完整訊息保存於 result／build logs。

本批證據前綴為 `.build/validation/background-chat-identity-`。固定 manifest
保存定向歷程 31 files、兩輪完整驗收 12 files，以及主 evidence 的 33 files；
沒有 self hash 或以 glob 混入其他批次。10 份直接 manifests 共 6577 筆
SHA-256 entries 逐筆核對，涵蓋最後來源、related 的 638 PNG、兩輪 full
各 2361 PNG、三份 bundle 與固定歷程。提交前核對完成，提交後再核對同一份
manifest；reports 不納入自身 hash。

獨立產物為 `.build/validation/BackgroundChatIdentityReleasePackageV1/Filicon.app`。

## 邊界

本批補已載入聊天 metadata 的程序內身分票證，不宣稱 canonical owner 曾
改動但從未發布到此 AppModel 的情況、所有排隊入口或跨 repository／process
交易已完整封閉。Metadata 暫缺 control 不代表持續缺列時可略過原執行前
驗證，也沒有新增 durable binding 授權。schema、配額協定、檔案保護及七語
catalog 未改。真人 UI／VoiceOver、最低 macOS 14 runtime、外部帳號與公證等
仍待；上一批單次 workflow 等待逾時的確切原因仍未宣稱定位。只用隔離
fixtures，未 launch／終止／重啟使用者 App 或 Xcode、改真實帳號或聊天、push
或發版；整體 partial／48 分類不變。
