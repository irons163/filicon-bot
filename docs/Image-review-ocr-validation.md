# 圖片審核 OCR 驗收（2026-10-22）

接續 `d0b5c8f`。上一批完整測試的繁中／dark／320 圖片審核案例，畫面
包含 `EXACT_CURRENT_IMAGE_PEER_TASK`，Vision 的語言校正卻產生 `EXAT`。
本批只修改測試辨識，不改產品 UI、字型、語系或任何執行／保存權限。

## 原圖重現與設定

使用上一批實際原生輸出的 72 張 PNG，先固定 SHA-256，再在完全不改圖的
情況下辨識。同一張失敗 PNG 的預設校正結果連續五次缺字；原圖未裁切、
放大或塗改，也未把期待字詞放入 Vision customWords。

探索時，只停用 usesLanguageCorrection 仍有另一種錯誤：日文／dark／560
畫面的部分 ASCII 字母辨為西里爾 lookalikes。只停用校正的原生第一輪，
四 methods／72 cases 有一 issue（83.343 秒）；其餘 71 cases
通過，完整 log／exit／766 份來源與 72 PNG／hashes 保留。指定 en-US 也無法約束 raw 結果
字母表，兩個探索 matrix 的結果與失敗均保留。

最後保留原本 corrected reading，必要時再試 uncorrected reading。每次
reading 都必須獨立符合 filename、完整 task、英文 heading（原本只驗
英文）與外部 destination（channel case）的全部條件；不從不同 readings
拼字、不採用低順位候選、不替換 Unicode 字母、不允許錯字距離。仍使用
原本的字母／數字正規化與 exact substring 斷言。

原流程的 4x 原生 view capture、實際圖片色塊、width／height、hidden
window、canonical 不變、無送出、無額外核准及最後拒絕清理均保留。沒有
增加 200 次 layout polling 的次數或 sleep；channel destination 亦成為
停止 polling 的條件，原 destination 最終斷言保持不變。

最後 immutable matrix 共 152 observations：72 張原圖各兩次辨識，加上
原失敗圖額外四輪。76 組皆有一份獨立 reading 滿足所有檢查；五次預設
漏字都由 raw reading 正確讀回。不同／缺字 task 的負對照皆不匹配。

## 原生控制與回歸

新增一 method／十 cases，使用真正 NSHostingView／hidden NSWindow，
繁中 dark 與日文 light 各呈現完整 task、缺中間字母、改結尾字母、缺尾段
及無 task 五種內容。兩個完整案例須通過，八個負對照須不匹配；辨識設定
不接收任何期待字詞，不能用別字或缺字畫面冒充完整文字。

最後 targeted 五 methods／一 suite、82 cases，terminal exit 0、零 issues
（35.264 秒），保存 72 PNG／hashes。涵蓋七語 × 四種 appearance 的兩種
圖片審核，另 GIF／WebP 各八 cases 與十個負對照控制。766 份來源核對。

最後 related 54 methods／八 suites 全過，terminal exit 0、零 issues
（137.711 秒），保存 422 PNG／hashes。涵蓋完整前景 direct／group channel、
附件發布、外部 transcript 呈現與語系 catalog，以及最後 82 個圖片／文字
控制案例。最後 targeted／related 的 766 份來源完全相同。

完整 v1 在前一個 turn 中斷後，沒有存留的測試程序或 terminal exit；日誌
尚未跑完所有 runners，末尾有被截斷的 UTF-8 sequence。原始 bytes 完整
保留，不修寫日誌或推定結束碼；當時沒有 recorded issue，保存 830 PNG／
hashes、原 gate 與 766 份來源。這份紀錄只作未完成歷程，不算完整通過。
以相同來源和獨立 output 目錄執行完整 v2。

最後完整 v2 串行 **2456 Swift Testing methods／272 suites，另 135 XCTest**，
terminal exit 0、零 issues；Swift Testing／XCTest 各 17 runners，兩個外部
live methods 未啟用。App 993 methods／109 suites（1064.139 秒），保存
2361 PNG 與 hashes。圖片審核／外部頻道各 28 cases（18.394／16.995 秒）、
GIF／WebP 各八 cases（4.701／3.728 秒）、十個完整／負對照 cases
（0.945 秒）都在完整環境通過。最後 targeted／related／full 與未完成
v1 的 766 份來源完全相同。

## 沿用原生產物與證據

本批只有 ChannelInboundAppTests.swift 一份測試來源變更。沿用 `d0b5c8f`
既有 Debug、雙架構 Release 與獨立 Release package，沒有重新 build。
先核對原 766 份來源清單，唯一差異確實為該測試檔；再驗證原 bundle 全部
regular file hashes、正式 package verifier、Mach-O metadata 與簽章。

| 沿用產物 | executable slices | bundle regular files | 複核結果 |
| --- | --- | --- | --- |
| 原生 Debug，arm64 | 4 | 126 | 原 hashes／verify 通過 |
| 原生 Release，arm64＋x86_64 | 8 | 126 | 原 hashes／verify 通過 |
| 獨立 Release package，arm64 | 4 | 124 | 原 hashes／verify 通過 |

三份 bundle 各四個 executable 的 ad-hoc／deep strict 簽章通過；兩份
Release 的所有 slices 含 hardened runtime，Debug 依原設定不含 runtime。
MinOS 14.0 僅為 metadata，不代表 macOS 14 實機執行。七語系各 1822
keys／values 解碼後逐份等於來源，共 21 組零缺漏。獨立套件沿用
`.build/validation/QuotaRollbackReleasePackageV1/Filicon.app`，未執行 launch smoke。

驗收環境為 macOS 26.7（25G229）、Xcode 27.0（27A266a）、Swift 6.4、arm64。
日期使用客戶端 2026-10-22／Asia/Taipei；秒數採 runner 結果，不以主機
牆鐘推算。全程 `FILICON_CODEX_LIVE_TEST=0`，未 launch／重啟／終止真實
使用者 App 或 Xcode，未改真實帳號、聊天資料、push 或發版。

固定證據位於 `.build/validation/review-ocr-*`。十三份 manifests 共
**5064 筆 SHA-256 entries** 核對，包括 766 份來源、22 files 的原圖／探索／
失敗與中斷歷程、72 張不變原圖、最後 targeted 72／related 422／full 2361
張 PNG、未完成 full 830 張 PNG、失敗 targeted 72 張 PNG，三份 bundle
126／126／124 regular files、23 files 的原建置 provenance 與 48 files
的主 inventory。

主 inventory 包含兩份辨識設定的逐張結果、工具與驗證結果；清單固定、
不使用跨批 glob、不自我雜湊。文件不在 766 份來源清單內，提交前後另核對
相同證據與 Git HEAD。首個探索 matrix 的 precondition exit 133、第二份
指定語系仍失敗的 exit 1 亦保留，不混作最終辨識通過。

## 邊界

本批驗證文字實際在 pixels 中可讀，未宣稱所有 OCR／所有字型皆無辨識
誤差。其他 OCR 測試未批次改寫；先前圖片核准與 Mermaid `.notReady` 的
原因仍未在本批宣稱定位。完整真人 UI／VoiceOver、macOS 14 實機 runtime、
外部帳號／公證等仍待。48 項維持 42 歷史 complete、五 partial、一不適用，
整體仍為 partial。
