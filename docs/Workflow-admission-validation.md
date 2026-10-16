# Workflow 等待期間的撤銷驗收（2026-10-16）

接續 `813fa65`。本批補驗 workflow 等待同聊天舊取消清理時，配方或啟用狀態
改動再還原，是否會恢復舊工作。產品未改的第一組 baseline 四 cases 全通過
（0.753 秒），765 份來源核對；並未重現產品缺陷。核對後確認 WorkflowService
的 update／setEnabled 會經 cancelAffectedRuns 取消該配方與引用它的執行。

## 對照與定向驗證

新增三 methods／八參數 cases，沿用上批的真正 LocalToolRuntime、具 receipts
驗證的 LocalToolProcessHost 與可控清理暫停點，覆蓋手動／排程兩個入口：

- 四 cases 在等待期間改配方步驟再還原，或關閉再開啟配方。還原後舊 binding
  的 digest／身分比對仍通過，但原工作必須取消，不能開始新推論或核准。
- 兩 cases 改動被引用配方後還原，原配方的等待工作亦須取消。比較完整引用
  內容，避免僅因最終配方仍不相符而得到假陽性。
- 兩 cases 改動無關配方，原工作在清理結束後仍可取得自己的人工核准並成功。
  不把取消其他配方誤認為撤銷原工作的理由。

三組 controls 在原產品上全通過（1.668 秒），terminal exit 0、765 份來源
逐份核對。各 case 比對原 run、原完整 canonical 訊息、其他聊天、原 profile
instructions／預期通知設定，以及零 reservations；原等待期限與斷言保留。

另做明確的測試負對照：只暫時略過 WorkflowService.cancelAffectedRuns 內的
runtime.cancel 呼叫，三組測試本文不變。六個應撤銷 cases 出現 24 issues，
兩個無關工作 cases 仍通過（1.619 秒），terminal exit 1。這是刻意破壞核心
撤銷的驗證，不是產品 red，也沒有把它當成需提交的產品修正。完整來源、
原始檔備份與還原證據保留；之後逐位元還原原檔，產品來源與 `813fa65` 相同。

還原後 focused 整個 WorkflowDirectSessionTests 的 21 methods／一 suite
全通過（65.219 秒），terminal exit 0、零 issues；765 份來源逐份核對。
最後相關回歸沿用上批 25 suites 範圍，344 methods、四 runners 全通過，
terminal exit 0、零 issues；App 293 methods／18 suites（356.010 秒），保存
638 PNG 與 hashes。Controls／focused／related 的 765 份來源完全相同。
最後完整串行 2428 Swift Testing methods／271 suites，另 135 XCTest，terminal
exit 0、零 issues；Swift Testing 與 XCTest 各 17 runners，兩個外部 live
methods 未啟用。App 972 methods／108 suites（843.237 秒），保存 2361 PNG
與 hashes。Controls／focused／related／full 的 765 份來源完全相同。

## 沿用產物與固定證據

此批永久變更僅為測試與驗收文件。原生 Debug、雙架構 Release 與獨立 Release
沿用 `813fa65` 已驗證的產物，不宣稱本批重新建置。已核對其餘 764 份 tracked
來源未改；每份原 bundle manifest 逐筆核對，並重新執行 package verifier、
deep／strict codesign 與執行檔 metadata 檢查，terminal exit 0。

| 沿用 Bundle | 架構 | 執行檔 slices | hardened runtime slices | regular files |
| --- | --- | ---: | ---: | ---: |
| 原生 Debug | arm64 | 4 | 0 | 126 |
| 原生 Release | arm64、x86_64 | 8 | 8 | 126 |
| 獨立 Release | arm64 | 4 | 4 | 124 |

四個執行檔為 App、local tool helper、update helper 與 local tool XPC service。
全部 slices 的 minos 為 14.0，ad-hoc flags 檢查通過；這是 metadata 與簽章
驗證，不代表已在 macOS 14 實機執行。三份 bundle 的七語 catalog 各 1822
keys、零缺漏，逐份解碼 map 與來源完全相同。原建置 warning lines 為
1／13／6，保存於上一批 build logs；本批沒有重新編譯產品。

本批證據前綴為 `.build/validation/workflow-admission-`。固定 manifest 保存
定向歷程 21 files、最後完整驗收 6 files、沿用產物的 19 files provenance，
以及主 evidence 的 35 files。10 份直接 manifests 共 4221 筆 SHA-256 entries
逐筆核對，涵蓋最後來源、related 的 638 PNG、full 的 2361 PNG、三份 bundle
及固定歷程。上一批檔案以明確清單引用，不以 glob 混入其他批次，沒有 self
hash。提交前核對完成，提交後再核對同一份 manifest；本批 reports 不納入
自身 hash。

沿用獨立產物為 `.build/validation/BackgroundCancellationReleasePackageV1/Filicon.app`。

## 邊界

本批僅補上述 workflow 配方／啟用／引用變更在等待清理期間的回歸證據，
不宣稱所有排隊入口、身分變更或跨 store／process 交易都已統一。上一批單次
workflow 等待逾時的確切原因仍未宣稱定位。真人 UI／VoiceOver、最低 macOS 14
runtime、外部帳號與公證等仍待。只用隔離 fixtures，未 launch／終止／重啟
使用者 App 或 Xcode、改真實帳號或聊天、push 或發版；整體 partial／48 分類不變。
