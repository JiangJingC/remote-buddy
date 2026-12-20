import Foundation
import Testing
@testable import RemoteBuddy

@Suite("Voice session temporary default input switching")
@MainActor
struct VoiceSessionDefaultInputCoordinatorTests {
    private final class MockAudioInputState {
        let newmine = AudioDeviceInfo(id: 41, uid: "Newmine_USB_UID", name: "Newmine")
        let buddyMic = AudioDeviceInfo(id: 77, uid: BuddyMicrophoneDevicePolicy.deviceUID, name: BuddyMicrophoneDevicePolicy.deviceName)
        let orayVirtual = AudioDeviceInfo(id: 88, uid: "OrayVirtualAudioDevice_UID", name: "OrayVirtualAudioDevice")
        let builtIn = AudioDeviceInfo(id: 12, uid: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone")
        let airPods = AudioDeviceInfo(id: 99, uid: "AirPods_UID", name: "AirPods Pro")

        var devices: [AudioDeviceInfo]
        var currentUID: String?
        var switchHistory: [String] = []
        var refreshNotifications = 0

        init(includeBuiltIn: Bool = false) {
            var initial = [newmine, buddyMic, orayVirtual]
            if includeBuiltIn {
                initial.append(builtIn)
            }
            self.devices = initial
            self.currentUID = newmine.uid
        }

        var currentDevice: AudioDeviceInfo? {
            guard let currentUID else { return nil }
            return devices.first { $0.uid == currentUID }
        }

        func setDefault(uid: String, available: [AudioDeviceInfo]) -> Bool {
            guard available.contains(where: { $0.uid == uid }) else { return false }
            currentUID = uid
            switchHistory.append(uid)
            return true
        }
    }

    private func makeCoordinator(
        audio: MockAudioInputState,
        clock: ControlledTestScheduler,
        defaults: UserDefaults = EphemeralUserDefaults(),
        isEnabled: @escaping () -> Bool = { true }
    ) -> VoiceSessionDefaultInputCoordinator {
        VoiceSessionDefaultInputCoordinator(
            isEnabled: isEnabled,
            currentDefaultInput: { audio.currentDevice },
            availableInputDevices: { audio.devices },
            setDefaultInput: { uid, available in audio.setDefault(uid: uid, available: available) },
            defaults: defaults,
            settleDelay: 0.06,
            restoreDelay: 0.15,
            schedule: clock.voiceSchedule,
            logger: { _ in },
            onDidChangeDefaultInput: { audio.refreshNotifications += 1 }
        )
    }

    @Test func holdModeSwitchesBeforeKeyDownAndRestoresAfterKeyUpGraceWindow() throws {
        let defaults = EphemeralUserDefaults()
        let settings = AppSettings(defaults: defaults)
        #expect(settings.temporaryDefaultInputSwitchEnabled == true)
        settings.setOnboardingVoiceTool(.chatterfly)
        settings.voiceKeyMode = .suggestedShortcut
        settings.voiceTapModeEnabled = false

        let model = BridgeAppModel(settings: settings, initialAudioDevices: [])
        model.voiceToolAvailabilityChecker = { _ in .available }
        let audio = MockAudioInputState()
        let clock = ControlledTestScheduler()
        model.defaultInputCoordinator = makeCoordinator(
            audio: audio,
            clock: clock,
            defaults: defaults,
            isEnabled: { settings.temporaryDefaultInputSwitchEnabled }
        )

        var observedKeyEdges: [(down: Bool, activeMicUID: String?)] = []
        var activationDone: Bool?
        let accepted = model.updateVoiceKeyState(
            streaming: true,
            forceSoftware: true,
            keySetter: { _, down in
                observedKeyEdges.append((down, audio.currentUID))
                return true
            },
            completion: { activationDone = $0 }
        )
        #expect(accepted)
        // CoreAudio switched immediately, but shortcut key-down waits 60ms for IPC propagation.
        #expect(audio.currentUID == BuddyMicrophoneDevicePolicy.deviceUID)
        #expect(observedKeyEdges.isEmpty)
        #expect(activationDone == nil)

        clock.advance(to: 59)
        #expect(observedKeyEdges.isEmpty)

        clock.advance(to: 60)
        #expect(activationDone == true)
        #expect(observedKeyEdges.count == 1)
        #expect(observedKeyEdges[0].down == true)
        #expect(observedKeyEdges[0].activeMicUID == BuddyMicrophoneDevicePolicy.deviceUID)

        // Releasing the remote voice key sends key-up while BuddyMic is still active,
        // then restores Newmine after the 150ms post-release grace window.
        let released = model.updateVoiceKeyState(
            streaming: false,
            forceSoftware: true,
            keySetter: { _, down in
                observedKeyEdges.append((down, audio.currentUID))
                return true
            }
        )
        #expect(released)
        #expect(observedKeyEdges.count == 2)
        #expect(observedKeyEdges[1].down == false)
        #expect(observedKeyEdges[1].activeMicUID == BuddyMicrophoneDevicePolicy.deviceUID)
        #expect(audio.currentUID == BuddyMicrophoneDevicePolicy.deviceUID)

        clock.advance(to: 209)
        #expect(audio.currentUID == BuddyMicrophoneDevicePolicy.deviceUID)

        clock.advance(to: 210)
        #expect(audio.currentUID == audio.newmine.uid)
        #expect(audio.switchHistory == [BuddyMicrophoneDevicePolicy.deviceUID, audio.newmine.uid])
        #expect(defaults.string(forKey: VoiceSessionDefaultInputCoordinator.pendingRestoreDefaultsKey) == nil)
    }

