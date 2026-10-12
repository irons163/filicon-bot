# 手動側欄隱藏／還原驗收（2026-10-12）

## 問題與修正

基線 `8dde9d3` 已修正模型設定核准期間的 repository binding lease，
但人工 `saveBoundConversationVisibility` 只在 quota hop 前比對聊天綁定。
等待配額時若 AppModel 的帳號／代理 binding 或 legacy `hiddenAt` 改變後還原，
原 `AgentSettingsChangeLifetime` 沒有撤銷，舊操作仍能保存。

現在實際 `conversations` 的同步變更觀察會關閉該聊天的人工儲存 lifetime，
涵蓋 binding／legacy visibility 變更與移除，還原原值不會復活。
既有 lifetime lock 持續包住 AgentService 最後同步保存；操作收尾亦關閉 lifetime。
改名、新訊息及另一個相同 binding 的聊天不會撤銷人工操作。
人工操作指定 exact chat ID，保留重複歷史逐一管理與已封存代理歷史的還原；
模型入口仍要求唯一 binding，沒有放寬原模型核准。

## 重現與相關回歸

離線 App fixture 使用隔離暫存資料。測試讀取真正 quota ledger，
只暫停指定 `workflow/sidebar-local-<chatID>` 的 `afterReservationPersist`，
位置在原生配額預留落盤後、實際 AgentService 保存前。
在主 actor 修改實際 published AppModel 狀態，ABA 在同一回合改變並還原，
不靠獨立 repository writer 或猜測保存時間。

新一個 method／16 cases 涵蓋隱藏與還原兩方向的：
帳號 binding ABA、代理 binding ABA、legacy hiddenAt ABA、改名、
已有重複 binding、新訊息、取消與刪除。
完整比較人工操作前後的 canonical 聊天、記憶體 profiles、
重開 agents store 的完整 profiles 與可見性，確認私人指令、通知及時間不受影響。
改名／新訊息正案只改 AppModel 狀態，人工可見性保存不順帶寫入聊天；
canonical 值仍須完整不變。刪除正案確認聊天消失，重複聊天另比對完整原值。
每個 case 檢查零剩餘 quota reservations；撤銷後的新人工操作可再次成功。
原手動搜尋／重開、磁碟失敗、外帳號與已封存還原測試仍保留。

證據在忽略的 `.build/validation/`，先前失敗日誌保留：

- `sidebar-manual-red-v1.log`：新 fixture 把 async task value 直接傳入同步
  `expectNoDifference` autoclosure，編譯失敗；改為先等待結果再斷言。
- `sidebar-manual-red-v2.log`：原產品 source；六個 ABA cases 有 12 個產品 issues，
  另有 10 個 fixture 的日期 codec 往返比對 issues。
  改為先讀取同一持久 codec 的完整原 profiles 再作前後完整比對，未改產品或縮減欄位。
- `sidebar-manual-red-v3.log`：原產品 source hash 相符，重建 6.42 秒、terminal exit 1；
  六個 ABA cases 共 12 issues，其餘十個正案／既有撤銷 cases 通過。
- `sidebar-manual-regression-v1.log`：修正後重建 25.87 秒、terminal exit 0；
  core 13 methods／兩 suites 與 App 51 methods／兩 suites（18.747 秒），
  合計 **64 methods／四 suites** 通過。包含完整 management suite、
  上批核准 ABA 與 direct／mailbox fresh approval，以及全部 bound conversation creation 測試。

## 建置與邊界

最後 source hashes 在 `sidebar-manual-final-source.sha256`。

- `sidebar-manual-native-v1.log`：重用隔離的 `SidebarReviewNativeV1` DerivedData
  進行最後 source 的增量 arm64 native Debug build，terminal exit 0／BUILD SUCCEEDED。
  `sidebar-manual-native-verify-v1.log` 的獨立 `--xcode-debug` verify terminal exit 0。
- `sidebar-manual-package-v1.log`：事先不存在的新
  `SidebarManualPackageV1/Filicon.app` standalone Debug bundle 建置／封裝／內建 verify
  terminal exit 0；七語各 1,821 keys、0 missing。
  四個 executables、app／XPC entitlements、deep strict signature、
  KaTeX 0.16.45／20 fonts／MIT 與 Mermaid 11.16.0／MIT／72 component notices 通過。

兩種建置使用相同產品 source，最後 hashes 與 diff check 通過。
native 的既有 AppIntents dependency warning 及 ad-hoc signing notes 保留。

本批沒有重跑全專案無 filter suite；不把前批全套結果套用為本批 full green。
這是 AppModel 人工操作的同步撤銷，不是獨立 writer／跨程序 CAS。
沒有新增 UI 文案、schema 或功能分類，也沒有新的人工 UI／VoiceOver 驗收。
整體 partial、48 分類、外部服務／最低 macOS 14／Release／公證邊界保持不變。
未 push、launch、重啟使用者 App／Xcode 或改真實帳號資料。
