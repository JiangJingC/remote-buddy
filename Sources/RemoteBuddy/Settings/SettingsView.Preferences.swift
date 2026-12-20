import AppKit
import Combine
import CoreBluetooth
import SwiftUI
import UniformTypeIdentifiers

extension SettingsView {
    var generalPage: some View {
        settingsPage {
            PageHeader(title: localization.text("settings.section.general"))
        } content: {
            VStack(alignment: .leading, spacing: 12) {
                Text(localization.text("settings.overview.title"))
                    .font(.title3.weight(.semibold))
                let overview = overviewState
                HStack(spacing: 10) {
                    overviewCard(titleKey: "settings.section.permissions", status: overview.permissionsSummary(using: localization), ready: overview.permissionsReady, section: .permissions)
                    overviewCard(
                        titleKey: "settings.overview.remote", status: overview.remoteSummary(using: localization),
                        ready: overview.remoteReady,
                        optional: [.sleeping, .waitingForWake, .connecting].contains(overview.remoteOverviewStatus),
                        section: .connection
                    )
                    overviewCard(titleKey: "settings.overview.integration", status: overview.integrationSummary(using: localization), ready: overview.integrationReady, optional: !overview.integrationMissing, section: .integration)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.bottom, 6)

            GlassPanel {
                HStack(spacing: 18) {
                    Image(systemName: "wand.and.stars").font(.title2)
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(localization.text("about.preferences.restart_onboarding")).font(.headline)
                        Text(localization.text("about.preferences.restart_onboarding_help"))
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Button(localization.text("about.preferences.restart_onboarding_action")) {
                        settings.restartOnboarding()
                    }
                    .compatibilityButtonStyle(.prominent)
                    .controlSize(.large)
                }
            }
            .padding(.bottom, 12)

            GeneralAppTipsSection(defaults: settings.defaults)
                .padding(.bottom, 18)

            GeneralPreferencesSectionsView(
                settings: settings,
                loginItemService: loginItemService,
                entryPointActions: entryPointActions
            )

        }
    }

    var overviewState: SettingsOverviewState {
        SettingsOverviewState(
            bluetoothGranted: bluetoothAuthorization == .allowedAlways,
            inputMonitoringGranted: inputMonitoringGranted,
            accessibilityGranted: accessibilityGranted,
            postEventAccessGranted: postEventAccessGranted,
            audioDevices: model.audioDevices, profiles: settings.remoteDeviceProfiles,
            connectedIDs: model.connectedRemoteProfileIDs,
            remoteConnectionStates: model.remoteConnectionStates,
            integrationTool: settings.onboardingVoiceTool,
            integrationAvailability: integrationToolAvailability,
            remoteName: remoteDisplayName
        )
    }

    private func overviewCard(titleKey: String, status: String, ready: Bool, optional: Bool = false, section: SettingsSection) -> some View {
        let readyTint = colorScheme == .dark ? Color.green : Color(red: 0.08, green: 0.48, blue: 0.20)
        let warningTint = colorScheme == .dark ? Color.orange : Color(red: 0.78, green: 0.38, blue: 0.0)
        let tint: Color = ready ? readyTint : (optional ? .secondary : warningTint)
        return Button {
            selectSection(section)
        } label: {
            VStack(spacing: 6) {
                Image(systemName: section.systemImage)
                    .font(.system(size: 23, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 36, height: 34)
                Text(localization.text(titleKey))
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                Image(systemName: ready ? "checkmark.circle.fill" : (optional ? "circle" : "exclamationmark.circle.fill"))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(tint)
                Text(status)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, 10)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(tint.opacity(colorScheme == .dark ? 0.35 : 0.28), lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(localization.text(titleKey))
        .accessibilityValue(status)
        .help(LocalizedMessage("settings.overview.open_section", arguments: [localization.text(section.titleKey)]).text(using: localization))
    }

    var aboutPage: some View {
        settingsPage {
            PageHeader(title: localization.text("settings.section.about"))
        } content: {
            VStack(alignment: .leading, spacing: 20) {
                aboutHeroHeader

                aboutSection(titleKey: "about.info.title") {
                    VStack(spacing: 0) {
                        aboutInfoRow(title: localization.text("about.version.current"), value: currentVersion)
                        Divider()
                        aboutInfoRow(title: localization.text("about.info.build"), value: (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? localization.text("common.value.unknown"))
                        Divider()
                        aboutInfoRow(title: localization.text("about.info.architecture"), value: FirstUseDiagnosticSnapshot.architecture)
                    }
                }

                if Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil {
                    aboutSection(titleKey: "about.info.updates") { softwareUpdateSection }
                }

                aboutSection(titleKey: "settings.diagnostics.title") { inlineDiagnosticsSection }

                aboutSection(titleKey: "settings.new_remote_probe.title") { inlineNewRemoteProbeSection }

                if model.isRC003VoiceExtensionTestEnabled {
                    Text(localization.text("about.preferences.rc003_voice_extension_test"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                }

                aboutSection(titleKey: "about.info.project") { settingsSupportSection }
            }
        }
        .onAppear {
            guard !SettingsVisualRenderingPolicy.isScreenshotHarness else { return }
            guard UpdateCheckPolicy(
                receiveUpdateNotifications: settings.receiveUpdateNotifications
            ).checksForUpdateInformationOnAboutAppear else { return }
            refreshUpdateInformation()
        }
    }

    private var aboutHeroHeader: some View {
        VStack(spacing: 12) {
            Image(nsImage: AppBrandLogo.image())
                .resizable()
                .scaledToFit()
                .frame(width: 80, height: 80)
                .shadow(color: .black.opacity(0.12), radius: 8, y: 4)

            VStack(spacing: 12) {
                Text(localization.text("app.name"))
                    .font(.system(size: 22, weight: .bold))

                Text(localization.text("about.app.description"))
                    .font(AppTheme.bodyFont)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 520)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 16)
        .padding(.bottom, 8)
    }

    private func aboutSection<Content: View>(titleKey: String, @ViewBuilder content: () -> Content) -> some View {
        SettingsTitledSection(title: localization.text(titleKey), content: content)
    }

    private func aboutInfoRow(title: String, value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).textSelection(.enabled)
        }
        .padding(.vertical, 8)
    }

    private var softwareUpdateSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 21, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 34)

                Text(localization.text("about.version.receive_update_notifications"))
                    .font(.subheadline.weight(.semibold))

                Spacer(minLength: 16)

                Toggle("", isOn: $settings.receiveUpdateNotifications)
                    .labelsHidden()
                    .accessibilityLabel(localization.text("about.version.receive_update_notifications"))
                    .toggleStyle(.switch)
                    .font(.system(size: 12))

                Button(action: refreshUpdateInformation) {
                    Label(
                        localization.text("about.version.check_updates"),
                        systemImage: "arrow.triangle.2.circlepath"
                    )
                }
                .compatibilityButtonStyle(.standard)
                .disabled(updateInformation.state == .checking)
                .fixedSize(horizontal: true, vertical: false)
            }

            updateInformationContent

            if case let .available(update) = updateInformation.state {
                HStack {
                    Spacer()
                    Button(action: { installAvailableUpdate(update) }) {
                        Text(String(
                            format: localization.text("about.version.update_to"),
                            locale: localization.locale,
                            arguments: [update.displayVersion]
                        ))
                    }
                    .compatibilityButtonStyle(.prominent)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var settingsSupportSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            aboutLinkRow(titleKey: "about.support.website", symbol: "globe", label: "remote.zfdang.com", destination: localization.localizedWebsiteURL)
            Divider()
            aboutLinkRow(titleKey: "about.info.website_downloads", symbol: "arrow.down.circle", label: localization.text("about.info.open_website_downloads"), destination: localization.localizedDownloadsURL)
            Divider()
            aboutLinkRow(titleKey: "about.info.releases", symbol: "shippingbox", label: localization.text("about.info.open_releases"), destination: AppLinks.githubReleases)
            Divider()
            aboutLinkRow(titleKey: "about.support.github", symbol: "link", label: "github.com/zfdang/remote-buddy", destination: AppLinks.githubRepository)
            Divider()
            aboutLinkRow(titleKey: "about.support.feedback", symbol: "bubble.left.and.bubble.right", label: localization.text("about.support.feedback_action"), destination: AppLinks.feedback)
        }
    }

    private func aboutLinkRow(titleKey: String, symbol: String, label: String, destination: URL) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(Color.accentColor)
                .frame(width: AppTheme.leadingIconWidth, alignment: .center)
            Text(localization.text(titleKey))
            Spacer(minLength: 12)
            Link(label, destination: destination)
        }
        .padding(.vertical, 10)
    }
}

private enum ActionFeedbackDisplayMode: Hashable, CaseIterable {
    case all
    case failuresOnly
    case off

