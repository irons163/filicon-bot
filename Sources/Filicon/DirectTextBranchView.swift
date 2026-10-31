import SwiftUI
import FiliconDomain

struct DirectTextBranchView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let review: AppModel.DirectTextBranchReview
    @State private var title = ""
    @State private var saving = false
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(l10n("Continue in a new chat…")).font(.title2.bold())
            Text(verbatim: review.sourceTitle).font(.headline).textSelection(.enabled)
            Text(l10n("Creates an independent text-only chat through this message. Attachments, tools, cards, reactions and permissions are not copied. The original chat will not change. The copied text will be sent to the selected model when you send a new message."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if review.sourceHasAgent {
                Text(l10n("The agent's identity, instructions and memory are not copied. This branch is an ordinary chat."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            TextField(l10n("Branch name"), text: $title)
            Text(verbatim: "\(review.providerID.rawValue) · \(review.modelID.rawValue)")
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            if review.omittedCount > 0 {
                Text(l10n("Some earlier messages or non-text content are excluded."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(review.messages) { message in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(message.role == .user ? l10n("You") : l10n("Assistant"))
                                .font(.caption.bold()).foregroundStyle(.secondary)
                            Text(verbatim: message.text).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if review.attachmentOmittedMessageIDs.contains(message.id) {
                                Label(l10n("Attachment not copied. Add it again in the new chat if needed."), systemImage: "paperclip.badge.ellipsis")
                                    .font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 420)
            if failed || !model.canCreateDirectTextBranch(review) && !saving {
                Text(l10n("This chat is no longer available. Open a new branch preview."))
                    .font(.caption).foregroundStyle(.red)
            }
            HStack {
                Button(l10n("Cancel")) { review.close(); dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(l10n("Create branch")) {
                    saving = true
                    Task {
                        let result = await model.createDirectTextBranch(review, title: title)
                        saving = false
                        if result != nil { dismiss() } else { failed = true }
                    }
                }.keyboardShortcut(.defaultAction)
                    .disabled(saving || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              || title.count > 100 || !model.canCreateDirectTextBranch(review))
            }
        }
        .padding(24).frame(width: 560)
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .task { title = l10n("Discussion branch") }
        .onDisappear { review.close() }
    }
}
