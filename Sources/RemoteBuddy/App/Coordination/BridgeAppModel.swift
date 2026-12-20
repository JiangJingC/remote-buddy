import AppKit
import AVFoundation
import Combine
import CoreAudio
import CoreBluetooth
import Foundation

struct RemoteButtonObservation: Equatable {
    let profileID: UUID?
    let buttons: Set<RemoteButton>
    let origin: HIDReportOrigin

    init(profileID: UUID?, buttons: Set<RemoteButton>, origin: HIDReportOrigin = .iohid) {
        self.profileID = profileID
        self.buttons = buttons
        self.origin = origin
    }
}

/// Transient input events are consumed by the mapping canvas and onboarding.
@MainActor
final class RemoteInputPresentation: ObservableObject {
    @Published var activeRemoteButtons = Set<RemoteButton>()
    @Published var lastRemoteButtonPress: RemoteButton?
    @Published var lastObservedRemoteButtonReport: RemoteButtonObservation?
    @Published var hasReceivedCurrentVoiceSamples = false
}

@MainActor
final class BridgeAppModel: ObservableObject, BluetoothRemoteBridgeDelegate {
    static let longRecordingOpenTimeout: TimeInterval = 5
    static let longRecordingCloseTimeout: TimeInterval = 2

    let connections = BluetoothConnectionRegistry()
    let voiceSession = VoiceSessionRuntime()
    let remoteInput = RemoteInputPresentation()
    let devicePresentation = DeviceConnectionPresentation()
    let audioPresentation = AudioPresentation()
    let audio: AudioRuntime

    let settings: AppSettings
    let commonPhraseStore: CommonPhraseStore
    lazy var commonPhrases = CommonPhraseController(store: commonPhraseStore)
    let loginItemService: LoginItemService

