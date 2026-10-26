import SwiftUI
import FiliconAgents

struct ChatExcerptShareView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let excerpt: AppModel.ChatExcerpt
    @State private var groupID: UUID?
    @State private var review: AppModel.ChatExcerptReview?
    @State private var request = ""
    @State private var loading = false
    @State private var sending = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(l10n("Share to group…")).font(.title2.bold())
            Picker(l10n("Choose a group"), selection: $groupID) {
                Text(l10n("Choose a group")).tag(Optional<UUID>.none)
                ForEach(model.groups) { Text(verbatim: $0.name).tag(Optional($0.id)) }
            }
            if loading { ProgressView().controlSize(.small) }
            ScrollView {
                ChatExcerptReviewContent(excerpt: excerpt.content, members: review?.members ?? [], request: $request)
            }
            .frame(maxHeight: 520)
            if let failure { Text(failure).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            if review.map({ !model.canShareChatExcerpt($0) }) == true {
                Text(l10n("The group or account changed. Choose the group again to review the current audience."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button(l10n("Cancel")) { review?.close(); dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(l10n("Share and discuss")) { share() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSend)
            }
        }
        .padding(24)
        .frame(width: 560)
        .disabled(sending)
        .task { request = l10n("Discuss this excerpt.") }
        .task(id: groupID) {
            review?.close(); review = nil; failure = nil
            guard let selected = groupID else { return }
            loading = true
            let captured = await model.reviewChatExcerpt(excerpt, groupID: selected)
            guard !Task.isCancelled, groupID == selected else { captured?.close(); return }
            loading = false
            review = captured
            if captured == nil { failure = l10n("The group or account changed. Choose the group again to review the current audience.") }
        }
        .onChange(of: model.settings.accountScope) { _, _ in review?.close(); dismiss() }
        .onDisappear { review?.close() }
    }

    private var canSend: Bool {
        !loading && !sending && !request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && request.count <= 2_000 && request.utf8.count <= 8_000
            && review.map(model.canShareChatExcerpt) == true
    }

    private func share() {
        guard canSend, let review else { return }
        sending = true
        Task {
            let saved = await model.shareChatExcerpt(review, request: request) { dismiss() }
            sending = false
            if !saved {
                failure = l10n("The group or account changed. Choose the group again to review the current audience.")
                self.review = nil
            }
        }
    }
}

struct ChatExcerptReviewContent: View {
    let excerpt: GroupChatExcerpt
    let members: [AgentProfile]
    @Binding var request: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(l10n("Only this text is shared. Attachments, reasoning, tool approvals and private memory are excluded."))
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            SharedChatExcerptView(excerpt: excerpt)
            Text(l10n("Group members and models")).font(.headline)
            ForEach(members) { member in
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: member.name).fontWeight(.medium)
                    Spacer()
                    Text(verbatim: "\(member.providerID.rawValue) · \(member.modelID.rawValue)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Text(l10n("This text becomes part of the group history, including for future members. Later changes to the original chat do not update this copy."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text(l10n("What should the group do?")).font(.headline)
            TextEditor(text: $request).frame(height: 80).border(.separator)
            Text(l10n("Enter a request of up to 2,000 characters.")).font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct SharedChatExcerptView: View {
    let excerpt: GroupChatExcerpt
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(l10n("Shared chat excerpt"), systemImage: "text.quote").font(.caption.bold())
            Text(verbatim: excerpt.sourceTitle).font(.caption).foregroundStyle(.secondary)
            Text(l10n(excerpt.role == .user ? "You" : "Assistant")).font(.caption.bold())
            ScrollView { Text(verbatim: excerpt.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                .frame(maxHeight: 180)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(FiliconTheme.input, in: RoundedRectangle(cornerRadius: 10))
    }
}
