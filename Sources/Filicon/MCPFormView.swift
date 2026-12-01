import SwiftUI
import Observation
import FiliconMCP

@MainActor @Observable final class MCPFormDraft {
    let form: MCPElicitationForm
    var values: [String: MCPJSONValue]
    var numericDrafts: [String: String]
    var showValidationError = false

    init(form: MCPElicitationForm) {
        self.form = form; values = form.defaults
        numericDrafts = form.defaults.compactMapValues { value in
            guard case .number(let number) = value else { return nil }
            return String(number)
        }
    }
    func clear(_ name: String) { values.removeValue(forKey: name); numericDrafts.removeValue(forKey: name) }
    func setText(_ value: String, for name: String) { values[name] = .string(value) }
    func setNumber(_ value: String, for name: String) {
        numericDrafts[name] = value
        if value.isEmpty { values.removeValue(forKey: name) }
        else if let number = Double(value), number.isFinite { values[name] = .number(number) }
        else { values[name] = .string(value) }
    }
    func setBoolean(_ value: Bool?, for name: String) {
        if let value { values[name] = .bool(value) } else { values.removeValue(forKey: name) }
    }
    func setChoice(_ value: String?, for name: String) {
        if let value { values[name] = .string(value) } else { values.removeValue(forKey: name) }
    }
    func setSelections(_ selected: Set<String>, choices: [MCPElicitationForm.Choice], for name: String) {
        values[name] = .array(choices.filter { selected.contains($0.value) }.map { .string($0.value) })
    }
    func submit() -> AppMCPFormResolution? {
        do { _ = try form.validate(values); showValidationError = false; return .submit(values) }
        catch { showValidationError = true; return nil }
    }
}

struct MCPFormCard: View {
    @Environment(\.locale) private var uiLocale
    let presentation: MCPFormPresentation
    let onResolve: (AppMCPFormResolution) -> Void
    @State private var draft: MCPFormDraft

