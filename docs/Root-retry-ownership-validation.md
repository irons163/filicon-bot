# 工作區重試的工作歸屬驗收（2026-10-15）

接續 `3b01fe7`。工作區重試雖有 generation fences，但取消舊工作並開始新
工作後，舊工作若稍晚才返回，仍會把目前的 retryTask 清成 nil。第三次 Retry
因此能在新工作尚未結束時啟動，破壞原有 single-flight 保護。

`WorkspaceRootResilience` 現在為每個 retry task 保留 UUID；完成回呼只有在
仍持有目前 UUID 時才釋放該工作。invalidate 仍取消舊 task 並增加 generation，
舊工作不會釋放後來的新工作，也不改變既有 ticket 的 succeed／fail 防護。
不更換 quota writer，也沒有改資料庫 schema、file protection 或 UI catalog。

## 重現與定向驗證

產品未改的 red：一個 method／四 cases／四 issues（0.264 秒），765 份來源
逐份核對。直接 invalidate／切換 account generation × 舊工作成功／失敗，
全部重現第三次 Retry 在 replacement 仍等待時啟動。測試以 continuation gate
控制原工作返回時機，不依賴取消立即停止 I/O 的假設。

修改產品後，同份 red 測試不變的 initial green：一個 method／一個 suite／
四 cases 通過（0.258 秒），765 份來源逐份相符。

新增第二個 method，交錯三個 generations，讓兩個已取消工作按不同順序
返回，並覆蓋最新工作成功／失敗；確認舊回呼不改最新 connection、不消耗
queued reload、不允許多餘重試，最新工作結束後仍可正常重試並回到 connected。
focused 合計兩 methods／一個 suite／八 cases 全通過（0.628 秒）。產品與
測試來源固定為 765 份，後續驗證均核對同一份內容。

## 相關與完整驗收

21 個相關 suites 的全部 methods 納入回歸，265 methods 全通過，terminal
exit 0；四 runners，App 214 methods／14 suites（169.511 秒）。涵蓋 root
recovery、quota writer sequencing、canonical identity／刪除、原生管理、圖庫、
binding、paging／search、navigation、avatar 與 attachment lifecycle 等。
保存 638 PNG 及 hashes，765 份來源逐份相符，不當作完整人工 UI 驗收。

最後來源的無 filter、明確 --no-parallel 完整回歸 terminal exit 0：2408 Swift
Testing methods／271 suites，另 135 XCTest 通過，各 17 runners。兩個外部
live methods 未啟用；App 952 methods／108 suites（947.581 秒）。765 份
來源逐份相符，保存 2361 PNG 與 hashes，不代表逐張人工 UI 驗收。

native Debug build 與正式 --xcode-debug verifier 均 terminal exit 0。四個
arm64 executables 的 minos 14.0、ad-hoc flags、app／XPC entitlements、deep
strict codesign、126 份 regular bundle files 與 765 份來源 hashes 均核對。
依既有 Debug 設定，零 hardened-runtime slices。使用隔離 DerivedData
SidebarReviewNativeV1，沒有 launch App。

native Release build 與正常嚴格 verifier 均 terminal exit 0，未用 --xcode-debug。
四個 executables 各含 arm64／x86_64，八 slices 的 minos 14.0、ad-hoc 與
hardened-runtime flags、app／XPC entitlements、deep strict codesign、126
份 regular bundle files 與 765 份來源 hashes 均核對。與 Debug 使用相同
隔離 DerivedData；Native Runtime Version 27.0.0 是 metadata，不代表已在
macOS 14 實機執行。

standalone Release package 與內建正常嚴格 verifier 均 terminal exit 0，未用
--xcode-debug。使用事前不存在、非 symlink 的 RootRetryOwnerReleasePackageV1/
Filicon.app，CONFIGURATION=release／SIGN_IDENTITY=-／VERSION=0.1.0／
BUILD_NUMBER=1，update feed／key 留空。四個 arm64 executables 的 minos
14.0、ad-hoc 與 hardened-runtime flags、124 份 regular bundle files 與 765
份來源 hashes 均核對；app／XPC entitlements、deep strict codesign、KaTeX
0.16.45／20 fonts／MIT、Mermaid 11.16.0／72 notices／MIT 均通過。沒有執行
script 印出的 smoke launch。standalone Runtime Version 14.0.0 亦僅為 metadata。

三份 bundle 七語各 1822 keys／零缺漏，decoded keys／values 逐份等於來源，
包含原有空鍵空值。環境為 macOS 26.7／Xcode 27.0／Apple Swift 6.4。
native Debug 一行、native Release 13 行、standalone 六行 warnings 含重複
診斷：AppIntents metadata 略過、AutomationIngressNormalizer 的 String?→Any
與 Keychain deprecated API；完整日誌保留，沒有宣稱零警告。

忽略的 .build/validation/root-retry-owner-* 保存 red／initial green／focused、
相關／完整回歸、765 份來源、render／bundle hashes、build／verify 與 catalog
核對。固定 focused 證據十份、完整回歸五份、本批總清單 32 份，分別為
root-retry-owner-focused-evidence.sha256、root-retry-owner-full-evidence.sha256、
root-retry-owner-evidence.sha256。提交前核對九份直接 manifests、共 4187
個 SHA-256 entries，包含目前來源、638 份 related／2361 份 full PNG、三份
bundle 與固定證據；提交後再次核對。只做本機 commit，未 push。

## 邊界

本批關閉的是 coordinator 中舊工作釋放新工作 slot 的競態，不宣稱所有
workspace reload 都已有完整的交易／snapshot 隔離。跨 store／repository／
程序原子性、nested operations、未保存替代草稿跨重啟、其餘 metadata／message
cache、最低 macOS 14 runtime、外部帳號、公證及完整真人 UI／VoiceOver 等
仍待。使用隔離 tests／fixtures，沒有 launch／終止／重啟實際 App 或 Xcode，
沒有改真實帳號或資料；整體 partial／48 分類不變。只做本機 commit，未 push。