    var applicationIntegrationStatusGeneration: UInt64 = 0
    var applicationIntegrationStatusExpiry: ScheduledOperation?
    var scheduleApplicationIntegrationStatus: OperationScheduler = ScheduledOperation.mainQueue
    @Published var applicationIntegrationStatus: ApplicationIntegrationPreparationState?
    var connectionStatus: LocalizedMessage {
        get { devicePresentation.connectionStatus }
        set { devicePresentation.connectionStatus = newValue }
    }
    @Published var hidStatus = LocalizedMessage("button_mapping.status.disabled")
    @Published var hidFilterFailureState: HIDFilterFailureState = .none
    @Published var runtimePermissionIssue: RuntimePermissionIssue?
    @Published var runtimePermissionIssueUpdatedAt: Date?
    var runtimePermissionDiagnosisTrigger: String?
    var lastLoggedRuntimePermissionIssueKey: String?
    var audioStatus: LocalizedMessage {
        get { audioPresentation.audioStatus }
        set { audioPresentation.audioStatus = newValue }
    }
    var buddyMicrophoneStatus: LocalizedMessage {
        get { audioPresentation.buddyMicrophoneStatus }
        set { audioPresentation.buddyMicrophoneStatus = newValue }
    }
    @Published var isStreaming = false
    var isConnected: Bool {
        get { devicePresentation.isConnected }
        set { devicePresentation.isConnected = newValue }
    }
    @Published var isVoiceTriggerEnabled = false
    var connectedRemoteProfileIDs: Set<UUID> {
        get { devicePresentation.connectedRemoteProfileIDs }
        set { devicePresentation.connectedRemoteProfileIDs = newValue }
    }
    var remoteConnectionStates: [UUID: RemoteConnectionDisplayState] {
        get { devicePresentation.remoteConnectionStates }
        set { devicePresentation.remoteConnectionStates = newValue }
    }
    var remoteBatteryLevels: [UUID: Int] {
        get { devicePresentation.remoteBatteryLevels }
        set { devicePresentation.remoteBatteryLevels = newValue }
    }
    var remotePowerStates: [UUID: RemotePowerState] {
        get { devicePresentation.remotePowerStates }
        set { devicePresentation.remotePowerStates = newValue }
    }
    var pendingRemoteBatteryLevels: [UUID: Int] = [:]
    var pendingRemotePowerStates: [UUID: RemotePowerState] = [:]
    var pendingRemoteModels: [UUID: RemoteModel] = [:]
    var remoteSystemDeviceNames: [UUID: String] {
        get { devicePresentation.remoteSystemDeviceNames }
        set { devicePresentation.remoteSystemDeviceNames = newValue }
    }
    var remoteDeviceInformation: [UUID: RemoteDeviceInformation] {
        get { devicePresentation.remoteDeviceInformation }
        set { devicePresentation.remoteDeviceInformation = newValue }
    }
    var audioDevices: [AudioDeviceInfo] {
        get { audioPresentation.audioDevices }
        set { audioPresentation.audioDevices = newValue }
    }
    var isAudioOutputReady: Bool {
        get { audioPresentation.isAudioOutputReady }
        set { audioPresentation.isAudioOutputReady = newValue }
    }
    /// The last configuration of the selected output succeeded. Idle release stops
    /// the engine but keeps this result; a failed configuration or stop clears it.
    var isAudioOutputVerified: Bool {
        get { audioPresentation.isAudioOutputVerified }
        set { audioPresentation.isAudioOutputVerified = newValue }
    }
    @Published var activeVoiceSource: RemoteInputSource?
    @Published var voiceShortcutStatus = LocalizedMessage("voice_button.status.preparing")
    @Published var voiceKeyCompatibilityWarning: VoiceKeyCompatibilityWarning?
    var bluetoothLoggingProfileStatus: BluetoothLoggingProfileStatus {
        get { devicePresentation.bluetoothLoggingProfileStatus }
        set { devicePresentation.bluetoothLoggingProfileStatus = newValue }
    }
    var btleServerLogRedactedObserved: Bool {
        get { devicePresentation.btleServerLogRedactedObserved }
        set { devicePresentation.btleServerLogRedactedObserved = newValue }
    }
    var vendorGATTButtonObservedProfileIDs: Set<UUID> {
        get { devicePresentation.vendorGATTButtonObservedProfileIDs }
        set { devicePresentation.vendorGATTButtonObservedProfileIDs = newValue }
    }
    var btleServerReportLogSource: BTLEServerReportLogSource?
    var btleServerReportLogGeneration: UInt64 = 0
    var bluetoothLoggingProfileStatusGeneration: UInt64 = 0
    var bluetoothLoggingProfileRefreshTask: Task<Void, Never>?
    var bluetoothLoggingProfileRefreshInFlightGeneration: UInt64?
    var bluetoothLoggingProfileMonitorTask: Task<Void, Never>?
    var bluetoothLoggingProfileCheckIntervalNanoseconds: UInt64 = 10_000_000_000
    var bluetoothLoggingProfileStatusProvider: @Sendable () async -> BluetoothLoggingProfileStatus = {
        await BluetoothLoggingProfileService.detectInstalledStatus()
    }
    var lastBTLEServerLogRedactedAt: TimeInterval = 0
    var lastUnattributedRedactionProfileRefreshAt: TimeInterval?
    struct VoiceToolUnavailablePrompt: Equatable {
        enum Reason: Equatable {
            case unavailable
            case applicationUnavailable
            case switchFailed
        }

        let tool: OnboardingVoiceTool
        let reason: Reason
    }

    @Published var unavailableVoiceToolPrompt: VoiceToolUnavailablePrompt?
    @Published var requestedSettingsSection: SettingsSection?

    func isOnboardingControlSourceConnected(_ source: OnboardingControlSource) -> Bool {
        switch source {
        case .xiaomiRemote:
            return connectedRemoteProfileIDs.contains { profileID in
                guard let model = settings.remoteDeviceProfiles.first(where: {
                    $0.id == profileID
                })?.model else { return false }
                return !model.isAppleSiriRemote && !model.isATVVRemote
            }
        case .t1Remote:
            return connectedRemoteProfileIDs.contains { id in
                settings.remoteDeviceProfiles.first(where: { $0.id == id })?.model.isT1Remote == true
            }
        case .siriRemote:
            return false
        case .chromecastRemote:
            return connectedRemoteProfileIDs.contains { id in
                settings.remoteDeviceProfiles.first(where: { $0.id == id })?.model.isChromecastRemote == true
            }
        case .googleStreamerRemote:
            return connectedRemoteProfileIDs.contains { id in
                settings.remoteDeviceProfiles.first(where: { $0.id == id })?.model.isGoogleStreamerRemote == true
            }
        case .unselected:
            return false
        }
    }