    var titleKey: String {
        switch self {
        case .all: return "settings.general.action_feedback.mode.all"
        case .failuresOnly: return "settings.general.action_feedback.mode.failures_only"
        case .off: return "settings.general.action_feedback.mode.off"
        }
    }
}

private struct GeneralPreferencesSectionsView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var loginItemService: LoginItemService
    @EnvironmentObject var localization: LocalizationStore
    let entryPointActions: SettingsEntryPointActions

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            SettingsTitledSection(title: localization.text("settings.general.voice_behavior")) {
                VStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 14) {
                            Image(systemName: "timer")
                                .font(.title3)
                                .foregroundStyle(Color.accentColor)
                                .frame(width: AppTheme.leadingIconWidth)
                            Text(localization.text("about.preferences.voice_auto_stop_duration"))
                                .font(AppTheme.cardTitleFont)
                            Spacer(minLength: 16)
                            Picker(
                                localization.text("about.preferences.voice_auto_stop_duration"),
                                selection: $settings.voiceAutoStopDuration
                            ) {
                                ForEach(VoiceAutoStopDuration.allCases) { duration in
                                    Text(localization.text(duration.titleKey)).tag(duration)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .frame(width: 345)
                            .accessibilityIdentifier("general-voice-auto-stop-picker")
                        }
                        Text(localization.text("about.preferences.voice_auto_stop_duration_help"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, AppTheme.leadingIconWidth + 14)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 6)

                    Divider()

                    preferenceRow(
                        symbol: "mic.badge.plus",
                        titleKey: "about.preferences.temporary_default_input_switch",
                        detailKey: "about.preferences.temporary_default_input_switch_help"
                    ) {
                        Toggle("", isOn: $settings.temporaryDefaultInputSwitchEnabled)
                            .labelsHidden()
                            .accessibilityLabel(localization.text("about.preferences.temporary_default_input_switch"))
                            .toggleStyle(.switch)
                            .accessibilityIdentifier("general-temporary-default-input-switch-toggle")
                    }
                }
            }

