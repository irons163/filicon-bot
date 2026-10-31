import SwiftUI
import FiliconAgents
import FiliconDomain

struct ChatExcerptShareView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let excerpt: AppModel.ChatExcerpt
    @State private var groupID: UUID?
    @State private var review: AppModel.ChatExcerptReview?
    @State private var request = ""
    @State private var excerptText = ""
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
                ChatExcerptReviewContent(sourceTitle: excerpt.content.sourceTitle, role: excerpt.content.role,
                                         members: review?.members ?? [], omittedMedia: excerpt.content.omittedMedia,
                                         request: $request, editedText: $excerptText)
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
        .task { request = l10n("Discuss this excerpt."); excerptText = excerpt.content.text }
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
            && (try? GroupChatExcerpt(sourceTitle: excerpt.content.sourceTitle, role: excerpt.content.role, text: excerptText)) != nil
            && review.map(model.canShareChatExcerpt) == true
    }

    private func share() {
        guard canSend, let review else { return }
        let selected = excerptText, currentRequest = request
        sending = true
        Task {
            let saved = await model.shareChatExcerpt(review, request: currentRequest, excerptText: selected) { dismiss() }
            sending = false
            if !saved {
                failure = l10n("The group or account changed. Choose the group again to review the current audience.")
                self.review = nil
            }
        }
    }
}

struct ChatExcerptReviewContent: View {
    let sourceTitle: String
    let role: MessageRole
    let members: [AgentProfile]
    var omittedMedia = false
    @Binding var request: String
    @Binding var editedText: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(l10n("Only this text is shared. Attachments, reasoning, tool approvals and private memory are excluded."))
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            if omittedMedia {
                Label(l10n("Attachments from this message are not included."), systemImage: "paperclip")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(l10n("Edit the text to share")).font(.headline)
                Text(verbatim: sourceTitle).font(.caption).foregroundStyle(.secondary)
                Text(l10n(role == .user ? "You" : "Assistant")).font(.caption.bold())
                TextEditor(text: $editedText).frame(height: 150).border(.separator)
                    .accessibilityLabel(Text(l10n("Edit the text to share")))
                Text(l10n("Changes are shared as user-edited text and do not change the original chat. Up to 4,000 characters and 16,000 bytes."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if editedText.count > 4_000 || editedText.utf8.count > 16_000 {
                    Text(l10n("This text is too long to share. Remove text until it fits the limit."))
                        .font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
            }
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
            if excerpt.editedByUser {
                Text(l10n("Edited by the user before sharing; this may not match the original."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if excerpt.omittedMedia {
                Label(l10n("Attachments from this message are not included."), systemImage: "paperclip")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            ScrollView { Text(verbatim: excerpt.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                .frame(maxHeight: 180)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(FiliconTheme.input, in: RoundedRectangle(cornerRadius: 10))
    }
}

struct GroupForkSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let review: AppModel.GroupForkReview
    @State private var name = ""
    @State private var saving = false
    @State private var failed = false
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(l10n("Continue in a new group…")).font(.title2.bold())
            TextField(l10n("New group name"), text: $name)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    GroupForkContextView(context: review.context, expanded: true)
                    Text(l10n("Group members and models")).font(.headline)
                    ForEach(review.members) { member in
                        Text(verbatim: "\(member.name) · \(member.providerID.rawValue) · \(member.modelID.rawValue)")
                            .font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                    Text(l10n("A new group keeps this reviewed text context. No tasks run until you send a new message. Attachments, reactions, tools and approvals are not copied."))
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                    Text(l10n("The copied context is saved for current and future group members. Changes to the original discussion do not update it."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }.frame(maxHeight: 500)
            if failed || !model.canCreateGroupFork(review) {
                Text(l10n("The group or account changed. Open a new branch preview to review the current audience."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button(l10n("Cancel")) { review.close(); dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(l10n("Create branch")) {
                    saving = true
                    Task {
                        if await model.createGroupFork(review, name: name) != nil { dismiss() }
                        else { failed = true }
                        saving = false
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(saving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.count > 120
                          || !model.canCreateGroupFork(review))
            }
        }.padding(24).frame(width: 560).disabled(saving)
        .task { name = l10n("Discussion branch") }
        .onDisappear { review.close() }
        .onChange(of: model.settings.accountScope) { _, _ in review.close(); dismiss() }
    }
}

struct GroupForkContextView: View {
    let context: GroupForkContext
    var liveLink = false
    @State var expanded = false
    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(Array(context.entries.enumerated()), id: \.offset) { _, entry in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.role == .user ? l10n("You") : entry.sourceTitle.isEmpty ? l10n("Agent") : entry.sourceTitle)
                            .font(.caption.bold())
                        Text(verbatim: entry.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        if entry.omittedMedia {
                            Label(l10n("Attachments from this message are not included."), systemImage: "paperclip")
                                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                if context.omittedMessageCount > 0 {
                    Text(l10n(liveLink
                        ? "Preview of current group text. Some messages or non-text content are omitted; later human turns read a fresh snapshot."
                        : "Some earlier messages and non-text content are excluded. The preview shows exactly what this branch receives."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }.padding(.top, 8)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(l10n("Context from the original discussion")).font(.headline)
                Text(verbatim: context.sourceGroupName).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(12).background(FiliconTheme.input, in: RoundedRectangle(cornerRadius: 10))
    }
}
