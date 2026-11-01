import SwiftUI
import FiliconAgents
import FiliconDomain

/// A view of one saved branch; the main composer and approval panels remain
/// available beside or below it, including in narrow windows.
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
    let onClose: () -> Void
    let onJumpOutside: (UUID) -> Void
    @State private var highlightedMessageID: UUID?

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
        }
        .background(FiliconTheme.surface)
        .accessibilityIdentifier("direct-thread-panel")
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
