import Foundation

/// Temporarily switches macOS's system default input device to Remote Buddy Mic
/// right before a remote voice session submits its start shortcut, and restores
/// the user's previous physical microphone after the session finishes.
///
/// Voice tools whose "Auto-Detect" mode tracks `kAudioHardwarePropertyDefaultInputDevice`
/// (such as Tencent Chatterfly) therefore pick up Remote Buddy Mic automatically
/// on remote sessions while keeping the physical microphone active for ordinary
/// keyboard shortcuts and meetings.
@MainActor
final class VoiceSessionDefaultInputCoordinator {
    enum Owner: String, Hashable {
        case heldVoiceKey = "held_voice_key"
        case tapVoiceSession = "tap_voice_session"
        case hardwareVoiceKey = "hardware_voice_key"
        case longRecording = "long_recording"
    }

    static let defaultSettleDelay: TimeInterval = 0.06
    static let defaultRestoreDelay: TimeInterval = 0.15
    static let pendingRestoreDefaultsKey = "audio.pendingRestoreDefaultInputUID"
    static let builtInMicrophoneFallbackUID = "BuiltInMicrophoneDevice"

    private struct SettleWaiter {
        let owner: Owner
        let completion: () -> Void
    }

    private let isEnabled: () -> Bool
    private let targetDeviceUID: () -> String
    private let currentDefaultInput: () -> AudioDeviceInfo?
    private let availableInputDevices: () -> [AudioDeviceInfo]
    private let setDefaultInput: (String, [AudioDeviceInfo]) -> Bool
    private let defaults: UserDefaults?
    private let settleDelay: TimeInterval
    private let restoreDelay: TimeInterval
    private let schedule: OperationScheduler
    private let logger: (String) -> Void
    private let onDidChangeDefaultInput: () -> Void

    private(set) var activeOwners: Set<Owner> = []
    private(set) var savedPreviousDeviceUID: String?
    private var pendingSettleOperation: ScheduledOperation?
    private var pendingSettleWaiters: [SettleWaiter] = []
    private var settleInFlight = false
    private var settleGeneration: UInt64 = 0
    private var pendingRestoreOperation: ScheduledOperation?
    private var restoreGeneration: UInt64 = 0

    var isManagingDefaultInput: Bool {
        savedPreviousDeviceUID != nil
    }

    init(
        isEnabled: @escaping () -> Bool,
        targetDeviceUID: @escaping () -> String = { BuddyMicrophoneDevicePolicy.deviceUID },
        currentDefaultInput: @escaping () -> AudioDeviceInfo? = { CoreAudioDeviceCatalog.defaultInputDevice() },
        availableInputDevices: @escaping () -> [AudioDeviceInfo] = { CoreAudioDeviceCatalog.inputDevices() },
        setDefaultInput: @escaping (String, [AudioDeviceInfo]) -> Bool = { uid, devices in
            CoreAudioDeviceCatalog.setDefaultInputDevice(uid: uid, availableInputDevices: { devices })
        },
        defaults: UserDefaults? = nil,
        settleDelay: TimeInterval = VoiceSessionDefaultInputCoordinator.defaultSettleDelay,
        restoreDelay: TimeInterval = VoiceSessionDefaultInputCoordinator.defaultRestoreDelay,
        schedule: @escaping OperationScheduler = ScheduledOperation.mainQueue,
        logger: @escaping (String) -> Void = AppLogger.shared.write,
        onDidChangeDefaultInput: @escaping () -> Void = {}
    ) {
        self.isEnabled = isEnabled
        self.targetDeviceUID = targetDeviceUID
        self.currentDefaultInput = currentDefaultInput
        self.availableInputDevices = availableInputDevices
        self.setDefaultInput = setDefaultInput
        self.defaults = defaults
        self.settleDelay = max(0, settleDelay)
        self.restoreDelay = max(0, restoreDelay)
        self.schedule = schedule
        self.logger = logger
        self.onDidChangeDefaultInput = onDidChangeDefaultInput
    }

