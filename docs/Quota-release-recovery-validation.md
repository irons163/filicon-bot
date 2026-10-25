# 容量預留釋放失敗後的重試驗收

接續 `c14c9b1`，AppQuotaWriter 在 operation 失敗後採 best effort
釋放預留；release 若在持久化前失敗，ledger 仍保留該預留，但
writer 已遺失 token，下一次同筆 perform 會撞 reservationConflict。
Retire 也可能刪除 committed charge 後留下預留。2026-10-25 的修正
保留自己的失敗 token，讓下一次同筆操作先完成清理。

## 釋放失敗重現

正式 red 兩 methods／21 cases 回報 **34 issues**（0.411 秒、
terminal exit 1），產品與 baseline 完全相同。初版 red 同為 34
issues（0.427 秒）；正式版本只在 peer reservation 的最後驗證前
關閉剩餘測試注入，產品不變，保留兩份記錄。

九個新 cases 組合 release 寫入前一次／連續兩次失敗、寫入後
回報錯誤，以及 perform／retire／已排隊寫入的恢復。十二個前批
來源變更控制維持通過。寫入前失敗會保留實際預留，原程式沒有
足夠資訊釋放它，重試因此不能正常執行；寫入後錯誤作冪等控制。

## 同一筆寫入許可內恢復

Operation 錯誤仍回給呼叫者；若釋放 token 也失敗，writer 以 record
identity 記住自己的 token。下一次 perform／retire 取得同筆寫入
許可後先 release 該 token，成功才移除記錄並執行新操作。

再次失敗會保留 token 並回報清理錯誤，沒有新預留或 native
operation。寫入後已實際釋放的 token 可冪等重試。清理期間仍持
同筆 permit，排隊寫入也必須先恢復清理；其他 identity 的預留
不會被掃除。既有取消與退休 UUID 的限制保留。

正式 red 的測試完全不改，兩 methods／21 cases 全過（0.384 秒、
terminal exit 0、零 issues）；產品及測試自 initial green 凍結。

## 二十一個情境

| 控制 | Cases | 核對 |
| --- | ---: | --- |
| 三種 release 失敗 × 三種恢復方式 | 9 | 原始 sourceChanged 保留；連續失敗不執行 operation；同 writer perform／retire／queued retry 恢復；重新開啟 ledger 與記憶體一致 |
| 前批來源變更與 quota wrapper | 12 | 來源改寫／截短後，既有 CAS、SQLite 與正常預留釋放行為維持 |

新控制同時保留無關 committed record 與 pending reservation。
目標恢復後，peer token 仍可提交；預留沒有多餘殘留。測試僅使用
暫存 ledger 與 operation probe，沒有刪除真實對話或帳號資料。

## 核心回歸與原生產物

主機解鎖後，使用同一組凍結來源重跑 FiliconTests，**1183 Swift
Testing methods／122 suites，加 16 XCTest** 全過（59.440 秒、
terminal exit 0、零 issues），一個外部 live 方法未啟用。

相關 App **85 methods／七 suites** 全過（44.655 秒），84 PNG。
追加 foreground channel publication **六 methods／一 suite** 全過
（22.904 秒），56 PNG；本批相關 App 合計 **91 methods／八 suites、
140 PNG**，兩組方法互不重複，其餘 App suites 未重跑。七個既有
雙 Swift 程序情境／14 個 worker 再次通過，12 個正常回報均
consoleLocked=false，兩個 holder 預期終止，保存 125 個本批程序
artifacts，核對共用 CAS／SQLite、owner、token 與容量。

Debug、雙架構 Release 與獨立 ad-hoc Release package 的建置及
正式 verify 均通過，terminal exit 0。Deep strict 簽章、entitlements、
架構與七語各 1822 keys／values 的 21 組 decoded maps 通過；三份
build logs 的 warning lines 分別為 8／14／6。

| 新建 bundle | 架構／切片 | Hardened runtime 切片 | Regular files |
| --- | --- | ---: | ---: |
| Xcode Debug | arm64／4 | 0 | 126 |
| Xcode Release | arm64＋x86_64／8 | 8 | 126 |
| 獨立 Release package | arm64／4 | 4 | 124 |

實測為 macOS 26.7／Xcode 27.0／Swift 6.4，version 0.1.0／build 1，
minos metadata 14.0。沒有啟動真實 App；不代表已在 macOS 14 執行。

## 固定證據清單

證據使用 `.build/validation/quota-release-recovery-` 前綴。十份固定
manifests 共 **1619 筆 SHA-256 entries** 核對，含 766 份來源、
21 份歷史紀錄／來源快照、247 個兩次核心程序 artifacts、140 PNG、
376 個 bundle 檔案及 69 個主清單項目。247 個程序 artifacts 分為
鎖定失敗的 122 個與解鎖通過的 125 個，沒有將失敗計為通過。

驗證器另從 Git 重建 baseline commit 的 766 份來源雜湊，保留
原本已含初版測試的工作快照；確認 red 產品未改、red 到 initial
green 只改 StartupCoordinator，正式 21 cases 測試完全相同。
Core、兩組 App 與三份建置均使用相同的凍結來源。來源及所有
manifests 在提交前／後再次核對，僅取明確列出的本批檔案與產物，
沒有跨批次 glob 或 manifest 自身的循環雜湊。

## 驗收邊界

首次核心回歸 1183 methods／122 suites 回報 361 issues（82.010 秒、
terminal exit 1），不計為通過。當時系統確認 IOConsoleLocked=Yes，
data stage 子程序亦記錄 consoleLocked=true 與 EPERM；多個受保護
JSON 無法重新讀取。保留原 log、來源快照、122 個該次程序 artifacts，
包含一個 Foundation atomic write 殘留檔，不降低資料保護設定。

失敗 token 記錄保存在同一個 writer 的記憶體內，本批不提供跨
程序重啟的 token 恢復；原 ledger 的過期與 reconciliation 政策
沿用。持續的檔案系統錯誤仍會阻止清理與後續操作，沒有自動循環
重試、移除別人的預留或吞掉新的清理失敗。

沒有改來源變更偵測、quota 上限、真實帳號資料或啟動真實 App。
更早一次 data stage corrupt 原因仍未確認；真人 UI／VoiceOver、
macOS 14 實機、外部帳號與公證仍待。整體 partial 與 48 項分類不變。