    var activePhysicalVoiceControlSource: OnboardingControlSource? {
        if voiceSession.isActive {
            let profile = voiceSession.activeDeviceIdentifier.flatMap { settings.profileID(forBluetoothIdentifier: $0) }
                .flatMap { id in settings.remoteDeviceProfiles.first { $0.id == id } }
            if profile?.model.isChromecastRemote == true {
                return .chromecastRemote
            }
            if profile?.model.isGoogleStreamerRemote == true {
                return .googleStreamerRemote
            }
            if profile?.model.isT1Remote == true {
                return .t1Remote
            }
            return .xiaomiRemote
        }
        return nil
    }

    let voiceFunctionMapper: RemoteHIDKeyMapper
    lazy var applicationIntegrationController = ApplicationIntegrationController(settings: settings,
        onStateChange: { [weak self] state in
            self?.recordApplicationIntegrationStatus(state)
        })
    lazy var customIntegrationCaptureCoordinator = CustomIntegrationCaptureCoordinator(settings: settings)
    lazy var preferredInputSourceMonitor = PreferredInputSourceMonitor(
        voiceTool: { [weak self] in
            self?.settings.onboardingVoiceTool ?? .unselected
        },
        bypassInputSourceSwitching: { [weak self] in
            self?.settings.bypassInputSourceSwitching ?? false
        },
        isInputSourceAvailable: { [weak self] tool in
            self?.voiceToolAvailabilityChecker(tool) == .available
        },
        onSourcePreparationFailure: { [weak self] tool, result in
            self?.handleInputSourcePreparationFailure(for: tool, result: result)
        }
    )

    private var lastUnavailableVoiceToolPrompt: (tool: OnboardingVoiceTool, uptime: TimeInterval)?
    var voiceToolAvailabilityChecker: (OnboardingVoiceTool) -> OnboardingVoiceToolAvailability = {
        OnboardingInputSourceSwitcher.integrationAvailability(for: $0)
    }

    func ensureVoiceToolApplicationAvailable(
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        let tool = settings.onboardingVoiceTool
        guard tool.applicationBundleIdentifier != nil else { return true }
        guard voiceToolAvailabilityChecker(tool) == .notInstalled else { return true }
        presentUnavailableVoiceToolPromptIfNeeded(
            for: tool,
            reason: .applicationUnavailable,
            now: now
        )
        AppLogger.shared.write("VOICE KEY rejected reason=voice_tool_not_installed tool=\(tool.rawValue)")
        return false
    }

    func handleInputSourcePreparationFailure(
        for tool: OnboardingVoiceTool,
        result: OnboardingInputSourceSwitchResult,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        let reason: VoiceToolUnavailablePrompt.Reason
        switch result {
        case .unavailable:
            reason = .unavailable
        case .failed:
            reason = .switchFailed
        case .selected, .notSelected, .notApplicable:
            return
        }
        presentUnavailableVoiceToolPromptIfNeeded(for: tool, reason: reason, now: now)
    }

