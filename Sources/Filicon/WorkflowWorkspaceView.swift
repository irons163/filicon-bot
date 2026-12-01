import SwiftUI
import AppKit
import UniformTypeIdentifiers
import FiliconAgents
import FiliconAppServices
import FiliconDomain

struct AutomationWorkspaceView: View {
    @Environment(\.locale) private var uiLocale
    @EnvironmentObject private var model: AppModel
    @State private var selection = 0

    var body: some View {
        let _ = uiLocale.identifier
        TabView(selection: $selection) {
            RoutineAutomationWorkspaceView()
                .tabItem { Label(l10n("Routines"), systemImage: "clock.arrow.circlepath") }
                .tag(0)
            WorkflowWorkspaceView()
                .tabItem { Label(l10n("Workflows"), systemImage: "point.3.connected.trianglepath.dotted") }
                .badge(model.workflowActionReviews.count)
                .tag(1)
        }
        .navigationTitle(selection == 0 ? l10n("Automations") : l10n("Workflows"))
        .task { if !model.workflowActionReviews.isEmpty { selection = 1 } }
    }
}

private struct WorkflowWorkspaceView: View {
    @Environment(\.locale) private var uiLocale
    @EnvironmentObject private var model: AppModel
    @State private var editor: WorkflowEditorDraft?
    @State private var importText = ""
    @State private var importURL = ""
    @State private var showingFileImporter = false
    @State private var sessionEdit: WorkflowDirectSessionEdit?

