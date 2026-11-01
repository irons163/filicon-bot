import SwiftUI
import UniformTypeIdentifiers
import FiliconAgents
import FiliconDomain

/// A saved branch with its own text draft; the main composer remains separate.
struct DirectThreadPanel: View {
    @EnvironmentObject private var model: AppModel
    let conversation: Conversation
    let rootID: UUID
    let replies: [ChatMessage]
    let references: DirectMessageReferenceDirectory?
    let referenceGeneration: UInt64
    var attention: ConversationAutomationSpendGuardPresentation? = nil
    var requestedMessageID: UUID? = nil
    var findMatchIDs: Set<UUID> = []
    var activeFindMatchID: UUID? = nil
    var onJumpHandled: ((UUID) -> Void)? = nil
    var showsComposer = false
    var isLoadingHistory = false
    let onClose: () -> Void
    let onJumpOutside: (UUID) -> Void
    @State private var highlightedMessageID: UUID?
    @State private var showingImporter = false
    @State private var importTarget: (conversationID: UUID, rootID: UUID, generation: UInt64)?

    private var root: ChatMessage? {
        let matches = conversation.messages.filter { $0.id == rootID }
        return matches.count == 1 ? matches.first : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(l10n("Thread"), systemImage: "bubble.left.and.bubble.right")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                FiliconIconButton(label: l10n("Close thread"), systemName: "xmark", size: 26, action: onClose)
            }
            .padding(.horizontal, 14).frame(height: 48)
            Rectangle().fill(FiliconTheme.border).frame(height: 1)
            if isLoadingHistory {
                ProgressView().controlSize(.small).padding(8).accessibilityLabel(l10n("Loading messages…"))
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if let attention { ConversationAutomationSpendGuardCard(presentation: attention) }
                        if let root {
                            row(root, proxy: proxy).id(root.id)
                            if !replies.isEmpty { Rectangle().fill(FiliconTheme.border).frame(height: 1) }
                            ForEach(replies) { message in row(message, proxy: proxy).id(message.id) }
                        } else {
                            Text(l10n("Original message unavailable")).foregroundStyle(FiliconTheme.textSecondary)
                        }
                    }
                    .padding(14).frame(maxWidth: .infinity)
                }
                .onChange(of: replies.map(\.id)) { _, _ in
                    if requestedMessageID != nil { revealRequested(in: proxy); return }
                    guard let id = replies.last?.id else { return }
                    withAnimation { proxy.scrollTo(id, anchor: .bottom) }
                }
                .onAppear { revealRequested(in: proxy) }
                .onChange(of: requestedMessageID) { _, _ in revealRequested(in: proxy) }
            }
            if showsComposer {
                VStack(alignment: .leading, spacing: 6) {
                    if let attachments = model.directThreadAttachments[conversation.id]?[rootID], !attachments.isEmpty {
                        ScrollView(.horizontal) {
                            HStack {
                                ForEach(attachments) { attachment in
                                    HStack(spacing: 5) {
                                        Image(systemName: "doc")
                                        Text(verbatim: attachment.filename).lineLimit(1)
                                        Button {
                                            model.removeDirectThreadAttachment(id: attachment.id, conversationID: conversation.id, rootID: rootID)
                                        } label: { Image(systemName: "xmark.circle.fill") }
                                        .buttonStyle(.plain).accessibilityLabel(l10n("Remove"))
                                    }.font(.caption).padding(6).background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                                }
                            }
                        }.scrollIndicators(.hidden)
                    }
                    HStack(alignment: .bottom, spacing: 8) {
                        FiliconIconButton(label: l10n("Attach"), systemName: "paperclip", size: 32) {
                            importTarget = (conversation.id, rootID, referenceGeneration)
                            showingImporter = true
                        }
                            .disabled(model.isImportingAttachments || !model.selectedModelSupportsAttachments || model.directThreadDrafts[conversation.id]?[rootID] == nil)
                            .help(model.selectedModelAttachmentError ?? l10n("Attach a file"))
                    TextField(l10n("Thread message"), text: Binding(
                        get: { model.directThreadDrafts[conversation.id]?[rootID] ?? "" },
                        set: { model.setDirectThreadDraft($0, conversationID: conversation.id, rootID: rootID) }
                    ), axis: .vertical)
                    .lineLimit(1...4).textFieldStyle(.plain)
                    .accessibilityIdentifier("direct-thread-draft")
                    .disabled(model.directThreadDrafts[conversation.id]?[rootID] == nil)
                    .onSubmit { model.sendDirectThreadMessage(conversationID: conversation.id, rootID: rootID) }
                    FiliconIconButton(label: l10n("Send"), systemName: "arrow.up", size: 32, isProminent: true) {
                        model.sendDirectThreadMessage(conversationID: conversation.id, rootID: rootID)
                    }
                    .accessibilityIdentifier("direct-thread-send")
                    .disabled(model.isConversationWorking(conversation.id) || model.isImportingAttachments || model.selectedConversationConfigurationError != nil
                        || model.directThreadDrafts[conversation.id]?[rootID] == nil
                        || (model.selectedModelAttachmentError != nil && !(model.directThreadAttachments[conversation.id]?[rootID] ?? []).isEmpty)
                        || ((model.directThreadDrafts[conversation.id]?[rootID] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            && (model.directThreadAttachments[conversation.id]?[rootID] ?? []).isEmpty))
                    }
                }
                .padding(9)
                .background(FiliconTheme.input, in: RoundedRectangle(cornerRadius: 12))
                .padding(10)
                .task(id: rootID) {
                    await model.loadDirectThreadDraft(conversationID: conversation.id, rootID: rootID, generation: referenceGeneration)
                }
                .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                    guard let target = importTarget else { return }
                    importTarget = nil
                    guard target.conversationID == conversation.id, target.rootID == rootID,
                          target.generation == model.directReferenceGeneration, model.selection == target.conversationID else { return }
                    switch result {
                    case .success(let urls): model.importDirectThreadAttachments(urls, conversationID: target.conversationID, rootID: target.rootID)
                    case .failure(let error): model.errorMessage = error.localizedDescription
                    }
                }
            }
        }
        .background(FiliconTheme.surface)
        .accessibilityIdentifier("direct-thread-panel")
        .task(id: "\(conversation.id):\(rootID):\(referenceGeneration)") {
            await model.followDirectThreadReplies(for: conversation.id, rootID: rootID, generation: referenceGeneration)
        }
    }

    private func row(_ message: ChatMessage, proxy: ScrollViewProxy) -> some View {
        TranscriptMessageView(message: message, conversation: conversation, inlineReferences: references,
            referenceGeneration: referenceGeneration, isFindMatch: findMatchIDs.contains(message.id),
            isActiveFindMatch: activeFindMatchID == message.id, isReplyJumpTarget: highlightedMessageID == message.id,
            isInThread: true, onJumpToMessage: { id in
                guard model.selection == conversation.id, model.directReferenceGeneration == referenceGeneration else { return }
                if id == rootID || replies.contains(where: { $0.id == id }) {
                    withAnimation { proxy.scrollTo(id, anchor: .center) }
                } else { onJumpOutside(id) }
            })
    }

    private func revealRequested(in proxy: ScrollViewProxy) {
        guard let id = requestedMessageID, id == rootID || replies.contains(where: { $0.id == id }),
              model.selection == conversation.id, model.directReferenceGeneration == referenceGeneration else { return }
        highlightedMessageID = id
        DispatchQueue.main.async {
            guard model.selection == conversation.id, model.directReferenceGeneration == referenceGeneration else { return }
            withAnimation { proxy.scrollTo(id, anchor: .center) }
            onJumpHandled?(id)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            if highlightedMessageID == id { highlightedMessageID = nil }
        }
    }
}
