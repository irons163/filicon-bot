import Foundation

/// Copyable diagnostics for the installer, which may outlive the main app.
public struct UpdateFailurePresentation: Sendable {
    public let title: String
    public let explanation: String
    public let detailsLabel: String
    public let closeButton: String
    public let copyButton: String
    public let revealButton: String
    public let details: String

    public init(errorDescription: String, preferredLanguages: [String], installationCompleted: Bool = false) {
        let language = (preferredLanguages.first ?? "en")
            .replacingOccurrences(of: "_", with: "-").lowercased()
        let text: (installFailure: (String, String), relaunchFailure: (String, String), String, String, String, String)
        if language.hasPrefix("zh-hant") || (!language.hasPrefix("zh-hans") && ["zh-tw", "zh-hk", "zh-mo"].contains(where: language.hasPrefix)) {
            text = (("Filicon 更新失敗", "更新程序遇到問題。請複製以下詳情；若列有備份位置，請保留備份。"),
                    ("Filicon 已完成更新", "macOS 無法自動重新開啟 Filicon。請在 Finder 手動開啟 Filicon。"),
                    "錯誤詳情", "關閉", "複製詳情", "在 Finder 中顯示")
        } else if language.hasPrefix("zh") {
            text = (("Filicon 更新失败", "更新过程遇到问题。请复制以下详情；如列有备份位置，请保留备份。"),
                    ("Filicon 已完成更新", "macOS 无法自动重新打开 Filicon。请在访达中手动打开 Filicon。"),
                    "错误详情", "关闭", "复制详情", "在访达中显示")
        } else {
            switch language.split(separator: "-").first.map(String.init) {
            case "fr":
                text = (("Échec de la mise à jour de Filicon", "Un problème est survenu pendant la mise à jour. Copiez les détails ci-dessous et conservez toute sauvegarde indiquée."),
                        ("Filicon a été mis à jour", "macOS n’a pas pu rouvrir Filicon automatiquement. Ouvrez Filicon depuis le Finder."),
                        "Détails de l’erreur", "Fermer", "Copier les détails", "Afficher dans le Finder")
            case "es":
                text = (("Error al actualizar Filicon", "Se produjo un problema durante la actualización. Copia los detalles y conserva cualquier copia de seguridad indicada."),
                        ("Filicon se ha actualizado", "macOS no ha podido volver a abrir Filicon automáticamente. Abre Filicon desde el Finder."),
                        "Detalles del error", "Cerrar", "Copiar detalles", "Mostrar en Finder")
            case "ja":
                text = (("Filicon のアップデートに失敗しました", "アップデート中に問題が発生しました。以下の詳細をコピーし、バックアップの場所が表示されている場合は保管してください。"),
                        ("Filicon のアップデートが完了しました", "macOS が Filicon を自動で開けませんでした。Finder から手動で開いてください。"),
                        "エラーの詳細", "閉じる", "詳細をコピー", "Finder で表示")
            case "ko":
                text = (("Filicon 업데이트 실패", "업데이트 중 문제가 발생했습니다. 아래 세부 정보를 복사하고 백업 위치가 표시되면 백업을 보관하세요."),
                        ("Filicon 업데이트 완료", "macOS에서 Filicon을 자동으로 다시 열지 못했습니다. Finder에서 Filicon을 직접 여세요."),
                        "오류 세부 정보", "닫기", "세부 정보 복사", "Finder에서 보기")
            default:
                text = (("Filicon update failed", "The update encountered a problem. Copy the details below and keep any backup shown."),
                        ("Filicon was updated", "macOS could not reopen Filicon automatically. Open Filicon from Finder."),
                        "Error details", "Close", "Copy details", "Show in Finder")
            }
        }
        (title, explanation) = installationCompleted ? text.relaunchFailure : text.installFailure
        (detailsLabel, closeButton, copyButton, revealButton) = (text.2, text.3, text.4, text.5)
        details = errorDescription
    }
}