    func prepareForVoiceSession(
        owner: Owner,
        completion: @escaping () -> Void
    ) {
        cancelPendingRestore()
        guard isEnabled() else {
            completion()
            return
        }

        let current = currentDefaultInput()
        let targetUID = targetDeviceUID()

        if let current, BuddyMicrophoneDevicePolicy.isBuddyMicrophoneUID(current.uid) {
            if savedPreviousDeviceUID != nil {
                activeOwners.insert(owner)
                if settleInFlight {
                    pendingSettleWaiters.append(SettleWaiter(owner: owner, completion: completion))
                    return
                }
                logger(
                    "AUDIO SESSION_DEFAULT_INPUT phase=reused owner=\(owner.rawValue) " +
                        "target={\(CoreAudioDeviceCatalog.deviceDiagnostic(current))}"
                )
                completion()
                return
            }
            completion()
            return
        }

        guard let current, !current.uid.isEmpty, !targetUID.isEmpty else {
            completion()
            return
        }

        let devices = availableInputDevices()
        guard setDefaultInput(targetUID, devices) else {
            logger(
                "AUDIO SESSION_DEFAULT_INPUT phase=switch_failed owner=\(owner.rawValue) " +
                    "from={\(CoreAudioDeviceCatalog.deviceDiagnostic(current))}"
            )
            completion()
            return
        }

        activeOwners.insert(owner)
        if savedPreviousDeviceUID == nil {
            savedPreviousDeviceUID = current.uid
            defaults?.set(current.uid, forKey: Self.pendingRestoreDefaultsKey)
        }
        onDidChangeDefaultInput()
        let targetDevice = devices.first { $0.uid == targetUID }
        let settleMilliseconds = Int((settleDelay * 1_000).rounded())
        logger(
            "AUDIO SESSION_DEFAULT_INPUT phase=switched owner=\(owner.rawValue) " +
                "from={\(CoreAudioDeviceCatalog.deviceDiagnostic(current))} " +
                "to={\(CoreAudioDeviceCatalog.deviceDiagnostic(targetDevice))} " +
                "settle_ms=\(settleMilliseconds)"
        )

        guard settleDelay > 0 else {
            completion()
            return
        }
        enqueueSettleWaiter(owner: owner, completion: completion)
    }

    func prepareStage(
        owner: Owner,
        completion: @escaping (VoiceInputDestinationWaitResult) -> Void
    ) -> VoiceInputDestinationWait {
        var starting = true
        var completedSynchronously = false
        prepareForVoiceSession(owner: owner) {
            if starting {
                completedSynchronously = true
            } else {
                completion(.ready)
            }
        }
        starting = false
        if completedSynchronously {
            return .immediate
        }
        return .waiting(.mainQueueCancellation { [weak self] in
            self?.endVoiceSession(owner: owner, reason: "stage_cancelled", immediate: true)
        })
    }

    func endVoiceSession(
        owner: Owner,
        reason: String,
        immediate: Bool = false
    ) {
        activeOwners.remove(owner)
        pendingSettleWaiters.removeAll { $0.owner == owner }
        if pendingSettleWaiters.isEmpty, settleInFlight {
            cancelSettle()
        }
        guard activeOwners.isEmpty else { return }
        guard savedPreviousDeviceUID != nil else { return }
        cancelPendingRestore()
        if immediate || restoreDelay <= 0 {
            performRestoreNow(reason: reason)
            return
        }
        restoreGeneration &+= 1
        let token = restoreGeneration
        pendingRestoreOperation = schedule(restoreDelay) { [weak self] in
            guard let self, self.restoreGeneration == token else { return }
            self.pendingRestoreOperation = nil
            guard self.activeOwners.isEmpty else { return }
            self.performRestoreNow(reason: reason)
        }
    }

    func flushPendingRestoreIfIdle(reason: String) {
        guard activeOwners.isEmpty, savedPreviousDeviceUID != nil else { return }
        cancelPendingRestore()
        performRestoreNow(reason: reason)
    }

    func restoreImmediately(reason: String) {
        activeOwners.removeAll()
        pendingSettleWaiters.removeAll()
        cancelSettle()
        cancelPendingRestore()
        guard savedPreviousDeviceUID != nil else { return }
        performRestoreNow(reason: reason)
    }

    func noteUserSelectedDefaultInputDevice(uid: String) {
        cancelPendingRestore()
        if BuddyMicrophoneDevicePolicy.isBuddyMicrophoneUID(uid) {
            savedPreviousDeviceUID = nil
            activeOwners.removeAll()
            defaults?.removeObject(forKey: Self.pendingRestoreDefaultsKey)
            return
        }
        savedPreviousDeviceUID = nil
        activeOwners.removeAll()
        defaults?.removeObject(forKey: Self.pendingRestoreDefaultsKey)
    }