    var body: some View {
        let _ = uiLocale.identifier
        Form {
            if model.workflowIsLoading {
                Section { ProgressView("Loading workflows…").accessibilityIdentifier("workflow-loading") }
            }
            if let error = model.workflowError, !error.isEmpty {
                Section(l10n("Workflow error")) {
                    Text(FiliconLocalization.message(error)).foregroundStyle(.red).textSelection(.enabled)
                        .accessibilityIdentifier("workflow-error")
                    Button(l10n("Dismiss")) { model.workflowError = nil }
                }
            }
            if !model.workflowActionReviews.isEmpty {
                Section(l10n("Workflow actions awaiting review")) {
                    ForEach(model.workflowActionReviews) { review in
                        WorkflowActionReviewCard(review: review,
                            isResolving: model.resolvingWorkflowActionReviewIDs.contains(review.id)) { approve in
                                Task { await model.resolveWorkflowActionReview(review, approve: approve) }
                            }
                    }
                }
            }
            Section(l10n("Import")) {
                TextEditor(text: $importText).frame(minHeight: 70)
                    .accessibilityLabel(l10n("SKILL markdown"))
                HStack {
                    Button(l10n("Import text")) {
                        let value = importText
                        Task { if await model.importWorkflowText(value) { importText = "" } }
                    }.disabled(importText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button(l10n("Import file…")) { showingFileImporter = true }
                    Button(l10n("Import private skills")) { Task { await model.importPrivateSkillsAsWorkflows() } }
                }
                HStack {
                    TextField(l10n("Public HTTPS SKILL URL"), text: $importURL)
                        .accessibilityLabel(l10n("Workflow import URL"))
                    Button(l10n("Link source")) {
                        let value = importURL
                        Task { if await model.importWorkflowURL(value) { importURL = "" } }
                    }.disabled(importURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Text(l10n("Imports are bounded and accept text, a regular SKILL file, private skills already stored by Filicon, or a live public HTTPS source reference."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Button(l10n("New workflow")) { editor = .new(defaultAgentID: model.agents.first(where: { $0.archivedAt == nil })?.id) }
                    .disabled(model.agents.allSatisfy { $0.archivedAt != nil })
            }
            Section(l10n("Workflows")) {
                if model.workflows.isEmpty, !model.workflowIsLoading {
                    ContentUnavailableView(l10n("No workflows"), systemImage: "point.3.connected.trianglepath.dotted", description: Text(l10n("Create or import a workflow to run it here.")))
                        .accessibilityIdentifier("workflow-empty-state")
                }
                ForEach(model.workflows) { workflow in
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(workflow.description.isEmpty ? l10n("No description") : workflow.description)
                                .foregroundStyle(.secondary)
                            Text(workflow.steps.compactMap { if case .prompt(let text) = $0 { text } else { nil } }.joined(separator: "\n"))
                                .lineLimit(5).textSelection(.enabled)
                            HStack {
                                Button(l10n("Edit")) { editor = .init(workflow: workflow, expectedRevision: model.workflowLibraryRevision) }
                                Button(l10n("Run Now")) { Task { await model.runWorkflowNow(id: workflow.id) } }
                                    .disabled(workflow.agentID == nil)
                                Button(l10n("Cancel")) { Task { await model.cancelWorkflow(id: workflow.id) } }
                                Button(l10n("Delete"), role: .destructive) {
                                    if let revision = model.workflowLibraryRevision {
                                        Task { await model.deleteWorkflow(id: workflow.id, expectedRevision: revision) }
                                    }
                                }.disabled(model.workflowLibraryRevision == nil)
                            }
                            if let binding = model.workflowDirectBindings.first(where: { $0.workflowID == workflow.id }) {
                                let sameAccount = binding.accountID == (model.settings.accountScope ?? "local")
                                Text(sameAccount ? l10n("Workflow agent session") + " · " + binding.conversationTitle
                                    : FiliconLocalization.string(WorkflowDirectSessionError.anotherAccount.rawValue))
                                    .font(.caption).fixedSize(horizontal: false, vertical: true)
                                HStack {
                                    Button(l10n("Review workflow session")) { sessionEdit = model.beginWorkflowDirectSessionEdit(workflow) }
                                    Button(l10n("Open conversation")) { model.selectRoute(.conversation(binding.conversationID)) }
                                        .disabled(!sameAccount)
                                    Button(l10n("Revoke workflow session"), role: .destructive) { Task { await model.revokeWorkflowDirectSession(binding) } }
                                        .disabled(!sameAccount)
                                }
                            } else {
                                Text(l10n("Text-only · no background session consent")).font(.caption).foregroundStyle(.secondary)
                                Button(l10n("Review workflow session")) { sessionEdit = model.beginWorkflowDirectSessionEdit(workflow) }
                                    .disabled(workflow.agentID == nil)
                            }
                        }.padding(.top, 4)
                    } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(workflow.name)
                                Text(triggerSummary(workflow.trigger)).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Toggle(l10n("Enabled"), isOn: Binding(
                                get: { workflow.isEnabled },
                                set: { enabled in
                                    if let revision = model.workflowLibraryRevision {
                                        Task { await model.setWorkflowEnabled(id: workflow.id, enabled: enabled, expectedRevision: revision) }
                                    }
                                }
                            )).labelsHidden().accessibilityLabel(l10n("Enable \(workflow.name)"))
                                .disabled(model.workflowLibraryRevision == nil)
                        }
                    }
                    .accessibilityIdentifier("workflow-row-\(workflow.id)")
                }
            }
            Section(l10n("Run history")) {
                if model.workflowRuns.isEmpty {
                    Text(l10n("No workflow runs yet")).foregroundStyle(.secondary)
                }
                ForEach(model.workflowRuns) { run in
                    HStack(alignment: .top) {
                        Label(run.status == .waitingForReply ? l10n("Waiting for reply") : FiliconLocalization.string(run.status.rawValue.capitalized), systemImage: run.status == .succeeded ? "checkmark.circle" : "exclamationmark.circle")
                        VStack(alignment: .leading) {
                            Text(model.workflows.first(where: { $0.id == run.workflowID })?.name ?? run.workflowID)
                            Text(run.startedAt, style: .relative).font(.caption).foregroundStyle(.secondary)
                            if let failure = run.failure { Text(FiliconLocalization.message(failure)).font(.caption).foregroundStyle(.red).lineLimit(3) }
                        }
                        Spacer()
                        if run.status == .running {
                            Button(l10n("Cancel")) { Task { await model.cancelWorkflowRun(id: run.id) } }
                        } else {
                            Button(l10n("Replay")) { Task { await model.replayWorkflowRun(id: run.id) } }
                        }
                    }.accessibilityIdentifier("workflow-run-\(run.id.uuidString.lowercased())")
                }
            }
        }
        .formStyle(.grouped)
        .task { await model.reloadWorkflows() }
        .fileImporter(isPresented: $showingFileImporter, allowedContentTypes: [.plainText], allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls): if let url = urls.first { Task { _ = await model.importWorkflowFile(url) } }
            case .failure(let error): model.workflowError = error.localizedDescription
            }
        }
        .sheet(item: $editor) { draft in WorkflowEditorView(draft: draft) }
        .sheet(item: $sessionEdit) { edit in WorkflowDirectSessionView(edit: edit) }
    }

    private func triggerSummary(_ trigger: AgentWorkflowTrigger) -> String {
        switch trigger {
        case .manual: l10n("Manual")
        case .event(let event): l10n("Event · \(event)")
        case .schedule(let schedule): l10n("Schedule · \(schedule)")
        }
    }


}

