import SwiftUI

struct WikiVibeAgentInstallView: View {
    @ObservedObject var auth: WikiVibeAuthCoordinator
    @ObservedObject var model: WikiVibeKeysController
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let canInstall = !model.isBusy && model.selectedKey?.isUsable == true && WikiVibeAgentService.nodeURL != nil
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if let key = model.selectedKey {
                    Label(key.displayName.isEmpty ? L10n.t("Key #\(key.id)") : key.displayName, systemImage: "key")
                        .font(.caption).lineLimit(1).truncationMode(.middle)
                } else {
                    Text(L10n.t("Choose an API key")).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Button { model.refreshInstallations() } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel(L10n.t("Refresh"))
            }
            ForEach(WikiVibeAgent.allCases) { agent in
                let installed = model.installedAgents.contains(agent)
                let supported = agent.supports(model.selectedKey?.protocols)
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(agent.title).font(.callout.weight(.medium))
                        Text(installed ? L10n.t("Installed") : L10n.t("Not installed"))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if supported {
                        Button(installed ? L10n.t("Configure with selected key…") : L10n.t("Install and configure…")) {
                            Task { await model.prepare(auth: auth, installing: agent) }
                        }
                        .disabled(!canInstall)
                        .accessibilityIdentifier("agents.install.\(agent.rawValue)")
                    } else {
                        Text(L10n.t("Protocol not allowed")).font(.caption2).foregroundStyle(AccountControlPalette.ink(.warning, colorScheme))
                    }
                    Link(destination: agent.homepage) { Image(systemName: "arrow.up.right.square") }
                        .accountLink(colorScheme)
                        .accessibilityLabel(L10n.t("Official installation instructions") + ": " + agent.title)
                        .help(L10n.t("Official installation instructions"))
                }
                .padding(8)
                .background(AccountControlPalette.surface(colorScheme), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(.top, 6)
        .buttonStyle(SettingsButtonStyle(compact: true, dashboard: true))
        .accessibilityIdentifier("agents.install.panel")
        .onAppear { model.refreshInstallations() }
    }
}
