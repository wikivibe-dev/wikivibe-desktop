import SwiftUI

struct WikiVibeAPIKeysView: View {
    @ObservedObject var auth: WikiVibeAuthCoordinator
    @ObservedObject var model: WikiVibeKeysController
    @Environment(\.colorScheme) private var colorScheme
    @State private var choosingModels = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if auth.account == nil {
                Text(L10n.t("Sign in to load API keys from your account.")).foregroundStyle(.secondary)
            } else {
                if let message = model.installationMessage {
                    HStack { ProgressView().controlSize(.small); Text(message).font(.callout) }
                        .accessibilityIdentifier("agents.install.progress")
                }
                if let error = model.error {
                    Text(error).font(.callout).foregroundStyle(AccountControlPalette.ink(.failure, colorScheme)).textSelection(.enabled)
                        .accessibilityIdentifier("keys.error")
                }
                if let report = model.preview, !model.isRestoring, model.installationAgent == nil {
                    stepHeader(L10n.t("Review installation"), step: 3)
                    review(report)
                    confirmationButtons(report)
                } else if choosingModels && !model.models.isEmpty {
                    stepHeader(L10n.t("Choose models"), step: 2)
                    modelSelection
                } else {
                    if let result = model.result { resultView(result) }
                    stepHeader(L10n.t("Model installation"), step: 1)
                    keyControls
                    agentControls
                    DisclosureGroup(L10n.t("Install a new agent")) {
                        WikiVibeAgentInstallView(auth: auth, model: model)
                    }
                    DisclosureGroup(L10n.t("Advanced and backups")) { advancedControls }
                }
            }
        }
        .disabled(model.isBusy)
        .buttonStyle(SettingsButtonStyle(dashboard: true))
        .onChange(of: model.models.isEmpty) { if model.models.isEmpty { choosingModels = false } }
        .sheet(item: Binding(get: {
            model.isRestoring || model.installationAgent != nil ? model.preview : nil
        }, set: { report in
            if report == nil && (model.isRestoring || model.installationAgent != nil) { model.cancelPreview() }
        })) { report in
            VStack(alignment: .leading, spacing: 12) {
                Text(model.isRestoring ? L10n.t("Restore agent configurations") : L10n.t("Install and configure"))
                    .font(.headline)
                ScrollView { review(report) }
                confirmationButtons(report)
            }
            .padding(16)
            .frame(width: 420, height: 370)
            .presentationBackground(AccountControlPalette.panel(colorScheme))
            .buttonStyle(SettingsButtonStyle(dashboard: true))
        }
    }

    private func stepHeader(_ title: String, step: Int) -> some View {
        VStack(spacing: 6) {
            HStack {
                Text(title).font(.headline)
                Spacer(minLength: 4)
                if model.isBusy && model.installationMessage == nil { ProgressView().controlSize(.small) }
                if step > 1 {
                    Button {
                        model.cancelPreview()
                        choosingModels = step == 3
                    } label: {
                        Label(L10n.t("Back"), systemImage: "arrow.left")
                    }
                    .accountLink(colorScheme)
                    .accessibilityIdentifier("keys.back")
                }
                Text(L10n.t("Step \(step) of 3")).font(.caption).foregroundStyle(.secondary)
            }
            ProgressView(value: Double(step), total: 3).progressViewStyle(.linear).tint(AccountControlPalette.accent)
        }
    }

    private func keyTitle(_ key: WikiVibeAccountKey) -> String {
        let name = key.displayName
        return name.isEmpty ? L10n.t("Key #\(key.id)") : name
    }

    private var keyControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L10n.t("WikiVibe key")).font(.subheadline.weight(.semibold))
                Picker(L10n.t("Account keys"), selection: Binding(get: { model.scope }, set: { scope in
                    Task { await model.changeScope(scope, auth: auth) }
                })) {
                    Text(KeyScope.personal.title).tag(KeyScope.personal)
                    Text(KeyScope.team.title).tag(KeyScope.team)
                }.pickerStyle(.segmented).labelsHidden()
                Button { Task { await model.load(auth: auth) } } label: { Image(systemName: "arrow.clockwise") }
                    .help(L10n.t("Reload API keys"))
                    .buttonStyle(SettingsButtonStyle(compact: true, dashboard: true))
                    .accessibilityLabel(L10n.t("Reload API keys"))
                    .accessibilityIdentifier("keys.reload")
            }
            if model.hasLoaded && model.keys.isEmpty {
                Text(L10n.t("No API keys were found. Create a key in the WikiVibe panel, then reload."))
                    .font(.caption).foregroundStyle(.secondary)
                Link(L10n.t("Open WikiVibe panel"), destination: WikiVibeAuthContract.api.appendingPathComponent("keys"))
                    .accountLink(colorScheme)
            } else {
                AetherSelectionMenu(L10n.t("API key"), selection: $model.selectedKeyID,
                                    options: [nil] + model.keys.map { Optional($0.id) }, accent: .purple,
                                    identifier: "keys.selection", title: { id in
                    guard let id, let key = model.keys.first(where: { $0.id == id }) else { return L10n.t("Choose an API key") }
                    return keyTitle(key)
                }, enabled: { id in id == nil || model.keys.first(where: { $0.id == id })?.isUsable == true })
                .disabled(model.keys.isEmpty)
                if let key = model.selectedKey, !key.isUsable {
                    Text(L10n.t("This key is inactive, expired, or unavailable."))
                        .font(.caption).foregroundStyle(AccountControlPalette.ink(.warning, colorScheme))
                }
            }
        }
    }

    private var agentControls: some View {
        let supported = WikiVibeAgent.allCases.filter { $0.supports(model.selectedKey?.protocols) }
        let allSelected = !supported.isEmpty && model.agents.isSuperset(of: supported)
        return VStack(alignment: .leading, spacing: 8) {
            selectionHeader(L10n.t("Where should models be added?"), allSelected: allSelected) {
                model.agents = allSelected ? [] : Set(supported)
            }.disabled(supported.isEmpty)
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                ForEach(WikiVibeAgent.allCases) { agent in
                    let allowed = supported.contains(agent)
                    Toggle(isOn: Binding(get: { model.agents.contains(agent) && allowed }, set: { selected in
                        if selected { model.agents.insert(agent) } else { model.agents.remove(agent) }
                    })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(agent.title).font(.callout.weight(.medium))
                            if !allowed { Text(L10n.t("Protocol not allowed")).font(.caption2).foregroundStyle(.secondary) }
                        }
                    }
                    .toggleStyle(AetherCheckboxStyle())
                    .accessibilityIdentifier("keys.agent.\(agent.rawValue)")
                    .disabled(!allowed)
                }
            }
            if WikiVibeAgentService.nodeURL == nil {
                Text(WikiVibeKeysError.nodeMissing.localizedDescription).font(.caption).foregroundStyle(.secondary)
            }
            nextButton(L10n.t("Choose models")) {
                Task {
                    await model.loadModels(auth: auth)
                    choosingModels = model.error == nil && !model.models.isEmpty
                }
            }
            .accessibilityIdentifier("keys.loadModels")
            .disabled(model.selectedKey?.isUsable != true || model.effectiveAgents.isEmpty)
        }
    }

    private func selectionHeader(_ title: String, allSelected: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            Text(title).font(.subheadline.weight(.semibold))
            Spacer(minLength: 4)
            Button(allSelected ? L10n.t("Clear selection") : L10n.t("Select all"), action: action)
                .accountLink(colorScheme).font(.callout)
        }
    }

    private func nextButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                Image(systemName: "arrow.right")
            }.frame(maxWidth: .infinity)
        }
        .buttonStyle(SettingsButtonStyle(kind: .prominent, dashboard: true))
    }

    private var advancedControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.hasLoaded && !model.keys.isEmpty {
                Text(L10n.t("API keys loaded: \(model.keys.count)")).accessibilityIdentifier("keys.loaded")
            }
            if let key = model.selectedKey {
                if let protocols = key.protocols {
                    Text(L10n.t("Allowed protocols: \(protocols.joined(separator: ", "))"))
                } else {
                    Text(L10n.t("This key does not report protocol restrictions. Compatibility must be checked in the agent."))
                }
            }
            AetherSelectionMenu(L10n.t("API base URL"), selection: $model.gateway,
                                options: WikiVibeGateway.allCases, accent: .purple,
                                identifier: "keys.gateway", title: { $0.rawValue })
            if model.effectiveAgents.contains(.opencode) {
                Toggle(L10n.t("Combine identical WikiVibe routes in OpenCode"), isOn: $model.mergeOpenCodeRoutes)
                    .toggleStyle(AetherCheckboxStyle())
                if model.mergeOpenCodeRoutes {
                    Text(L10n.t("Review aliases before removal. References in projects or other files are not changed."))
                }
            }
            Divider()
            if !model.agents.isEmpty {
                Text(L10n.t("Agents") + ": " + WikiVibeAgent.allCases.filter { model.agents.contains($0) }.map(\.title).joined(separator: ", "))
            }
            Button(L10n.t("Preview restoring agent backups…")) {
                Task { await model.prepare(auth: auth, restore: true) }
            }
            .accessibilityIdentifier("keys.restore")
            .disabled(model.agents.isEmpty || WikiVibeAgentService.nodeURL == nil)
        }
        .font(.caption)
        .padding(.top, 6)
    }

    private var modelSelection: some View {
        let allSelected = model.selectedModels.count == model.models.count
        return VStack(alignment: .leading, spacing: 8) {
            if let key = model.selectedKey {
                Text(keyTitle(key) + " · " + model.effectiveAgents.map(\.title).joined(separator: ", "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            selectionHeader(L10n.t("Available models: \(model.models.count)"), allSelected: allSelected) {
                model.selectModels(allSelected ? [] : Set(model.models.map(\.id)))
            }
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 175))], spacing: 6) {
                    ForEach(model.models, id: \.id) { item in
                        Toggle(item.id, isOn: Binding(get: { model.selectedModels.contains(item.id) }, set: { enabled in
                            var ids = model.selectedModels
                            if enabled { ids.insert(item.id) } else { ids.remove(item.id) }
                            model.selectModels(ids)
                        }))
                        .toggleStyle(AetherCheckboxStyle()).font(.caption.monospaced())
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }.frame(height: 208)
            Text(L10n.t("Selected") + ": \(model.selectedModels.count) / \(model.models.count)")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            if !allSelected {
                Text(L10n.t("Only selected models will remain in the managed WikiVibe catalog."))
                    .font(.caption).foregroundStyle(AccountControlPalette.ink(.warning, colorScheme))
            }
            nextButton(L10n.t("Review changes")) { Task { await model.prepare(auth: auth) } }
                .accessibilityIdentifier("keys.preview")
                .disabled(!model.canPreview || WikiVibeAgentService.nodeURL == nil)
        }
    }

    private func review(_ report: WikiVibeAgentReport) -> some View {
        let targets = WikiVibeAgent.allCases.filter { agent in
            report.changes?.contains { $0.agentId == agent.rawValue } == true
        }
        return VStack(alignment: .leading, spacing: 8) {
            if !model.isRestoring {
                if let key = model.selectedKey {
                    Text(keyTitle(key) + " · " + model.scope.title).fontWeight(.medium)
                }
                Text(model.gateway.rawValue).font(.caption.monospaced()).foregroundStyle(.secondary)
                if let agent = model.installationAgent {
                    Label(agent.title, systemImage: "terminal").font(.headline)
                    Text(agent.installCommand).font(.caption.monospaced())
                    Text(L10n.t("The third-party installer does not receive your API key."))
                        .foregroundStyle(AccountControlPalette.ink(.warning, colorScheme))
                }
                if !targets.isEmpty {
                    Text(targets.map(\.title).joined(separator: ", ")).fontWeight(.semibold)
                }
                selectedModelSummary
                catalogChanges(report)
            }
            if report.changes?.isEmpty != false {
                Text(L10n.t("No files can be changed for this selection.")).foregroundStyle(.secondary)
            } else if model.isRestoring {
                fileRows(report)
                Text(L10n.t("Restore returns the original files, or removes files created by WikiVibe. Files edited after applying are not overwritten."))
            } else {
                DisclosureGroup(L10n.t("Files to change")) { fileRows(report) }
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.t("The API key is stored in plain text. Backups may contain secrets."))
                    if targets.contains(.codex) {
                        Text(L10n.t("Codex: text models make WikiVibe the default provider and clear the active profile."))
                    }
                    if targets.contains(.claude) {
                        Text(L10n.t("Claude Code: replaces the global Anthropic gateway and token."))
                    }
                }
                .foregroundStyle(AccountControlPalette.ink(.warning, colorScheme))
            }
            if (report.changes?.count ?? 0) > 1 {
                Text(L10n.t("If a file fails, earlier changes remain."))
            }
            failures(report)
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)
    }

    private var selectedModelSummary: some View {
        let selected = model.models.filter { model.selectedModels.contains($0.id) }
        return VStack(alignment: .leading, spacing: 4) {
            Text(L10n.t("Selected models: \(selected.count)")).fontWeight(.medium)
            ForEach(selected.prefix(3), id: \.id) { item in selectedModelRow(item) }
            if selected.count > 3 {
                DisclosureGroup(L10n.t("Show \(selected.count - 3) more")) {
                    ForEach(selected.dropFirst(3), id: \.id) { item in selectedModelRow(item) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(AccountControlPalette.surface(colorScheme), in: RoundedRectangle(cornerRadius: 10))
    }

    private func selectedModelRow(_ item: WikiVibeModel) -> some View {
        HStack {
            Text(item.id)
            Spacer(minLength: 4)
            if let context = model.contextWindows[item.id] {
                Text(WikiVibeKeysController.contextLabel(context)).foregroundStyle(.secondary)
            }
        }
        .font(.caption.monospaced())
    }

    private func confirmationButtons(_ report: WikiVibeAgentReport) -> some View {
        let title = model.isRestoring ? L10n.t("Confirm restore") : model.installationAgent != nil
            ? L10n.t("Install and configure") : L10n.t("Install models in agents")
        return HStack {
            Button(L10n.t("Cancel")) {
                model.cancelPreview()
                choosingModels = false
            }
            .keyboardShortcut(.cancelAction)
            Spacer(minLength: 0)
            Button(title) {
                Task {
                    guard let stamp = report.fingerprint, model.preview?.fingerprint == stamp else { return }
                    choosingModels = false
                    await model.apply(auth: auth)
                }
            }
            .buttonStyle(SettingsButtonStyle(kind: .prominent, dashboard: true))
            .accessibilityIdentifier("keys.confirm")
            .disabled(report.changes?.isEmpty != false || report.fingerprint == nil || model.isBusy)
        }
    }

    private func catalogChanges(_ report: WikiVibeAgentReport) -> some View {
        ForEach(report.catalogs ?? []) { change in
            VStack(alignment: .leading, spacing: 4) {
                DisclosureGroup {
                    modelChanges(L10n.t("Added models"), ids: change.added)
                    modelChanges(L10n.t("Removed models"), ids: change.removed)
                    modelChanges(L10n.t("Changed models"), ids: change.changed)
                } label: {
                    HStack {
                        Text(WikiVibeAgent(rawValue: change.agentId)?.title ?? change.agentId).bold()
                        Spacer(minLength: 4)
                        if change.added.isEmpty && change.removed.isEmpty && change.changed.isEmpty {
                            Text(L10n.t("No model changes")).foregroundStyle(.secondary)
                        } else {
                            Text("+\(change.added.count)  −\(change.removed.count)  ~\(change.changed.count)").monospacedDigit()
                        }
                    }
                }
                if !change.staleSelections.isEmpty {
                    Text(L10n.t("Some selected models are no longer in this catalog. Review the selections below."))
                        .foregroundStyle(AccountControlPalette.ink(.warning, colorScheme))
                    Text(change.staleSelections.joined(separator: ", ")).font(.caption.monospaced())
                }
                if let route = change.keptRoute {
                    Text(L10n.t("OpenCode route to keep: \(route)"))
                    modelChanges(L10n.t("OpenCode aliases to remove"), ids: change.mergedRoutes)
                }
            }
        }
    }

    private func modelChanges(_ label: String, ids: [String]) -> some View {
        DisclosureGroup("\(label): \(ids.count)") {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(ids, id: \.self) { Text($0).font(.caption.monospaced()) }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func fileRows(_ report: WikiVibeAgentReport) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(report.changes ?? []) { change in
                VStack(alignment: .leading, spacing: 2) {
                    Text(WikiVibeAgent(rawValue: change.agentId)?.title ?? change.agentId).font(.caption.bold())
                    Text(change.displayPath).font(.caption.monospaced()).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
    private func failures(_ report: WikiVibeAgentReport) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array((report.failures ?? []).enumerated()), id: \.offset) { _, failure in
                Text("\(WikiVibeAgent(rawValue: failure.agentId)?.title ?? failure.agentId): \(failure.message)")
                    .foregroundStyle(AccountControlPalette.ink(.failure, colorScheme)).font(.caption)
            }
        }
    }
    private func resultView(_ report: WikiVibeAgentReport) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(report.failures?.isEmpty == false ? L10n.t("Some operations failed. Review changed files and errors below.") : L10n.t("Agent configuration files updated. Start a new agent session."))
                .font(.callout.weight(.medium))
            fileRows(report)
            failures(report)
        }
        .accessibilityIdentifier("keys.result")
    }
}

struct WikiVibeModelContextsView: View {
    @ObservedObject var model: WikiVibeKeysController

    var body: some View {
        DisclosureGroup(L10n.t("Model context windows")) { contextControls }
            .disabled(model.isBusy || model.preview != nil)
    }

    private var contextControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.t("Choose a local budget. No override restores the baseline for unchanged managed files; later manual context edits are kept. This does not increase server capacity."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ForEach(model.models, id: \.id) { item in
                WikiVibeModelContextRow(item: item, contextWindow: Binding(
                    get: { model.contextWindows[item.id] },
                    set: { model.contextWindows[item.id] = $0 }
                ))
            }
            Text(L10n.t("Sources checked 2026-10-17. Provider limits do not confirm gateway capacity. Output and agent headroom reduce usable input."))
                .font(.caption2).foregroundStyle(.secondary)
            Text(L10n.t("Context overrides apply to Codex, OpenCode and oh-my-pi only. Claude Code is not changed. Existing global or extended-context settings can take precedence."))
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