/// Displays the entire immutable payload and its destination before granting one action.
struct WorkflowActionReviewCard: View {
    @Environment(\.locale) private var uiLocale
    let review: WorkflowActionPendingReview
    let isResolving: Bool
    let resolve: (Bool) -> Void

    var body: some View {
        let _ = uiLocale.identifier
        VStack(alignment: .leading, spacing: 8) {
            Text(review.plan.request.workflow?.name ?? review.plan.request.workflowID).font(.headline)
            LabeledContent(l10n("Workflow ID")) { Text(review.plan.request.workflowID).textSelection(.enabled) }
            LabeledContent(l10n("Run ID")) { Text(review.plan.request.runID.uuidString).textSelection(.enabled) }
            LabeledContent(l10n("Step"), value: String(review.plan.request.stepIndex + 1))
            LabeledContent(l10n("Trigger"), value: reviewOrigin(review.plan.request.origin))
            LabeledContent(l10n("Account")) { Text(review.plan.accountID).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
            LabeledContent(l10n("Agent ID")) { Text(review.plan.request.agentID?.uuidString ?? "").textSelection(.enabled) }
            if let conversationID = destinationID {
                LabeledContent(l10n("Conversation ID")) { Text(conversationID.uuidString).textSelection(.enabled) }
            }
            LabeledContent(l10n("Expires")) { Text(review.expiresAt, style: .time) }
            switch review.plan.payload {
            case .draft(_, let text):
                Text(l10n("Draft to save for review")).font(.subheadline.weight(.semibold))
                Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("workflow-action-draft-content")
                Text(l10n("This saves a separate draft. It does not send a message or replace your current draft."))
                    .font(.caption).foregroundStyle(.secondary)
            case .notification(let title, let body):
                Text(l10n("Notification title")).font(.subheadline.weight(.semibold))
                Text(title).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Text(l10n("Notification body")).font(.subheadline.weight(.semibold))
                Text(body).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("workflow-action-notification-content")
                Text(l10n("This submits a local notification; macOS notification settings control its presentation."))
                    .font(.caption).foregroundStyle(.secondary)
            case .transcriptNote(_, let text):
                Text(l10n("Note to append")).font(.subheadline.weight(.semibold))
                Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("workflow-action-note-content")
                Text(l10n("This adds a local note to the conversation. It does not send a message or add model instructions."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button(l10n("Deny")) { resolve(false) }
                Button(approvalTitle) { resolve(true) }
                    .buttonStyle(.borderedProminent)
            }.disabled(isResolving)
        }
        .padding(.vertical, 6)
        .accessibilityIdentifier("workflow-action-review-\(review.id)")
    }

    private var destinationID: UUID? {
        switch review.plan.payload {
        case .draft(let id, _), .transcriptNote(let id, _): id
        case .notification: nil
        }
    }

    private var approvalTitle: String {
        switch review.plan.payload {
        case .draft: l10n("Approve draft")
        case .notification: l10n("Approve notification")
        case .transcriptNote: l10n("Approve note")
        }
    }

    private func reviewOrigin(_ origin: AgentWorkflowRunOrigin) -> String {
        switch origin {
        case .manual: l10n("Manual")
        case .trigger(let value): value
        case .replay(let id): l10n("Replay") + " · " + id.uuidString
        }
    }
}

enum WorkflowTriggerDraft: String, CaseIterable, Identifiable {
    case manual = "Manual"
    case event = "Authenticated event"
    case schedule = "Schedule"
    var id: String { rawValue }
}

enum WorkflowEditorStepKind: String, Equatable {
    case prompt, action
}

/// A typed editor for the three host-supported actions. Unrecognised or
/// malformed saved payloads remain in the raw editor without being rewritten.
struct WorkflowActionFormDraft: Equatable {
    var action: AgentWorkflowAllowedAction
    var conversationID: UUID?
    var text = ""
    var title = ""
    var body = ""

    init(action: AgentWorkflowAllowedAction) { self.action = action }

    init?(name: String, payload: String) {
        guard let action = AgentWorkflowAllowedAction(rawValue: name),
              let parsed = try? AgentWorkflowActionPayload.parse(action: action, json: payload) else { return nil }
        self.init(action: action)
        switch parsed {
        case .draft(let id, let text), .transcriptNote(let id, let text):
            conversationID = id; self.text = text
        case .notification(let title, let body):
            self.title = title; self.body = body
        }
    }

    var encodedPayload: String {
        let fields: [String: String] = action == .notify
            ? ["title": title, "body": body]
            : ["conversation_id": conversationID?.uuidString ?? "", "text": text]
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    var isValid: Bool { (try? AgentWorkflowActionPayload.parse(action: action, json: encodedPayload)) != nil }
}

struct WorkflowEditorStepDraft: Identifiable, Equatable {
    let id: String
    let kind: WorkflowEditorStepKind
    var prompt: String
    var actionName: String
    var actionPayload: String
    var actionForm: WorkflowActionFormDraft?
    var showsRawActionEditor: Bool

    init(id: String, step: AgentWorkflowStep) {
        self.id = id
        switch step {
        case .prompt(let text):
            kind = .prompt; prompt = text; actionName = ""; actionPayload = ""; actionForm = nil; showsRawActionEditor = false
        case .action(let name, let payload):
            kind = .action; prompt = ""; actionName = name; actionPayload = payload
            actionForm = WorkflowActionFormDraft(name: name, payload: payload)
            showsRawActionEditor = actionForm == nil && (!name.isEmpty || !payload.isEmpty)
        }
    }

    mutating func setActionForm(_ form: WorkflowActionFormDraft) {
        actionForm = form
        showsRawActionEditor = false
        actionName = form.action.rawValue
        actionPayload = form.encodedPayload
    }

    mutating func useRawActionEditor() { actionForm = nil; showsRawActionEditor = true }
    mutating func useActionFormIfValid() {
        guard let form = WorkflowActionFormDraft(name: actionName, payload: actionPayload) else { return }
        actionForm = form; showsRawActionEditor = false
    }

    var step: AgentWorkflowStep {
        switch kind {
        case .prompt: .prompt(prompt)
        case .action: .action(name: actionName, payload: actionPayload)
        }
    }
}

/// The editor changes descriptive values and ordered recipe steps, not execution authority.
/// Fields not edited here remain from the original definition rather than a new workflow default.
struct WorkflowEditorDraft: Identifiable {
    let id = UUID()
    private var original: AgentWorkflow?
    let expectedRevision: UUID?
    var replacingID: String?
    var workflowID: String
    var agentID: UUID?
    var name: String
    var description: String
    var isEnabled: Bool
    var trigger: WorkflowTriggerDraft
    var triggerValue: String
    var steps: [WorkflowEditorStepDraft]
    var sourceReference: String

    static func new(defaultAgentID: UUID?) -> Self {
        .init(defaultAgentID: defaultAgentID)
    }

    init(workflow: AgentWorkflow, expectedRevision: UUID? = nil) {
        original = workflow
        self.expectedRevision = expectedRevision
        replacingID = workflow.id; workflowID = workflow.id; agentID = workflow.agentID
        name = workflow.name; description = workflow.description; isEnabled = workflow.isEnabled
        switch workflow.trigger {
        case .manual: trigger = .manual; triggerValue = ""
        case .event(let value): trigger = .event; triggerValue = value
        case .schedule(let value): trigger = .schedule; triggerValue = value
        }
        steps = workflow.steps.enumerated().map { .init(id: "step-\($0.offset)", step: $0.element) }
        sourceReference = workflow.sourceReference ?? ""
    }

    private init(defaultAgentID: UUID?) {
        expectedRevision = nil
        replacingID = nil; workflowID = ""; agentID = defaultAgentID
        name = ""; description = ""; isEnabled = true; trigger = .manual; triggerValue = ""
        steps = [.init(id: "step-0", step: .prompt(""))]; sourceReference = ""
    }

    func workflow(at date: Date) throws -> AgentWorkflow {
        let identifier = replacingID ?? (workflowID.isEmpty ? AgentWorkflow.slug(name) : workflowID)
        var result = original ?? AgentWorkflow(id: identifier, name: name, steps: [], createdAt: date)
        result.id = identifier; result.agentID = agentID; result.name = name; result.description = description
        result.isEnabled = isEnabled; result.updatedAt = date
        result.trigger = switch trigger {
        case .manual: .manual
        case .event: .event(triggerValue)
        case .schedule: .schedule(triggerValue)
        }
        result.steps = steps.map(\.step)
        result.sourceReference = sourceReference.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : sourceReference
        return try result.validated()
    }

    var isValid: Bool { agentID != nil && steps.allSatisfy { $0.actionForm?.isValid ?? true }
        && (try? workflow(at: .distantPast)) != nil }

    mutating func addStep(_ kind: WorkflowEditorStepKind, id: String = UUID().uuidString.lowercased()) {
        guard steps.count < AgentWorkflowLimits.maximumSteps, !steps.contains(where: { $0.id == id }) else { return }
        steps.append(.init(id: id, step: kind == .prompt ? .prompt("") : .action(name: "", payload: "")))
    }

    mutating func moveStep(id: String, offset: Int) {
        guard offset == -1 || offset == 1, let index = steps.firstIndex(where: { $0.id == id }),
              steps.indices.contains(index + offset) else { return }
        steps.swapAt(index, index + offset)
    }

    mutating func removeStep(id: String) {
        guard steps.count > 1 else { return }
        steps.removeAll { $0.id == id }
    }
}

struct WorkflowEditorView: View {
    @Environment(\.locale) private var uiLocale
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State var draft: WorkflowEditorDraft
    @State private var isSaving = false
    @State private var saveError: String?

    var body: some View {
        let _ = uiLocale.identifier
        VStack(spacing: 0) {
        Form {
          Section(l10n("Workflow")) {
            Picker(l10n("Agent"), selection: $draft.agentID) {
                Text(l10n("Choose…")).tag(nil as UUID?)
                ForEach(model.agents.filter { $0.archivedAt == nil }) { Text($0.name).tag(Optional($0.id)) }
            }
            TextField(l10n("Workflow ID"), text: $draft.workflowID).disabled(draft.replacingID != nil)
            TextField(l10n("Name"), text: $draft.name)
            TextField(l10n("Description"), text: $draft.description, axis: .vertical)
            Toggle(l10n("Enabled"), isOn: $draft.isEnabled)
            Picker(l10n("Trigger"), selection: $draft.trigger) {
                ForEach(WorkflowTriggerDraft.allCases) { Text(FiliconLocalization.string($0.rawValue)).tag($0) }
            }
            if draft.trigger != .manual {
                TextField(draft.trigger == .schedule ? l10n("Cron or @every expression") : l10n("connector:<uuid>:<kind>"), text: $draft.triggerValue)
                    .accessibilityLabel(l10n("Workflow trigger value"))
            }
          }
          ForEach($draft.steps) { $step in
            let number = (draft.steps.firstIndex { $0.id == step.id } ?? 0) + 1
            Section(step.kind == .prompt ? l10n("Prompt step \(number)") : l10n("Action step \(number) · \(step.actionName)")) {
                if step.kind == .prompt {
                    TextEditor(text: $step.prompt).frame(minHeight: 110)
                        .accessibilityLabel(l10n("Workflow prompt"))
                } else {
                    Menu(l10n("Choose an action")) {
                        Button(l10n("Create draft")) { step.setActionForm(.init(action: .createDraft)) }
                        Button(l10n("Add conversation note")) { step.setActionForm(.init(action: .appendTranscriptNote)) }
                        Button(l10n("Send local notification")) { step.setActionForm(.init(action: .notify)) }
                    }
                    Text(l10n("Choosing an action replaces this step's current action and content."))
                        .font(.caption).foregroundStyle(.secondary)
                    if let form = step.actionForm {
                        let formBinding = Binding<WorkflowActionFormDraft>(get: { step.actionForm ?? form },
                            set: { step.setActionForm($0) })
                        WorkflowActionFormView(form: formBinding, conversations: model.visibleConversations.filter {
                            $0.agentBinding?.accountID == (model.settings.accountScope ?? "local") && $0.agentBinding?.agentID == draft.agentID
                        })
                        Button(l10n("Edit advanced action")) { step.useRawActionEditor() }
                    } else if step.showsRawActionEditor {
                        TextField(l10n("Action name"), text: $step.actionName)
                        TextEditor(text: $step.actionPayload).frame(minHeight: 110)
                            .accessibilityLabel(l10n("Action payload"))
                        if WorkflowActionFormDraft(name: step.actionName, payload: step.actionPayload) != nil {
                            Button(l10n("Edit action details")) { step.useActionFormIfValid() }
                        }
                    } else {
                        Button(l10n("Edit advanced action")) { step.useRawActionEditor() }
                    }
                    if step.actionName == "create_draft", (try? AgentWorkflowActionPayload.parse(action: .createDraft, json: step.actionPayload)) == nil {
                        Text(l10n("Enter a valid conversation ID and nonempty draft text before running this action."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if step.actionName == "notify", (try? AgentWorkflowActionPayload.parse(action: .notify, json: step.actionPayload)) == nil {
                        Text(l10n("Enter a nonempty notification title and body before running this action."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if step.actionName == "append_transcript_note", (try? AgentWorkflowActionPayload.parse(action: .appendTranscriptNote, json: step.actionPayload)) == nil {
                        Text(l10n("Enter a valid conversation ID and nonempty note text before running this action."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                HStack {
                    Button { draft.moveStep(id: step.id, offset: -1) } label: { Image(systemName: "arrow.up") }
                        .accessibilityLabel(l10n("Move step up")).help(l10n("Move step up")).disabled(number == 1)
                    Button { draft.moveStep(id: step.id, offset: 1) } label: { Image(systemName: "arrow.down") }
                        .accessibilityLabel(l10n("Move step down")).help(l10n("Move step down")).disabled(number == draft.steps.count)
                    Spacer()
                    Button(l10n("Remove step"), role: .destructive) { draft.removeStep(id: step.id) }
                        .disabled(draft.steps.count == 1)
                }
            }.accessibilityIdentifier("workflow-editor-\(step.id)")
          }
          Section {
            HStack {
                Button(l10n("Add prompt step")) { draft.addStep(.prompt) }
                Button(l10n("Add action step")) { draft.addStep(.action) }
            }.disabled(draft.steps.count >= AgentWorkflowLimits.maximumSteps)
            TextField(l10n("Source reference"), text: $draft.sourceReference, axis: .vertical)
            Text(l10n("Editing preserves the ordered steps, source and enabled state. Changing the recipe requires reviewing its session consent again."))
                .font(.caption).foregroundStyle(.secondary)
            Text(l10n("Without reviewed session consent, prompt steps are text-only. Each workflow action requires separate approval."))
                .font(.caption).foregroundStyle(.secondary)
          }
          if let saveError {
            Section { Text(FiliconLocalization.message(saveError)).foregroundStyle(.red).textSelection(.enabled) }
          }
        }.formStyle(.grouped).disabled(isSaving)
        Divider()
        WorkflowEditorFooter(isSaving: isSaving, canSave: draft.isValid,
            saveButtonTapped: { Task { await saveButtonTapped() } }, cancelButtonTapped: { dismiss() })
            .frame(height: 56)
        }.frame(minWidth: 600, idealWidth: 640, maxWidth: 640, minHeight: 560, idealHeight: 760)
            .interactiveDismissDisabled(isSaving)
    }

    private func saveButtonTapped() async {
        guard draft.isValid, !isSaving else { return }
        isSaving = true; saveError = nil
        defer { isSaving = false }
        do {
            let workflow = try draft.workflow(at: .now)
            if draft.replacingID != nil && draft.expectedRevision == nil { throw AgentWorkflowError.concurrentUpdate }
            if await model.saveWorkflow(workflow, replacingID: draft.replacingID, expectedRevision: draft.expectedRevision) { dismiss() }
            else { saveError = model.workflowError ?? AgentWorkflowError.notFound.localizedDescription }
        } catch { saveError = error.localizedDescription }
    }
}

/// Edits only the exact fields represented by the supported action schema.
struct WorkflowActionFormView: View {
    @Binding var form: WorkflowActionFormDraft
    let conversations: [Conversation]

    var body: some View {
        switch form.action {
        case .createDraft, .appendTranscriptNote:
            Text(form.action == .createDraft ? l10n("Create draft") : l10n("Add conversation note"))
                .font(.headline)
            Picker(l10n("Conversation"), selection: $form.conversationID) {
                Text(l10n("Choose…")).tag(nil as UUID?)
                if let selected = form.conversationID, !conversations.contains(where: { $0.id == selected }) {
                    Text("\(l10n("Conversation unavailable")) · \(selected.uuidString)").tag(Optional(selected))
                }
                ForEach(conversations) { conversation in
                    Text("\(conversation.title) · \(conversation.id.uuidString)").tag(Optional(conversation.id))
                }
            }
            if let selected = form.conversationID, !conversations.contains(where: { $0.id == selected }) {
                Text(l10n("This conversation is not available for the selected agent."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(form.action == .createDraft ? l10n("Draft to save for review") : l10n("Note to append"))
            TextEditor(text: $form.text).frame(minHeight: 110)
                .accessibilityLabel(form.action == .createDraft ? l10n("Draft to save for review") : l10n("Note to append"))
        case .notify:
            Text(l10n("Send local notification")).font(.headline)
            TextField(l10n("Notification title"), text: $form.title)
            Text(l10n("Notification body"))
            TextEditor(text: $form.body).frame(minHeight: 110)
                .accessibilityLabel(l10n("Notification body"))
        }
    }
}

/// Native controls keep the persistent footer keyboard-accessible while the recipe scrolls.
/// The parent still validates and saves the complete draft through AppModel.
struct WorkflowEditorFooter: NSViewRepresentable {
    var isSaving: Bool
    var canSave: Bool
    var saveButtonTapped: () -> Void
    var cancelButtonTapped: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSView {
        let view = WorkflowEditorFooterControls()
        view.save.target = context.coordinator; view.save.action = #selector(Coordinator.saveButtonTapped)
        view.cancel.target = context.coordinator; view.cancel.action = #selector(Coordinator.cancelButtonTapped)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        guard let view = view as? WorkflowEditorFooterControls else { return }
        context.coordinator.parent = self
        view.save.title = l10n("Save"); view.cancel.title = l10n("Cancel")
        view.save.isEnabled = canSave && !isSaving; view.cancel.isEnabled = !isSaving
        view.progress.isHidden = !isSaving
        if isSaving { view.progress.startAnimation(nil) } else { view.progress.stopAnimation(nil) }
    }

    @MainActor final class Coordinator: NSObject {
        var parent: WorkflowEditorFooter
        init(_ parent: WorkflowEditorFooter) { self.parent = parent }
        @objc func saveButtonTapped() { if parent.canSave && !parent.isSaving { parent.saveButtonTapped() } }
        @objc func cancelButtonTapped() { if !parent.isSaving { parent.cancelButtonTapped() } }
    }
}

@MainActor private final class WorkflowEditorFooterControls: NSView {
    let save = NSButton(title: "", target: nil, action: nil)
    let cancel = NSButton(title: "", target: nil, action: nil)
    let progress = NSProgressIndicator()

    init() {
        super.init(frame: .zero)
        clipsToBounds = true
        save.bezelStyle = .rounded; save.keyEquivalent = "\r"
        cancel.bezelStyle = .rounded; cancel.keyEquivalent = "\u{1b}"
        progress.style = .spinning; progress.controlSize = .small; progress.isDisplayedWhenStopped = false
        for child in [save, cancel, progress] {
            child.translatesAutoresizingMaskIntoConstraints = false; addSubview(child)
        }
        NSLayoutConstraint.activate([
            cancel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            cancel.centerYAnchor.constraint(equalTo: centerYAnchor),
            save.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            save.centerYAnchor.constraint(equalTo: centerYAnchor),
            progress.trailingAnchor.constraint(equalTo: save.leadingAnchor, constant: -12),
            progress.centerYAnchor.constraint(equalTo: centerYAnchor),
            progress.widthAnchor.constraint(equalToConstant: 16), progress.heightAnchor.constraint(equalToConstant: 16)
        ])
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 56) }

    override func draw(_ dirtyRect: NSRect) { NSColor.windowBackgroundColor.setFill(); dirtyRect.intersection(bounds).fill() }
}