    func presentUnavailableVoiceToolPromptIfNeeded(
        for tool: OnboardingVoiceTool,
        reason: VoiceToolUnavailablePrompt.Reason = .unavailable,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        // Throttle repeats per tool (even across reason changes) so key presses stay quiet.
        if let last = lastUnavailableVoiceToolPrompt,
           last.tool == tool,
           now - last.uptime < 10 {
            return
        }
        lastUnavailableVoiceToolPrompt = (tool, now)
        unavailableVoiceToolPrompt = VoiceToolUnavailablePrompt(tool: tool, reason: reason)
    }
    lazy var voiceInputDestinationCoordinator = VoiceInputDestinationCoordinator(
        onStateChange: { [weak self] state in
            self?.handleVoiceInputDestinationState(state)
        }
    )
    lazy var defaultInputCoordinator = VoiceSessionDefaultInputCoordinator(
        isEnabled: { [weak self] in
            !AppLogger.isTestProcess() && (self?.settings.temporaryDefaultInputSwitchEnabled ?? false)
        },
        defaults: settings.defaults,
        onDidChangeDefaultInput: { [weak self] in
            self?.refreshInputAudioDevicesSnapshot()
        }
    )
    lazy var voiceTapTrigger = VoiceTapTrigger(selectedMode: { [settings] in settings.effectiveVoiceKeyMode })
    lazy var voiceTapSession = makeVoiceTapSession()
    private var voiceToolCancellable: AnyCancellable?
    private var applicationIntegrationCancellable: AnyCancellable?
    private var remoteDiscoverySettingsCancellable: AnyCancellable?
    private var temporaryDefaultInputSwitchCancellable: AnyCancellable?
    var voiceKeyLatch = VoiceKeyLatch()
    var voiceKeyReleaseRetry: ScheduledOperation?
    var voiceKeyReleaseRetryGeneration: UInt64 = 0
    var scheduleVoiceKeyReleaseRetry: OperationScheduler = ScheduledOperation.mainQueue
    var voiceKeyStateSetter: ((VoiceKeyMode, Bool) -> Bool)?
    var heldVoiceKeyMode: VoiceKeyMode?
    var pendingVoiceKeyMode: VoiceKeyMode?
    // Main-queue state; only input-source waits can pump/reenter that queue.
    var voiceKeyActivationInProgress = false
    var voiceKeyActivationGeneration: UInt64 = 0
    var pendingVoiceKeyActivationCompletion: ((Bool) -> Void)?
    var pendingVoiceToolMappingRefresh = false
    var pendingTemporaryVoiceShortcut: (state: VoiceShortcutState, resetGeneration: UInt64, completion: (Bool) -> Void)?
    weak var longRecordingBridge: BluetoothRemoteBridge?
    var longRecordingRequested = false
    var longRecordingGeneration: UInt64 = 0
    var longRecordingOpenTimer: DispatchSourceTimer?
    var longRecordingCloseTimer: DispatchSourceTimer?
    let rc003VoiceExtension: RC003VoiceExtensionController
    let smartToggle = G9N9NSmartToggleController()
    var scheduleSmartToggle: OperationScheduler = ScheduledOperation.mainQueue
    var voiceSilenceNoticeTracker = VoiceSilenceNoticeTracker()
    lazy var voiceSilenceNoticeController = VoiceSilenceNoticeController()
    var onVoiceSilenceNoticePresented: ((_ title: String, _ text: String) -> Void)?
    var onVoiceAudioStallStopNoticePresented: ((_ title: String, _ text: String, _ tier: NoticeTier) -> Void)?
    var actionFeedbackCenter: ActionFeedbackCenter = .shared
    var lastNotifiedMissingHIDPermission: HIDPermissionRequest?
    let accessibilityRevocationGuard: AccessibilityRevocationGuard
    let accessibilityTrustedUncachedProvider: () -> Bool
    var accessibilityChangeObserverToken: UUID?
    var accessibilityRecheckOperation: ScheduledOperation?
    var accessibilityRecheckGeneration: UInt64 = 0
    var accessibilityRecheckDelay: TimeInterval = 0.4
    var scheduleAccessibilityRecheck: OperationScheduler = ScheduledOperation.mainQueue
    var accessibilityRevokedByLiveProbe = false
    let hidEventSuppressor: KeyboardEventSuppressor
    var appSwitcherCoordinator = HIDAppSwitcherCoordinator()
    let permissionSnapshotProvider: () -> HIDPermissionSnapshot

    func currentPermissionSnapshot() -> HIDPermissionSnapshot {
        let base = permissionSnapshotProvider()
        guard accessibilityRevokedByLiveProbe else { return base }
        if accessibilityTrustedUncachedProvider() {
            accessibilityRevokedByLiveProbe = false
            return base
        }
        return HIDPermissionSnapshot(
            inputMonitoringGranted: base.inputMonitoringGranted,
            accessibilityGranted: false,
            postEventAccessGranted: false
        )
    }
    var onboardingWindowIsActive: () -> Bool
    var hidMonitoringInterrupted = false
    var hidMonitors: [String: HIDRemoteMonitor] = [:]
    var btleLogMonitors: [UUID: HIDRemoteMonitor] = [:]
    var vendorGATTMonitors: [UUID: HIDRemoteMonitor] = [:]
    var discoveryHIDMonitor: HIDRemoteMonitor?
    /// Google readiness derives from the shared public Bluetooth bridges.
    var connectedChromecastProfileIDs = Set<UUID>()
    struct HIDMonitorTargetConfiguration: Equatable {
        let profileID: UUID
        let fingerprint: String
        let model: RemoteModel
    }