    /// Restores the user's physical microphone if a prior process terminated
    /// uncleanly (e.g. SIGKILL or power loss) while temporarily switched to BuddyMic.
    func recoverInterruptedSessionIfNeeded() {
        guard savedPreviousDeviceUID == nil,
              activeOwners.isEmpty,
              let pendingUID = defaults?.string(forKey: Self.pendingRestoreDefaultsKey),
              !pendingUID.isEmpty
        else { return }
        defaults?.removeObject(forKey: Self.pendingRestoreDefaultsKey)
        guard !BuddyMicrophoneDevicePolicy.isBuddyMicrophoneUID(pendingUID) else { return }
        guard let current = currentDefaultInput(),
              BuddyMicrophoneDevicePolicy.isBuddyMicrophoneUID(current.uid)
        else { return }
        savedPreviousDeviceUID = pendingUID
        performRestoreNow(reason: "interrupted_session_recovery")
    }

    private func enqueueSettleWaiter(owner: Owner, completion: @escaping () -> Void) {
        pendingSettleWaiters.append(SettleWaiter(owner: owner, completion: completion))
        guard !settleInFlight else { return }
        settleInFlight = true
        settleGeneration &+= 1
        let token = settleGeneration
        pendingSettleOperation = schedule(settleDelay) { [weak self] in
            guard let self, self.settleGeneration == token else { return }
            self.pendingSettleOperation = nil
            self.settleInFlight = false
            let waiters = self.pendingSettleWaiters
            self.pendingSettleWaiters.removeAll()
            for waiter in waiters where self.activeOwners.contains(waiter.owner) {
                waiter.completion()
            }
        }
    }

    private func cancelSettle() {
        settleGeneration &+= 1
        settleInFlight = false
        pendingSettleOperation?.cancel()
        pendingSettleOperation = nil
    }

    private func cancelPendingRestore() {
        restoreGeneration &+= 1
        pendingRestoreOperation?.cancel()
        pendingRestoreOperation = nil
    }

    private func performRestoreNow(reason: String) {
        guard let previousUID = savedPreviousDeviceUID else { return }
        savedPreviousDeviceUID = nil
        defaults?.removeObject(forKey: Self.pendingRestoreDefaultsKey)

        let current = currentDefaultInput()
        if current?.uid == previousUID {
            logger(
                "AUDIO SESSION_DEFAULT_INPUT phase=restore_skipped reason=already_restored trigger=\(reason)"
            )
            return
        }
        if let current, !BuddyMicrophoneDevicePolicy.isBuddyMicrophoneUID(current.uid) {
            logger(
                "AUDIO SESSION_DEFAULT_INPUT phase=restore_skipped reason=external_device_selected " +
                    "trigger=\(reason) current={\(CoreAudioDeviceCatalog.deviceDiagnostic(current))}"
            )
            return
        }

        let devices = availableInputDevices()
        if setDefaultInput(previousUID, devices) {
            let restored = devices.first { $0.uid == previousUID }
            onDidChangeDefaultInput()
            logger(
                "AUDIO SESSION_DEFAULT_INPUT phase=restored trigger=\(reason) " +
                    "target={\(CoreAudioDeviceCatalog.deviceDiagnostic(restored))}"
            )
            return
        }

        if previousUID != Self.builtInMicrophoneFallbackUID,
           devices.contains(where: { $0.uid == Self.builtInMicrophoneFallbackUID }),
           setDefaultInput(Self.builtInMicrophoneFallbackUID, devices) {
            let fallback = devices.first { $0.uid == Self.builtInMicrophoneFallbackUID }
            onDidChangeDefaultInput()
            logger(
                "AUDIO SESSION_DEFAULT_INPUT phase=restored_fallback trigger=\(reason) " +
                    "target={\(CoreAudioDeviceCatalog.deviceDiagnostic(fallback))}"
            )
            return
        }

        logger(
            "AUDIO SESSION_DEFAULT_INPUT phase=restore_failed reason=previous_device_unavailable " +
                "trigger=\(reason)"
        )
    }
}