            SettingsTitledSection(title: localization.text("settings.general.display_group")) {
                VStack(spacing: 0) {
                    preferenceRow(
                        symbol: "paintbrush",
                        titleKey: "about.preferences.appearance",
                        detailKey: "about.preferences.appearance_help"
                    ) {
                        Picker(
                            localization.text("about.preferences.appearance"),
                            selection: $settings.appearanceMode
                        ) {
                            ForEach(AppAppearanceMode.allCases) { mode in
                                Text(localization.text(mode.titleKey)).tag(mode)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 300)
                        .accessibilityIdentifier("general-appearance-mode-picker")
                    }
                    Divider()
                    preferenceRow(symbol: "dock.rectangle", titleKey: "about.preferences.show_dock_icon", detailKey: "about.preferences.show_dock_icon_help") {
                        Toggle("", isOn: Binding(
                            get: { settings.showDockIcon },
                            set: { entryPointActions.setDockIconVisible($0) }
                        ))
                        .labelsHidden()
                        .accessibilityLabel(localization.text("about.preferences.show_dock_icon"))
                        .toggleStyle(.switch)
                    }
                    Divider()
                    preferenceRow(symbol: "menubar.rectangle", titleKey: "about.preferences.show_status_bar_icon", detailKey: "about.preferences.show_status_bar_icon_help") {
                        Toggle("", isOn: Binding(
                            get: { settings.showStatusBarIcon },
                            set: { entryPointActions.setStatusBarIconVisible($0) }
                        ))
                        .labelsHidden()
                        .accessibilityLabel(localization.text("about.preferences.show_status_bar_icon"))
                        .toggleStyle(.switch)
                    }
                    if !settings.showDockIcon && !settings.showStatusBarIcon {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .padding(.top, 1)
                            Text(localization.text("about.preferences.both_icons_hidden_warning"))
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, 48)
                        .padding(.bottom, 10)
                    }
                    Divider()
                    statusItemIconPreferenceRow
                }
            }