    struct HIDMonitoringConfiguration: Equatable {
        let powerKeySuppressed: Bool
        let waitForMatchingServices: Bool
        let allowedLocationIDs: Set<UInt32>?
        let targets: [HIDMonitorTargetConfiguration]
        let compatibleHIDIdentities: [RemoteHIDIdentity]
        let excludedDiscoveryFingerprints: Set<String>
        let monitoringPermissions: HIDMonitoringPermissions
    }

    var hidPowerKeySuppressed = false
    var hidAllowedLocationIDs: Set<UInt32>?
    var started = false
    var remoteDeviceNameRefreshOperation: UInt64 = 0
    var appliedHIDPermissionSnapshot: HIDPermissionSnapshot?
    var appliedHIDMonitoringConfiguration: HIDMonitoringConfiguration?
    var pendingHIDServiceMappingRefresh = false
    var hidServiceMappingRefreshGeneration: UInt64 = 0
    var scheduleHIDServiceMappingRefresh: OperationScheduler = ScheduledOperation.mainQueue
    var completedUpdateHIDRecoveryWorkItem: DispatchWorkItem?
    var hidFilterRetryWorkItem: DispatchWorkItem?
    var hidFilterRetryToken: UUID?
    var hidMappingRecoveryWorkItem: DispatchWorkItem?
    var hidMappingRecoveryAttempt = 0
    var hidVerificationRecoveryAttempt = 0
    var hidMappingRecoveryGeneration: UInt64 = 0
    lazy var audioHardwareListener = Self.makeAudioHardwareListener(owner: self)

    nonisolated private static func makeAudioHardwareListener(owner: BridgeAppModel) -> AudioRuntime.Listener {
        { [weak owner] count, addresses in
            let properties = audioHardwarePropertyNames(count: count, addresses: addresses)
            DispatchQueue.main.async { [weak owner] in
                owner?.scheduleAudioRecovery(reason: "hardware_change", details: "properties=\(properties)")
            }
        }
    }

    var isRC003VoiceExtensionTestEnabled: Bool {
        rc003VoiceExtension.isEnabled
    }

