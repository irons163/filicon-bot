# 原生卡片與直接發布保存驗收（2026-10-16）

接續 `7f55f2d`。上批完整首輪曾有遠端附件保留失敗 case 出現三 issues：
附件實際存在，工具也回報成功。定向重跑與同來源完整重跑通過，當時尚未定位。
本批以受控交錯證明同一保存路徑存在繞過失敗的問題。

直接發布先將訊息放入 AppModel 的聊天，再進入 quota writer。原生卡片保存
直接擷取整份聊天並寫入 store。當發布停在 durable reservation、尚未執行
自己的聊天寫入時，另一張卡片能把該暫存訊息一起保存；發布遇到錯誤後，
又將這個 sibling save 誤認為自己的晚期提交，回報成功收據。

## 修正

AppModel 現在為每個聊天配置獨立 FIFO 保存權。一般聊天與卡片保存均在
取得保存權後才擷取 UI snapshot。直接遠端附件、圖庫、本機檔案與文字發布
在修改待保存訊息前取得相同保存權，持有至原提交／失敗回復路徑結束；檔案
與圖庫的 CAS 清理也在這個範圍內。內部保存沿用自己的 UUID，避免重入等待。

圖庫與檔案匯入仍可先執行，取得保存權後重新檢查原執行 scope、目的聊天與
回覆目標。保存權不替代帳號、binding、inference 等既有 lease。已取消的
terminal cleanup 仍可排隊保存，原 commit guard 決定能否寫入；不因等待
本身就丟棄清理。每次只釋放自己的 UUID，並將保存權交給下一個等待者。

卡片外部動作前的 running 保存完成後會釋放保存權；不跨 broker resolve
持有。之後的完成狀態保存重新排隊，避免與被喚醒的發布互相等待，也避免
先擷取的完整快照在稍後覆蓋新提交的發布。保留原晚期提交辨識、收據與
CAS 回復語意，沒有放寬原失敗斷言。

## 重現與測試歷程

正式 red 一 method／一 case／四 issues（0.291 秒），terminal exit 1。
真實 native approval 讓發布進入 reservation fault hook，另一張 notice
透過原生 dismiss 保存。自己的聊天寫入尚未開始，canonical 卻已出現遠端
附件，接著錯誤的工具成功與保存結果斷言失敗。765 份來源逐份核對，當時
產品來源與 parent 相同。

原重現測試不改的 initial green 全過（0.261 秒），terminal exit 0。
red／green 的 765 份來源只差 AppModel；之後產品來源未再改動。

擴充 fixture 的首次編譯失敗，原因為 expectNoDifference 的同步 autoclosure
中直接 await；改成先取得結果再比對。保留編譯 log／exit／來源，沒有列為
產品 red。

擴充後 focused v1 為 31 methods／六 suites，26.299 秒、兩 issues，只有
一個圖庫保留失敗 case 的兩張卡片仍為 waiting。先補 native card tasks 的
完成觀察：provider turn 的 running 結束不等於卡片保存完成；仍使用原十秒
期限及原 lifecycle 斷言。Targeted v1 仍有 13 issues（31.780 秒），不能以
等待邊界解釋。另加診斷的一輪有七 issues（22.015 秒），捕捉到 SQLite 10
load conversations I/O error 與 TranscriptHub 錯誤，畫面卡片也回復 waiting。

新增 fixture 在並行保存另一聊天時，才開啟第二個 ConversationStore；該
入口會執行 recovery，讀取也會 reconcile replicas。現於 fixture 寫入前
開啟 ConversationRepository，觀察階段只讀 canonical SQL，不再新增 live
repair／replica writer。原十秒期限、發布／收據／卡片／配額斷言均保留，
這些試跑與診斷來源也全部保留，沒有改產品或把這些錯誤算成已修復的產品
缺陷；跨 live store 的修復／副本交錯不屬於本批封閉範圍。