    @Test func quickReleaseDuringSettleWindowCancelsKeyDownAndRestoresImmediately() {
        let defaults = EphemeralUserDefaults()
        let settings = AppSettings(defaults: defaults)
        settings.setOnboardingVoiceTool(.chatterfly)
        settings.voiceKeyMode = .suggestedShortcut
        let model = BridgeAppModel(settings: settings, initialAudioDevices: [])
        model.voiceToolAvailabilityChecker = { _ in .available }
        let audio = MockAudioInputState()
        let clock = ControlledTestScheduler()
        model.defaultInputCoordinator = makeCoordinator(audio: audio, clock: clock, defaults: defaults)

        var keyEvents: [Bool] = []
        var activationResult: Bool?
        #expect(model.updateVoiceKeyState(
            streaming: true,
            forceSoftware: true,
            keySetter: { _, down in keyEvents.append(down); return true },
            completion: { activationResult = $0 }
        ))
        #expect(audio.currentUID == BuddyMicrophoneDevicePolicy.deviceUID)
        #expect(keyEvents.isEmpty)

        clock.advance(to: 25)
        #expect(model.updateVoiceKeyState(
            streaming: false,
            forceSoftware: true,
            keySetter: { _, down in keyEvents.append(down); return true }
        ))
        #expect(activationResult == false)
        #expect(keyEvents.isEmpty)
        #expect(audio.currentUID == audio.newmine.uid)

        clock.runAll()
        #expect(keyEvents.isEmpty)
        #expect(audio.currentUID == audio.newmine.uid)
    }

    @Test func rapidBackToBackSessionsCoalesceWithoutFlappingDefaultMicrophone() {
        let audio = MockAudioInputState()
        let clock = ControlledTestScheduler()
        let coordinator = makeCoordinator(audio: audio, clock: clock)

        var firstReady = false
        coordinator.prepareForVoiceSession(owner: .heldVoiceKey) { firstReady = true }
        #expect(!firstReady)
        clock.advance(to: 60)
        #expect(firstReady)
        #expect(audio.currentUID == BuddyMicrophoneDevicePolicy.deviceUID)

        coordinator.endVoiceSession(owner: .heldVoiceKey, reason: "key_up")
        clock.advance(to: 120) // 60ms < 150ms restore grace window
        #expect(audio.currentUID == BuddyMicrophoneDevicePolicy.deviceUID)

        var secondReady = false
        coordinator.prepareForVoiceSession(owner: .heldVoiceKey) { secondReady = true }
        // Already settled on BuddyMic -> zero extra latency and no extra CoreAudio switch!
        #expect(secondReady)
        #expect(audio.switchHistory == [BuddyMicrophoneDevicePolicy.deviceUID])

        clock.advance(to: 300)
        #expect(audio.currentUID == BuddyMicrophoneDevicePolicy.deviceUID)

        coordinator.endVoiceSession(owner: .heldVoiceKey, reason: "key_up")
        clock.advance(to: 450)
        #expect(audio.currentUID == audio.newmine.uid)
        #expect(audio.switchHistory == [BuddyMicrophoneDevicePolicy.deviceUID, audio.newmine.uid])
    }

    @Test func alreadySelectedBuddyMicRemainsUnmanagedAndUntouched() {
        let audio = MockAudioInputState()
        audio.currentUID = BuddyMicrophoneDevicePolicy.deviceUID
        let clock = ControlledTestScheduler()
        let coordinator = makeCoordinator(audio: audio, clock: clock)

        var readySynchronously = false
        coordinator.prepareForVoiceSession(owner: .heldVoiceKey) { readySynchronously = true }
        #expect(readySynchronously)
        #expect(!coordinator.isManagingDefaultInput)
        #expect(audio.switchHistory.isEmpty)

        coordinator.endVoiceSession(owner: .heldVoiceKey, reason: "key_up")
        clock.runAll()
        #expect(audio.currentUID == BuddyMicrophoneDevicePolicy.deviceUID)
        #expect(audio.switchHistory.isEmpty)
    }

    @Test func tapModeSwitchesAfterDestinationValidationAndSkipsOnSensitiveField() {
        let defaults = EphemeralUserDefaults()
        let settings = AppSettings(defaults: defaults)
        settings.setOnboardingVoiceTool(.typeless)
        settings.voiceKeyMode = .rightOption
        settings.voiceTapModeEnabled = true

        let model = BridgeAppModel(settings: settings, initialAudioDevices: [])
        model.voiceToolAvailabilityChecker = { _ in .available }
        model.preferredInputSourceMonitor = PreferredInputSourceMonitor(
            voiceTool: { .typeless },
            installMonitor: { _ in nil },
            logger: { _ in }
        )
        let audio = MockAudioInputState()
        let clock = ControlledTestScheduler()
        model.defaultInputCoordinator = makeCoordinator(audio: audio, clock: clock, defaults: defaults)

        // 1. Sensitive password field cancels before default input is ever touched.
        var sensitive = true
        model.voiceInputDestinationCoordinator = VoiceInputDestinationCoordinator(
            schedule: clock.voiceSchedule,
            snapshot: {
                VoiceInputDestinationSnapshot(
                    bundleIdentifier: "com.example.app",
                    role: sensitive ? "AXSecureTextField" : "AXTextArea",
                    subrole: "",
                    enabled: true,
                    editable: true,
                    protectedContent: sensitive,
                    semanticText: ""
                )
            }
        )

        var tapEdges: [(pressed: Bool, micUID: String?)] = []
        model.voiceTapTrigger = VoiceTapTrigger(selectedMode: { .rightOption }, setKey: { _, pressed in
            tapEdges.append((pressed, audio.currentUID))
            return true
        })
        model.voiceTapSession = model.makeVoiceTapSession(schedule: clock.voiceSchedule)
        model.voiceTapSession.setEnabled(true)

        #expect(model.voiceTapSession.startVoice())
        clock.runAll()
        #expect(tapEdges.isEmpty)
        #expect(audio.switchHistory.isEmpty)
        #expect(audio.currentUID == audio.newmine.uid)

        // 2. Normal editable field switches to BuddyMic, settles 60ms, fires start & stop taps, then restores.
        sensitive = false
        #expect(model.voiceTapSession.startVoice())
        #expect(audio.currentUID == BuddyMicrophoneDevicePolicy.deviceUID)
        #expect(tapEdges.isEmpty)

        clock.advance(to: 60)
        #expect(tapEdges.count == 1 && tapEdges[0].pressed == true && tapEdges[0].micUID == BuddyMicrophoneDevicePolicy.deviceUID)
        clock.advance(to: 180)
        #expect(tapEdges.count == 2 && tapEdges[1].pressed == false)

        #expect(model.voiceTapSession.stopVoice())
        clock.runAll()
        #expect(tapEdges.count == 4)
        #expect(tapEdges[2].micUID == BuddyMicrophoneDevicePolicy.deviceUID)
        #expect(tapEdges[3].micUID == BuddyMicrophoneDevicePolicy.deviceUID)
        #expect(audio.currentUID == audio.newmine.uid)
    }

    @Test func externalDeviceChangeAndUnpluggedDeviceFallbackBehaveSafely() {
        // 1. User connects AirPods mid-session -> do not clobber AirPods on session end.
        let externalAudio = MockAudioInputState()
        externalAudio.devices.append(externalAudio.airPods)
        let clock1 = ControlledTestScheduler()
        let coordinator1 = makeCoordinator(audio: externalAudio, clock: clock1)

        coordinator1.prepareForVoiceSession(owner: .heldVoiceKey) {}
        clock1.runAll()
        #expect(externalAudio.currentUID == BuddyMicrophoneDevicePolicy.deviceUID)

        externalAudio.currentUID = externalAudio.airPods.uid
        coordinator1.endVoiceSession(owner: .heldVoiceKey, reason: "key_up", immediate: true)
        #expect(externalAudio.currentUID == externalAudio.airPods.uid)

        // 2. Unplugged USB mic on Mac mini without built-in mic does NOT switch to OrayVirtualAudioDevice.
        let miniAudio = MockAudioInputState(includeBuiltIn: false)
        let clock2 = ControlledTestScheduler()
        let coordinator2 = makeCoordinator(audio: miniAudio, clock: clock2)

        coordinator2.prepareForVoiceSession(owner: .heldVoiceKey) {}
        clock2.runAll()
        miniAudio.devices.removeAll { $0.uid == miniAudio.newmine.uid }
        coordinator2.restoreImmediately(reason: "unplugged_test")
        #expect(miniAudio.currentUID == BuddyMicrophoneDevicePolicy.deviceUID)
        #expect(!miniAudio.switchHistory.contains(miniAudio.orayVirtual.uid))

        // 3. Unplugged USB mic on MacBook with BuiltInMicrophoneDevice falls back to built-in mic.
        let laptopAudio = MockAudioInputState(includeBuiltIn: true)
        let clock3 = ControlledTestScheduler()
        let coordinator3 = makeCoordinator(audio: laptopAudio, clock: clock3)

        coordinator3.prepareForVoiceSession(owner: .heldVoiceKey) {}
        clock3.runAll()
        laptopAudio.devices.removeAll { $0.uid == laptopAudio.newmine.uid }
        coordinator3.restoreImmediately(reason: "unplugged_laptop")
        #expect(laptopAudio.currentUID == laptopAudio.builtIn.uid)
    }

    @Test func crashRecoveryAndAppStopRestoreSavedPhysicalMicrophone() {
        let defaults = EphemeralUserDefaults()
        let audio = MockAudioInputState()
        let clock = ControlledTestScheduler()

        // Simulate crash (SIGKILL) while default input was switched to BuddyMic.
        let crashedCoordinator = makeCoordinator(audio: audio, clock: clock, defaults: defaults)
        crashedCoordinator.prepareForVoiceSession(owner: .heldVoiceKey) {}
        #expect(audio.currentUID == BuddyMicrophoneDevicePolicy.deviceUID)
        #expect(defaults.string(forKey: VoiceSessionDefaultInputCoordinator.pendingRestoreDefaultsKey) == audio.newmine.uid)

        // Fresh launch recovers Newmine automatically.
        let relaunchedCoordinator = makeCoordinator(audio: audio, clock: clock, defaults: defaults)
        relaunchedCoordinator.recoverInterruptedSessionIfNeeded()
        #expect(audio.currentUID == audio.newmine.uid)
        #expect(defaults.string(forKey: VoiceSessionDefaultInputCoordinator.pendingRestoreDefaultsKey) == nil)

        // App stop during active session restores synchronously without waiting for 150ms timer.
        let settings = AppSettings(defaults: defaults)
        let model = BridgeAppModel(settings: settings, initialAudioDevices: [])
        model.defaultInputCoordinator = relaunchedCoordinator
        relaunchedCoordinator.prepareForVoiceSession(owner: .heldVoiceKey) {}
        #expect(audio.currentUID == BuddyMicrophoneDevicePolicy.deviceUID)
        model.stop()
        #expect(audio.currentUID == audio.newmine.uid)
    }
}