    init(
        settings: AppSettings? = nil,
        commonPhraseStore: CommonPhraseStore? = nil,
        initialAudioDevices: [AudioDeviceInfo] = [],
        audioRuntime: AudioRuntime? = nil,
        loginItemService: LoginItemService = LoginItemService(),
        voiceFunctionMapper: RemoteHIDKeyMapper? = nil,
        hidEventSuppressor: KeyboardEventSuppressor? = nil,
        accessibilityRevocationGuard: AccessibilityRevocationGuard = .shared,
        accessibilityTrustedUncachedProvider: @escaping () -> Bool = {
            AccessibilityRevocationGuard.isAccessibilityTrustedUncached()
        },
        permissionSnapshotProvider: @escaping () -> HIDPermissionSnapshot = { .current },
        onboardingWindowIsActive: @escaping () -> Bool = { true },
        rc003VoiceExtensionTestEnabled: Bool =
            ProcessInfo.processInfo.arguments.contains("--rc003-voice-extension-test") ||
            (Bundle.main.object(forInfoDictionaryKey: "RC003VoiceExtensionTestEnabled") as? Bool == true)
    ) {
        let settings = settings ?? AppSettings()
        self.settings = settings
        self.commonPhraseStore = commonPhraseStore ?? CommonPhraseStore()
        self.audio = audioRuntime ?? AudioRuntime()
        self.voiceFunctionMapper = voiceFunctionMapper ?? RemoteHIDKeyMapper()
        self.accessibilityRevocationGuard = accessibilityRevocationGuard
        self.accessibilityTrustedUncachedProvider = accessibilityTrustedUncachedProvider
        self.hidEventSuppressor = hidEventSuppressor ?? KeyboardEventSuppressor(
            revocationGuard: accessibilityRevocationGuard
        )
        self.permissionSnapshotProvider = permissionSnapshotProvider
        self.onboardingWindowIsActive = onboardingWindowIsActive

        self.loginItemService = loginItemService
        self.rc003VoiceExtension = RC003VoiceExtensionController(isEnabled: rc003VoiceExtensionTestEnabled)
        commonPhrases.onWillOpen = { [weak self] in self?.cancelPendingCommonPhraseButtonActions() }
        audioDevices = initialAudioDevices
        self.hidEventSuppressor.onSystemDisabled = { [weak self] in
            // Stop mapping as well: an unseized remote must not inject actions without filtering.
            guard let self else { return }
            self.hidMonitoringInterrupted = true
            self.hidFilterFailureState = .systemDisabled
            self.stopHIDMonitors()
            let permissions = self.currentPermissionSnapshot()
            self.appliedHIDPermissionSnapshot = permissions
            self.hidStatus = LocalizedMessage(
                !permissions.inputMonitoringGranted ? HIDStatusKeys.inputMonitoringRequired :
                    (!permissions.accessibilityGranted ? "button_mapping.permission.accessibility_required" :
                        HIDStatusKeys.interrupted)
            )
            self.refreshRuntimePermissionDiagnosis(trigger: "hid_filter_disabled")
            self.scheduleHIDFilterRetry()
        }
        voiceToolCancellable = settings.$onboardingVoiceTool
            .removeDuplicates()
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.voiceToolDidChange()
            }
        applicationIntegrationCancellable = Publishers.CombineLatest(
            settings.$enabledApplicationIntegrations.removeDuplicates(),
            settings.$customApplicationIntegrations.removeDuplicates()
        )
            .dropFirst().receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.applicationIntegrationController.cancelPending()
                self?.clearApplicationIntegrationStatus()
                self?.voiceToolDidChange()
            }
        remoteDiscoverySettingsCancellable = Publishers.CombineLatest3(
            settings.$onboardingStep, settings.$onboardingCompletedVersion, settings.$remoteDeviceProfiles
        )
            // Published values arrive before the property is committed. Synchronize
            // on the next run-loop turn and let the single demand predicate decide.
            .dropFirst().receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.synchronizeBluetoothDiscovery() }
        temporaryDefaultInputSwitchCancellable = settings.$temporaryDefaultInputSwitchEnabled
            .removeDuplicates()
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] enabled in
                if !enabled {
                    self?.defaultInputCoordinator.flushPendingRestoreIfIdle(reason: "setting_disabled")
                }
            }
        settings.onVoiceShortcutResetToPrimary = { [weak self] hadSecondaryState in
            self?.handleVoiceShortcutResetToPrimary(hadSecondaryState: hadSecondaryState)
        }
        audio.output.onConfigurationChange = { @Sendable [weak self] in
            DispatchQueue.main.async { [weak self] in self?.scheduleAudioRecovery(reason: "engine_configuration_change") }
        }
        accessibilityChangeObserverToken = accessibilityRevocationGuard.registerAccessibilityChangeHandler { [weak self] reason in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.handleAccessibilityChangeNotification(reason: reason)
                }
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.handleAccessibilityChangeNotification(reason: reason)
                }
            }
        }
    }

    func startIfNeeded() {
        guard !started else { return }
        started = true
        applicationIntegrationController.start()
        startAudioSubsystem()
        applyHIDSettings()
        if settings.g9n9nBluetoothLogRecoveryEnabled {
            refreshBluetoothLoggingProfileStatus()
        }
        refreshRemoteDeviceNames(reason: .startup)
        let version = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String ?? "development"
        AppLogger.shared.write(
            "APP START version=\(version) rc003_test=\(rc003VoiceExtension.isEnabled)"
        )
    }

    isolated deinit {
        accessibilityRevocationGuard.unregisterAccessibilityChangeHandler(accessibilityChangeObserverToken)
        accessibilityChangeObserverToken = nil
        cancelAllScheduledWork(reason: "deinit")
    }

    func cancelAllScheduledWork(reason: String = "cancelled") {
        cancelHIDMappingRecovery(reason: reason)
        accessibilityRecheckGeneration &+= 1
        accessibilityRecheckOperation?.cancel()
        accessibilityRecheckOperation = nil
        completedUpdateHIDRecoveryWorkItem?.cancel()
        completedUpdateHIDRecoveryWorkItem = nil
        cancelHIDFilterRetry()
        cancelLongRecordingTimers()
        rc003VoiceExtension.cancelTimers()
        smartToggle.cancelTimers()
        applicationIntegrationStatusExpiry?.cancel()
        applicationIntegrationStatusExpiry = nil
        voiceKeyReleaseRetry?.cancel()
        voiceKeyReleaseRetry = nil
    }

    private(set) var isTerminating = false

    func setHIDInputMode(_ mode: RemoteHIDInputMode, for profileID: UUID? = nil) {
        guard !settings.isOnboardingComplete,
              settings.onboardingPurpose != .integration,
              let targetID = profileID ?? settings.selectedRemoteProfileID,
              settings.remoteDeviceProfiles.contains(where: {
                  $0.id == targetID && RemoteCatalog.descriptor(for: $0.model).supportsBluetoothLogKeyRecovery
              })
        else { return }
        settings.setHIDInputMode(mode, for: targetID)
        for monitor in Array(hidMonitors.values) + Array(btleLogMonitors.values) + Array(vendorGATTMonitors.values) + (discoveryHIDMonitor.map { [$0] } ?? [])
        where monitor.profileID == nil || monitor.profileID == targetID {
            monitor.clearTransientInputState(emitEmptyActiveButtons: false)
        }
        synchronizeBTLEServerLogSource()
        AppLogger.shared.write("REMOTE HID input_mode=\(mode.rawValue) profile=\(targetID.uuidString)")
    }

    func prepareForTermination() {
        isTerminating = true
        customIntegrationCaptureCoordinator.stop()
        commonPhrases.close(reason: "app_terminating")
        smartToggle.silenceNoticeTimer?.cancel()
        smartToggle.silenceNoticeTimer = nil
        voiceSilenceNoticeTracker.endSession()
        voiceSilenceNoticeController.dismiss(reason: "app_terminating")
    }

    func stop() {
        HIDCompatibleShortcutSession.shared.flushPendingReleaseIfNeeded()
        customIntegrationCaptureCoordinator.stop()
        applicationIntegrationController.stop()
        clearApplicationIntegrationStatus()
        commonPhrases.close(reason: "app_stop")
        preferredInputSourceMonitor.stop()
        bluetoothLoggingProfileStatusGeneration &+= 1
        bluetoothLoggingProfileRefreshTask?.cancel()
        bluetoothLoggingProfileRefreshTask = nil
        bluetoothLoggingProfileRefreshInFlightGeneration = nil
        stopBluetoothLoggingProfileMonitor()
        pendingHIDServiceMappingRefresh = false
        hidServiceMappingRefreshGeneration &+= 1
        guard started else {
            defaultInputCoordinator.restoreImmediately(reason: "app_stop")
            audio.invalidatePendingWork()
            return
        }
        started = false
        cancelAllScheduledWork(reason: "app_stop")
        audio.invalidatePendingWork()
        stopObservingAudioHardware()
        stopLongRecording(reason: "app_stop")
        finishRC003VoiceExtensionTest(reason: "app_stop")
        clearG9N9NSmartToggleState(reason: "app_stop")
        voiceInputDestinationCoordinator.shutdown()
        voiceTapSession.shutdown()
        connections.stopAll()
        remoteConnectionStates.removeAll()
        vendorGATTButtonObservedProfileIDs.removeAll()
        voiceSession.end()
        releaseVoiceKeyIfNeeded()
        defaultInputCoordinator.restoreImmediately(reason: "app_stop")
        stopHIDMonitors()
        stopBTLEServerLogSource(clearingRedactedObservation: true)
        isAudioOutputReady = false
        isAudioOutputVerified = false
        // Stop is serialized with configurations on the engine queue. Enumeration no
        // longer allocates audio resources, so a delayed preparation-queue stop is unsafe.
        audio.output.stop()
        voiceFunctionMapper.restore()
        AppLogger.shared.write("APP STOP")
    }

}