最後新增一 method／九 cases：遠端附件、遠端圖庫與本機檔案各驗證保留失敗、
提交後才報錯與正常成功。暫停期間兩張同聊天卡片排隊保存，另一聊天卡片
仍能保存。Canonical 在暫停期間無發布；失敗後無附件／成功收據，本機 CAS
零引用；成功與晚期提交各保留唯一訊息、地址與原 bytes／metadata。兩張
卡片最後均 durable retired，配額 reservations 為零。Targeted 全過
（2.451 秒），最後 focused 六 suites／31 methods 全過（25.928 秒），
terminal exits 均為 0、零 issues。

最後相關回歸四 runners／407 methods／34 suites 全過，terminal exit 0、
零 issues。App 為 356 methods／27 suites（441.240 秒），保存 694 PNG 與
hashes，涵蓋原生核准、優先人工回合、背景 direct、routine／workflow、
聊天分頁／刪除／配額與 UI renders。最後 targeted／focused／related 的
765 份來源完全相同。

最後完整串行 2436 Swift Testing methods／271 suites，另 135 XCTest，
terminal exit 0、零 issues。Swift Testing／XCTest 各 17 runners，兩個外部
live methods 未啟用。App 為 980 methods／108 suites（968.627 秒），保存
2361 PNG 與 hashes。原遠端發布 14 cases（0.900 秒）與新增九 cases
（2.504 秒）在同輪皆通過。最後 targeted／focused／related／full 的
765 份來源完全相同；完整測試期間未修改產品或測試。

## 原生建置、語系與固定證據

macOS 26.7／25G229、Xcode 27.0／27A266a、Swift 6.4。原生 Debug、雙架構
Release build／verify 與全新獨立 ad-hoc Release package 全部 terminal
exit 0；各建置前後逐份核對相同的 765 份來源。四個執行檔為 App、local
tool helper、update helper 與 local tool XPC service。

| Bundle | 架構 | 執行檔 slices | hardened runtime slices | regular files |
| --- | --- | ---: | ---: | ---: |
| 原生 Debug | arm64 | 4 | 0 | 126 |
| 原生 Release | arm64、x86_64 | 8 | 8 | 126 |
| 獨立 Release | arm64 | 4 | 4 | 124 |

所有 slices 的 minos 為 14.0，ad-hoc flags 與 deep／strict codesign 檢查
通過；這是 metadata 與簽章驗證，不代表 macOS 14 實機已執行。三份 bundle
各七語／1822 keys、零缺漏，21 組 decoded map 的 keys／values 與來源
完全相同。Debug／Release／獨立 package 的 warning lines 為 1／13／6，
建置無 errors，完整訊息保留於各 build／result logs。

本批證據前綴為 `.build/validation/publication-card-`，固定 history 保存
33 files，主 evidence 保存 42 files。八份直接 manifests 共 4271 筆
SHA-256 entries，涵蓋 765 份最後來源、相關回歸 694 PNG、完整 2361 PNG、
三份 bundle 與完整測試歷程。沒有 self hash 或以 glob 混入其他批次。
提交前逐筆核對成功，提交後再核對同一組 manifests；verify reports 不納入
自身 hash。

獨立產物為 `.build/validation/PublicationCardReleasePackageV1/Filicon.app`。

## 邊界

保存權只協調同一 AppModel 中的這些快照與直接發布入口，不是跨 process／
repository 的資料庫交易，也不宣稱所有 canonical projector 或 UI 變更都已
統一進入這個佇列。原不可讀 store 的 uncertain commit 路徑仍保留引用供
調和，沒有將不明結果當成成功。測試 reader 的 recovery／replica 交錯，
以及較早單次 workflow 等待逾時，沒有在本批宣稱整體定位或修復。

schema、配額協定、檔案保護與語系 catalog 未改。僅使用隔離 fixture，未
launch／終止／重啟使用者 App 或 Xcode、改真實帳號或聊天、push 或發版。
真人 UI／VoiceOver、macOS 14 實機 runtime、外部帳號與公證等仍待；整體
48 項維持 42 歷史 complete、五 partial、一不適用，不提升整體 partial。