            SettingsTitledSection(title: localization.text("settings.general.action_feedback.title")) {
                preferenceRow(
                    symbol: "bell.badge",
                    titleKey: "settings.general.action_feedback.row_title",
                    detailKey: "settings.general.action_feedback.help"
                ) {
                    Picker(
                        localization.text("settings.general.action_feedback.title"),
                        selection: actionFeedbackModeBinding
                    ) {
                        ForEach(ActionFeedbackDisplayMode.allCases, id: \.self) { mode in
                            Text(localization.text(mode.titleKey)).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(minWidth: 260)
                    .accessibilityIdentifier("general-action-feedback-picker")
                }
            }

            SettingsTitledSection(title: localization.text("settings.general.launch_behavior")) {
                VStack(spacing: 0) {
                    preferenceRow(symbol: "power", titleKey: "about.preferences.launch_at_login", detailKey: "about.preferences.launch_at_login_help") {
                        Toggle("", isOn: Binding(
                            get: { loginItemService.isEnabled },
                            set: { loginItemService.setEnabled($0) }
                        ))
                        .labelsHidden()
                        .accessibilityLabel(localization.text("about.preferences.launch_at_login"))
                        .toggleStyle(.switch)
                    }
                    if loginItemService.requiresApproval {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(localization.text("about.preferences.launch_at_login_requires_approval"))
                                .font(.caption).foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                            Button(localization.text("about.preferences.launch_at_login_open_system_settings"), action: loginItemService.openLoginItemsSettings)
                                .compatibilityButtonStyle(.standard)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, 48)
                        .padding(.bottom, 10)
                    } else if loginItemService.didFailToUpdate {
                        Text(localization.text("about.preferences.launch_at_login_update_failed"))
                            .font(.caption).foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, 48)
                            .padding(.bottom, 10)
                    }
                    Divider()
                    preferenceRow(symbol: "macwindow", titleKey: "about.preferences.open_main_window_at_launch", detailKey: "about.preferences.open_main_window_help") {
                        Toggle("", isOn: $settings.openMainWindowAtLaunch)
                            .labelsHidden()
                            .accessibilityLabel(localization.text("about.preferences.open_main_window_at_launch"))
                            .toggleStyle(.switch)
                    }
                }
            }

            SettingsTitledSection(title: localization.text("settings.general.language_group")) {
                preferenceRow(symbol: "globe", titleKey: "about.preferences.language", detailKey: "about.preferences.language_description") {
                    Picker(localization.text("about.preferences.language"), selection: Binding(
                        get: { localization.language },
                        set: { localization.select($0) }
                    )) {
                        ForEach(AppLanguage.allCases) { language in
                            Text(languageTitle(language)).tag(language)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 300)
                    .accessibilityIdentifier("general-language-picker")
                }
            }
        }
    }

    private var statusItemIconPreferenceRow: some View {
        preferenceRow(symbol: "circle.lefthalf.filled", titleKey: "about.preferences.status_bar_icon_style") {
            HStack(spacing: 8) {
                if let preview = settings.statusItemIconStyle.templateImage() {
                    Image(nsImage: preview)
                        .renderingMode(.template)
                        .frame(width: 22, height: 22)
                        .foregroundStyle(.primary)
                        .accessibilityHidden(true)
                }
                Picker(
                    localization.text("about.preferences.status_bar_icon_style"),
                    selection: $settings.statusItemIconStyle
                ) {
                    ForEach(StatusItemIconStyle.allCases) { style in
                        Text(verbatim: style.title(for: localization.locale)).tag(style)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
                .accessibilityIdentifier("general-status-item-icon-style")
            }
        }
    }

    private func preferenceRow<Control: View>(symbol: String, titleKey: String, detailKey: String? = nil, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(Color.accentColor)
                .frame(width: AppTheme.leadingIconWidth)
            VStack(alignment: .leading, spacing: 3) {
                Text(localization.text(titleKey)).font(AppTheme.cardTitleFont)
                if let detailKey {
                    Text(localization.text(detailKey))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 20)
            control()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
    }

    private var actionFeedbackModeBinding: Binding<ActionFeedbackDisplayMode> {
        Binding(
            get: {
                if settings.hideAllActionFeedback { return .off }
                return settings.hideSuccessActionFeedback ? .failuresOnly : .all
            },
            set: { mode in
                switch mode {
                case .all:
                    settings.hideAllActionFeedback = false
                    settings.hideSuccessActionFeedback = false
                case .failuresOnly:
                    settings.hideAllActionFeedback = false
                    settings.hideSuccessActionFeedback = true
                case .off:
                    settings.hideAllActionFeedback = true
                    settings.hideSuccessActionFeedback = true
                }
            }
        )
    }

    private func languageTitle(_ language: AppLanguage) -> String {
        language == .system ? localization.text("language.system") : language.nativeDisplayName
    }
}