    init(presentation: MCPFormPresentation, onResolve: @escaping (AppMCPFormResolution) -> Void) {
        self.presentation = presentation
        self.onResolve = onResolve
        _draft = State(initialValue: MCPFormDraft(form: presentation.form))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(localized("MCP server request"), systemImage: "person.text.rectangle").font(.headline)
            Text(verbatim: "\(presentation.serverName) · \(presentation.accountName)").fontWeight(.medium)
            Text(verbatim: presentation.target.serverIdentifier).font(.caption.monospaced()).foregroundStyle(.secondary)
            Text(verbatim: presentation.target.toolName).font(.callout.monospaced())
            Text(verbatim: presentation.argumentsSummary).font(.caption.monospaced()).textSelection(.enabled)
            Text(verbatim: presentation.urlRequest?.message ?? presentation.form.message).textSelection(.enabled)
            if presentation.isLegacyStdioScopeInferred {
                Text(localized(presentation.target.toolName == "resources/read"
                    ? "The server sent this request while the resource was being read. Its connection to this specific read cannot be verified."
                    : "The server sent this request while the tool was running. Its connection to this specific call cannot be verified."))
                    .font(.caption).foregroundStyle(.primary)
            }
            if let request = presentation.urlRequest {
                Text(localized("Website requested by this server"))
                    .font(.caption).foregroundStyle(.secondary)
                Text(verbatim: request.host).font(.callout.monospaced().bold()).textSelection(.enabled)
                ScrollView([.horizontal, .vertical]) {
                    Text(verbatim: request.originalURL).font(.caption.monospaced()).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 110)
                Text(localized("Review the full address before opening it. The page opens in your browser; Filicon cannot verify whether the interaction succeeds."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if presentation.retriesOriginalRequest {
                    Text(localized("After the required steps, continuing will retry the original request. Verify the external step before continuing."))
                        .font(.caption).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                }
                if presentation.urlOpened && presentation.serverReportedCompletion {
                    Text(localized("The server reports this step is complete. Verify it before continuing."))
                        .font(.caption).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                }
                if request.host.lowercased().contains("xn--") {
                    Text(localized("This address contains an internationalized domain. Check it carefully."))
                        .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                ViewThatFits(in: .horizontal) {
                    urlButtons(horizontal: true)
                    urlButtons(horizontal: false)
                }
            } else {
              Text(localized("This information will be sent to the server. Do not enter passwords, access tokens, or payment credentials."))
                  .font(.caption).foregroundStyle(.secondary)
              ForEach(presentation.form.fields) { field in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(verbatim: field.title).fontWeight(.medium)
                        if field.required { Text(localized("Required")).font(.caption).foregroundStyle(.secondary) }
                        Spacer()
                        if !field.required, draft.values[field.name] != nil {
                            Button(localized("Clear")) { draft.clear(field.name) }
                        }
                    }
                    if let description = field.description { Text(verbatim: description).font(.caption).foregroundStyle(.secondary) }
                    fieldInput(field)
                }
              }
              if draft.showValidationError {
                Text(localized("Check the requested fields and try again.")).font(.caption).foregroundStyle(.red)
              }
              ViewThatFits(in: .horizontal) {
                buttons(horizontal: true)
                buttons(horizontal: false)
              }
            }
            Text(FiliconLocalization.render(.init(key: "Expires {0}", arguments: [presentation.expiresAt.formatted(.dateTime.hour().minute().locale(uiLocale))]), language: uiLocale.identifier))
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(10).background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
    }

    private func urlButtons(horizontal: Bool) -> some View {
        let layout = horizontal ? AnyLayout(HStackLayout()) : AnyLayout(VStackLayout(alignment: .leading))
        return layout {
            if presentation.urlOpened {
                Button(localized("Continue after finishing")) { onResolve(.continueURL) }
            } else {
                Button(localized("Open in browser")) { onResolve(.openURL) }
            }
            Button(localized("Decline")) { onResolve(.decline) }
            Button(localized("Cancel")) { onResolve(.cancel) }
        }
    }

    @ViewBuilder
    private func fieldInput(_ field: MCPElicitationForm.Field) -> some View {
        switch field.kind {
        case .string:
            TextField(field.title, text: Binding(
                get: { draft.values[field.name]?.stringValue ?? "" },
                set: { draft.setText($0, for: field.name) }))
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(Text(verbatim: field.title))
        case .number:
            TextField(field.title, text: Binding(
                get: { draft.numericDrafts[field.name] ?? "" },
                set: { draft.setNumber($0, for: field.name) }))
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(Text(verbatim: field.title))
        case .boolean:
            Picker(field.title, selection: Binding(
                get: { draft.values[field.name]?.boolValue.map { $0 ? 1 : 2 } ?? 0 },
                set: { value in draft.setBoolean(value == 0 ? nil : value == 1, for: field.name) })) {
                    Text(localized("Select an option")).tag(0)
                    Text(localized("Yes")).tag(1)
                    Text(localized("No")).tag(2)
                }
                .labelsHidden()
                .accessibilityLabel(Text(verbatim: field.title))
        case let .choice(choices, multiple, _, _, _):
            if multiple {
                ForEach(choices, id: \.value) { choice in
                    Toggle(isOn: Binding(
                        get: { selected(field).contains(choice.value) },
                        set: { enabled in
                            var values = selected(field)
                            if enabled { values.insert(choice.value) } else { values.remove(choice.value) }
                            draft.setSelections(values, choices: choices, for: field.name)
                        })) { Text(verbatim: choice.title) }
                }
            } else {
                Picker(field.title, selection: Binding<String?>(
                    get: { draft.values[field.name]?.stringValue },
                    set: { draft.setChoice($0, for: field.name) })) {
                        Text(localized("Select an option")).tag(Optional<String>.none)
                        ForEach(choices, id: \.value) { choice in Text(verbatim: choice.title).tag(Optional(choice.value)) }
                    }
                    .labelsHidden()
                    .accessibilityLabel(Text(verbatim: field.title))
            }
        }
    }

    private func selected(_ field: MCPElicitationForm.Field) -> Set<String> {
        Set(draft.values[field.name]?.arrayValue?.compactMap(\.stringValue) ?? [])
    }

    private func buttons(horizontal: Bool) -> some View {
        let layout = horizontal ? AnyLayout(HStackLayout()) : AnyLayout(VStackLayout(alignment: .leading))
        return layout {
            Button(localized("Send answer")) {
                if let resolution = draft.submit() { onResolve(resolution) }
            }
            Button(localized("Decline")) { onResolve(.decline) }
            Button(localized("Cancel")) { onResolve(.cancel) }
        }
    }

    private func localized(_ key: String) -> String { FiliconLocalization.string(key, language: uiLocale.identifier) }
}
