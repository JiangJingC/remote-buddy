import AppKit
import AVFoundation
import Combine
import CoreAudio
import CoreBluetooth
import Foundation

extension BridgeAppModel {
    func refreshAudioDevices() {
        audio.deviceRefreshGeneration &+= 1
        let generation = audio.deviceRefreshGeneration
        AppLogger.shared.write("AUDIO DEVICES refresh_requested id=\(generation)")
        audio.preparationQueue.async { [weak self] in
            let devices = CoreAudioDeviceCatalog.outputDevices()
            let inputDevices = CoreAudioDeviceCatalog.inputDevices()
            let defaultInputUID = CoreAudioDeviceCatalog.defaultInputDevice()?.uid
            let diagnostic = Self.audioDevicesDiagnostic(devices)
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.started,
                      self.audio.deviceRefreshGeneration == generation
                else { return }
                self.publishAudioDevices(devices)
                self.audio.cachedInputDevices = inputDevices
                self.audio.cachedDefaultInputUID = defaultInputUID
                AppLogger.shared.write("AUDIO DEVICES refreshed id=\(generation) \(diagnostic)")
            }
        }
    }

    func refreshInputAudioDevicesSnapshot(completion: (@MainActor @Sendable () -> Void)? = nil) {
        audio.inputDeviceRefreshGeneration &+= 1
        let generation = audio.inputDeviceRefreshGeneration
        audio.preparationQueue.async { [weak self] in
            let inputDevices = CoreAudioDeviceCatalog.inputDevices()
            let defaultInputUID = CoreAudioDeviceCatalog.defaultInputDevice()?.uid
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.audio.inputDeviceRefreshGeneration == generation
                else { return }
                self.audio.cachedInputDevices = inputDevices
                self.audio.cachedDefaultInputUID = defaultInputUID
                completion?()
            }
        }
    }

    func startAudioSubsystem() {
        audio.startupGeneration &+= 1
        let generation = audio.startupGeneration
        audio.startupPending = true
        AppLogger.shared.write("AUDIO STARTUP scheduled id=\(generation)")
        // Start observing hardware and connecting Bluetooth immediately so a stalled HAL
        // enumeration never blocks Bluetooth remote connections or status menu responsiveness.
        startObservingAudioHardware()
        if !audio.suspensionState.suspendsHIDMonitoring {
            startBluetoothConnections()
        }
        // Device enumeration is the only work on this queue. Route ownership is decided
        // on the main actor after enumeration, using the user's current selection.
        audio.preparationQueue.async { [weak self] in
            let devices = CoreAudioDeviceCatalog.outputDevices()
            let inputDevices = CoreAudioDeviceCatalog.inputDevices()
            let defaultInputUID = CoreAudioDeviceCatalog.defaultInputDevice()?.uid
            let diagnostic = Self.audioDevicesDiagnostic(devices)
            AppLogger.shared.write("AUDIO DEVICES startup id=\(generation) \(diagnostic)")
            DispatchQueue.main.async { [weak self] in
                guard let self, self.started, self.audio.startupGeneration == generation else { return }
                self.audio.cachedInputDevices = inputDevices
                self.audio.cachedDefaultInputUID = defaultInputUID
                if !AppLogger.isTestProcess() {
                    self.defaultInputCoordinator.recoverInterruptedSessionIfNeeded()
                }
                self.prepareAudioStartup(generation: generation, devices: devices)
            }
        }
    }

    func prepareAudioStartup(generation: UInt64, devices: [AudioDeviceInfo],
        configureOutput: ((String, @escaping (Bool) -> Void) -> Void)? = nil) {
        guard started, audio.startupGeneration == generation else { return }
        audio.configurationGeneration &+= 1
        let configurationGeneration = audio.configurationGeneration
        if audio.suspensionState.suspendsHIDMonitoring || !allowsInFlightAudioConfiguration {
            finishAudioStartup(generation: generation, configurationGeneration: configurationGeneration,
                configured: false, devices: devices)
            return
        }
        let configure: (String, @escaping (Bool) -> Void) -> Void = configureOutput ?? { uid, completion in
            nonisolated(unsafe) let completion = completion
            self.audio.output.configureAsync(deviceUID: uid, completion: { completion($0) })
        }
        let deviceUID = settings.selectedAudioDeviceUID
        audio.beginConfiguration(
            generation: configurationGeneration,
            deviceUID: deviceUID,
            adoptExistingWaiters: allowsInFlightAudioConfiguration && started && !isTerminating
        )
        configureAudioOutputWithRetry(deviceUID: deviceUID,
            generation: configurationGeneration, configure: configure) { [weak self] configured in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let resolvedReady = self.started &&
                    !self.isTerminating &&
                    !self.audio.suspensionState.suspendsHIDMonitoring &&
                    self.allowsInFlightAudioConfiguration &&
                    self.audio.configurationGeneration == configurationGeneration &&
                    configured
                self.finishAudioStartup(generation: generation,
                    configurationGeneration: configurationGeneration, configured: resolvedReady,
                    devices: devices)
                self.audio.resolveConfigurationWaiters(
                    generation: configurationGeneration,
                    configured: resolvedReady
                )
            }
        }
    }

    func finishAudioStartup(generation: UInt64, configurationGeneration: UInt64,
        configured: Bool, devices: [AudioDeviceInfo]) {
        // stop() owns teardown. An old completion must never tear down a newer route.
        guard started, audio.startupGeneration == generation else { return }
        if audio.configurationGeneration == configurationGeneration {
            audioStatus = audio.output.status
            isAudioOutputReady = audio.output.isReadyForVoicePlayback
            isAudioOutputVerified = configured
        }
        audio.startupPending = false
        publishAudioDevices(devices)
        startObservingAudioHardware()
        releaseVirtualAudioOutputIfUnused(reason: "startup_complete")
        if !audio.suspensionState.suspendsHIDMonitoring, hidMonitoringInterrupted {
            applyHIDSettings()
        }
        if !audio.suspensionState.isSuspended {
            completeBluetoothResume(
                event: nil,
                reason: "startup_complete"
            )
        }
        if !audio.suspensionState.suspendsHIDMonitoring {
            startBluetoothConnections()
        }
        AppLogger.shared.write(
            "AUDIO REBIND finished reason=startup success=\(configured) status=\(audioStatus.key) " +
                "state={\(audio.output.diagnosticState())}"
        )
    }

    private func publishAudioDevices(_ devices: [AudioDeviceInfo]) {
        audioDevices = devices
        buddyMicrophoneStatus = BuddyMicrophoneDevicePolicy.status(in: devices)
    }

    nonisolated private static func audioDevicesDiagnostic(_ devices: [AudioDeviceInfo]) -> String {
        "outputs={\(CoreAudioDeviceCatalog.outputDevicesDiagnostic(devices))} " +
            CoreAudioDeviceCatalog.routeDiagnostic()
    }

    @MainActor func openVirtualMicrophoneSetupInstructions(using localization: LocalizationStore) {
        guard let instructions = localization.localizedURL(
            forResource: "VirtualMicrophoneSetup",
            withExtension: "md"
        ) else {
            return
        }
        NSWorkspace.shared.open(instructions)
    }

    func applyAudioSettings(
        reason: String = "settings_change",
        completion: @escaping (Bool) -> Void = { _ in }
    ) {
        stopLongRecording(reason: "audio_reconfigure")
        guard shouldKeepVirtualAudioActive else {
            releaseVirtualAudioOutputIfUnused(reason: reason)
            completion(false)
            return
        }
        configureVirtualAudioOutput(reason: reason, completion: completion)
    }

    func handleSystemAudioLifecycle(_ event: SystemAudioLifecycleEvent) {
        let changed = audio.suspensionState.apply(event)
        AppLogger.shared.write(
            "SYSTEM AUDIO event=\(event.rawValue) changed=\(changed) " +
                "suspended=\(audio.suspensionState.isSuspended) " +
                "reasons=\(audio.suspensionState.diagnostic) started=\(started) " +
                "ready_bridges=\(readyBluetoothBridgeCount) " +
                "configured_bridges=\(connections.bridges.count) " +
                "discovery_bridge=\(connections.discoveryBridge != nil) " +
                "bluetooth_voice=\(voiceSession.isActive) " +
                "long_recording=\(longRecordingRequested) audio_ready=\(isAudioOutputReady)"
        )
        if !started {
            audio.suspensionState.clearPendingSystemWakeRecovery()
        }
        guard started, changed else { return }
        setBluetoothSystemSuspended(
            audio.suspensionState.isSuspended,
            reason: event.rawValue
        )
        if event == .systemWillSleep || event == .sessionDidResignActive {
            HIDCompatibleShortcutSession.shared.flushPendingReleaseIfNeeded()
            let closeReason = event == .systemWillSleep ? "system_sleep" : "session_inactive"
            // Also cancels any in-flight common-phrase insertion and clears routing ownership.
            commonPhrases.close(reason: closeReason)
            suspendHIDMonitoring(reason: event.rawValue)
            suspendActiveAudio(reason: event.rawValue)
            return
        }
        if !event.isSuspending, hidMonitoringInterrupted, !audio.suspensionState.suspendsHIDMonitoring {
            applyHIDSettings()
        }
        guard !audio.startupPending else {
            AppLogger.shared.write(
                "SYSTEM AUDIO lifecycle_deferred event=\(event.rawValue) cause=audio_startup_pending " +
                    "suspended=\(audio.suspensionState.isSuspended)"
            )
            if !audio.suspensionState.isSuspended {
                completeBluetoothResume(
                    event: event,
                    reason: event.rawValue
                )
            }
            return
        }

        if event.isSuspending {
            if hasActiveVirtualAudioSource {
                AppLogger.shared.write(
                    "SYSTEM AUDIO suspend_deferred event=\(event.rawValue) " +
                        "bluetooth_voice=\(voiceSession.isActive) " +
                        "long_recording=\(longRecordingRequested)"
                )
                return
            }
            releaseVirtualAudioOutputIfUnused(reason: event.rawValue)
            return
        }

        guard !audio.suspensionState.isSuspended else {
            AppLogger.shared.write(
                "SYSTEM AUDIO resume_deferred event=\(event.rawValue) " +
                    "remaining_reasons=\(audio.suspensionState.diagnostic) " +
                    "suspends_hid=\(audio.suspensionState.suspendsHIDMonitoring) " +
                    "pending_system_wake=\(audio.suspensionState.pendingSystemWakeRecovery)"
            )
            return
        }
        if audio.needsDeviceRefreshOnResume {
            audio.needsDeviceRefreshOnResume = false
            refreshAudioDevices()
        }
        resumeVirtualAudioOutputIfNeeded(reason: event.rawValue)
        flushPendingVoiceToolMappingRefresh()
        completeBluetoothResume(
            event: event,
            reason: event.rawValue
        )
    }

    private func completeBluetoothResume(
        event: SystemAudioLifecycleEvent?,
        reason: String
    ) {
        let pendingSystemWake = audio.suspensionState.consumePendingSystemWakeRecovery()
        if BluetoothWakeRecoveryPolicy.shouldForceReconnect(
            event: event ?? .screenDidWake,
            pendingSystemWake: pendingSystemWake,
            started: started
        ) {
            recoverBluetoothVoiceLink(reason: "system_wake")
        } else if BluetoothWakeRecoveryPolicy.shouldRecoverVoiceLinkAfterResume(
                      started: started,
                      configuredBridgeCount: connections.bridges.count,
                      readyBridgeCount: readyBluetoothBridgeCount,
                      voiceLinkActive: hasActiveVirtualAudioSource
                  ) {
            AppLogger.shared.write(
                "SYSTEM AUDIO voice_link_recovery event=\(reason) " +
                    "cause=no_ready_bridge ready_bridges=0 " +
                    "configured_bridges=\(connections.bridges.count) " +
                    "discovery_bridge=\(connections.discoveryBridge != nil) " +
                    "audio_ready=\(isAudioOutputReady)"
            )
            recoverBluetoothVoiceLink(reason: "session_activated")
        }
        resumeBluetoothConnectionCyclesIfNeeded(reason: reason)
        if isConnected { voiceTapSession.resume() }
    }

    private func suspendActiveAudio(reason: String) {
        for bridge in connections.bridges.values {
            _ = bridge.requestMicrophoneClose()
            bridge.suspendVoiceTransferState()
        }
        if let discoveryBridge = connections.discoveryBridge {
            _ = discoveryBridge.requestMicrophoneClose()
            discoveryBridge.suspendVoiceTransferState()
        }
        // Hardware sleep and inactive user sessions cannot be deferred for an active voice source
        // or in-flight audio startup enumeration.
        if audio.startupPending { audio.needsDeviceRefreshOnResume = true }
        audio.startupGeneration &+= 1
        audio.startupPending = false
        audio.configurationGeneration &+= 1
        audio.cancelAllConfigurationWaiters()
        cancelVirtualAudioReleaseIfPending(trigger: "system_sleep")
        stopLongRecording(reason: "system_sleep")
        finishRC003VoiceExtensionTest(reason: "system_sleep")
        clearG9N9NSmartToggleState(reason: "system_sleep")
        voiceSession.pendingStart.cancel()
        voiceSession.stopRequested = false
        voiceSession.isActive = false
        voiceSession.activeDeviceIdentifier = nil
        voiceSession.commandAudio.cancel()
        voiceTapSession.suspend()
        releaseVoiceKeyIfNeeded()
        defaultInputCoordinator.restoreImmediately(reason: reason)
        endVoiceSessionIfNeeded()
        audio.output.stop()
        isAudioOutputReady = false
        AppLogger.shared.write("SYSTEM AUDIO suspended event=\(reason) active_sessions_ended=true")
    }

    func configureVirtualAudioOutput(
        reason: String,
        completion: @escaping (Bool) -> Void = { _ in }
    ) {
        configureVirtualAudioOutput(
            reason: reason,
            configureOutput: { uid, completion in
                nonisolated(unsafe) let completion = completion
                self.audio.output.configureAsync(deviceUID: uid, completion: { completion($0) })
            },
            completion: completion
        )
    }

    func configureVirtualAudioOutput(
        reason: String,
        configureOutput: @escaping (String, @escaping (Bool) -> Void) -> Void,
        completion: @escaping (Bool) -> Void = { _ in }
    ) {
        cancelVirtualAudioReleaseIfPending(trigger: "rebind_\(reason)")
        audio.virtualAudioReleaseGeneration &+= 1
        audio.configurationGeneration &+= 1
        let generation = audio.configurationGeneration
        let deviceUID = settings.selectedAudioDeviceUID
        let shouldAdoptWaiters = started && !isTerminating && allowsInFlightAudioConfiguration
        audio.beginConfiguration(
            generation: generation,
            deviceUID: deviceUID,
            adoptExistingWaiters: shouldAdoptWaiters
        )
        audio.addConfigurationWaiter(generation: generation, completion)
        audio.output.invalidateAudibilityCache()
        AppLogger.shared.write("AUDIO REBIND begin reason=\(reason) state={\(audio.output.diagnosticState())}")
        configureAudioOutputWithRetry(
            deviceUID: deviceUID,
            generation: generation,
            configure: configureOutput
        ) { [weak self] configured in
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.started,
                      !self.isTerminating,
                      self.allowsInFlightAudioConfiguration,
                      self.audio.configurationGeneration == generation
                else {
                    self.audio.resolveConfigurationWaiters(generation: generation, configured: false)
                    return
                }
                self.audioStatus = self.audio.output.status
                self.isAudioOutputReady = self.audio.output.isReadyForVoicePlayback
                self.isAudioOutputVerified = configured
                AppLogger.shared.write(
                    "AUDIO REBIND finished reason=\(reason) success=\(configured) status=\(self.audioStatus.key) " +
                        "ready=\(self.isAudioOutputReady) selected_available=\(self.selectedAudioDeviceIsAvailable) " +
                        "state={\(self.audio.output.diagnosticState())}"
                )
                self.updateVirtualAudioDeviceObservation()
                self.audio.resolveConfigurationWaiters(generation: generation, configured: configured)
                // Demand may have ended while HAL configuration was in flight.
                self.releaseVirtualAudioOutputIfUnused(reason: "rebind_complete_\(reason)")
            }
        }
    }

    /// A HAL route can still be settling immediately after launch or reconnect.
    /// Retry once, without requiring the user to repeat integration. A newer
    /// configuration, shutdown or idle release always takes precedence.
    func configureAudioOutputWithRetry(
        deviceUID: String,
        generation: UInt64,
        configure: ((String, @escaping (Bool) -> Void) -> Void)? = nil,
        scheduleRetry: @escaping (TimeInterval, @escaping () -> Void) -> Void = { delay, action in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: DispatchWorkItem(block: action))
        },
        completion: @escaping (Bool) -> Void
    ) {
        let configure: (String, @escaping (Bool) -> Void) -> Void = configure ?? { uid, completion in
            nonisolated(unsafe) let completion = completion
            self.audio.output.configureAsync(deviceUID: uid, completion: { completion($0) })
        }
        func attempt(retriesRemaining: Int) {
            guard self.started, self.audio.configurationGeneration == generation,
                  !self.isTerminating else { completion(false); return }
            configure(deviceUID) { [weak self] configured in
                DispatchQueue.main.async {
                    guard let self, self.started,
                          self.audio.configurationGeneration == generation,
                          !self.isTerminating else { completion(false); return }
                    guard !configured, retriesRemaining > 0, !deviceUID.isEmpty,
                          self.allowsInFlightAudioConfiguration,
                          self.audio.startupPending || self.shouldKeepVirtualAudioActive
                    else { completion(configured); return }
                    AppLogger.shared.write("AUDIO CONFIGURE retry_scheduled generation=\(generation) delay_ms=250 remaining=\(retriesRemaining)")
                    scheduleRetry(0.25) { [weak self] in
                        guard let self, self.started,
                              self.audio.configurationGeneration == generation,
                              !self.isTerminating, self.allowsInFlightAudioConfiguration,
                              self.audio.startupPending || self.shouldKeepVirtualAudioActive
                        else { completion(false); return }
                        attempt(retriesRemaining: retriesRemaining - 1)
                    }
                }
            }
        }
        attempt(retriesRemaining: 1)
    }

    @discardableResult
    func ensureVirtualAudioOutputReady(reason: String) -> Bool {
        if audio.output.isReadyForVoicePlayback {
            if let device = audio.output.actualDevice ?? audio.output.selectedDevice ?? BuddyMicrophoneDevicePolicy.resolveOutputDevice(for: settings.selectedAudioDeviceUID, in: audioDevices) {
                if audio.output.audibilityHealthy(for: device) {
                    isAudioOutputReady = true
                    AppLogger.shared.write(
                        "AUDIO HEALTH ready reason=\(reason) state={\(audio.output.diagnosticState())}"
                    )
                    return true
                }
            } else {
                isAudioOutputReady = true
                AppLogger.shared.write(
                    "AUDIO HEALTH ready reason=\(reason) state={\(audio.output.diagnosticState())}"
                )
                return true
            }
        }
        isAudioOutputReady = false
        if let activeGeneration = activeInFlightConfigurationGeneration(for: settings.selectedAudioDeviceUID) {
            cancelVirtualAudioReleaseIfPending(trigger: "coalesced_\(reason)")
            AppLogger.shared.write(
                "AUDIO HEALTH coalesced reason=\(reason) generation=\(activeGeneration) " +
                    "state={\(audio.output.diagnosticState())}"
            )
            return false
        }
        AppLogger.shared.write(
            "AUDIO HEALTH stale reason=\(reason) state={\(audio.output.diagnosticState())}"
        )
        configureVirtualAudioOutput(reason: reason)
        return false
    }

    func ensureVirtualAudioOutputReady(
        reason: String,
        completion: @escaping (Bool) -> Void
    ) {
        if audio.output.isReadyForVoicePlayback {
            if let device = audio.output.actualDevice ?? audio.output.selectedDevice ?? BuddyMicrophoneDevicePolicy.resolveOutputDevice(for: settings.selectedAudioDeviceUID, in: audioDevices) {
                if audio.output.audibilityHealthy(for: device) {
                    isAudioOutputReady = true
                    completion(true)
                    return
                }
            } else {
                isAudioOutputReady = true
                completion(true)
                return
            }
        }
        isAudioOutputReady = false
        if let activeGeneration = activeInFlightConfigurationGeneration(for: settings.selectedAudioDeviceUID) {
            cancelVirtualAudioReleaseIfPending(trigger: "coalesced_\(reason)")
            audio.addConfigurationWaiter(generation: activeGeneration, completion)
            AppLogger.shared.write(
                "AUDIO HEALTH coalesced reason=\(reason) generation=\(activeGeneration) " +
                    "state={\(audio.output.diagnosticState())}"
            )
            return
        }
        AppLogger.shared.write(
            "AUDIO HEALTH stale reason=\(reason) state={\(audio.output.diagnosticState())}"
        )
        configureVirtualAudioOutput(reason: reason, completion: completion)
    }

    /// Screen sleep defers virtual-audio suspension while an active voice/recording source
    /// is running, whereas system sleep and inactive sessions always cancel in-flight audio work.
    var allowsInFlightAudioConfiguration: Bool {
        !audio.suspensionState.isSuspended ||
            (!audio.suspensionState.suspendsHIDMonitoring && hasActiveVirtualAudioSource)
    }

    private func activeInFlightConfigurationGeneration(for deviceUID: String) -> UInt64? {
        guard started,
              !isTerminating,
              allowsInFlightAudioConfiguration,
              let activeGeneration = audio.activeConfigurationGeneration,
              activeGeneration == audio.configurationGeneration,
              audio.activeConfigurationDeviceUID == deviceUID
        else { return nil }
        return activeGeneration
    }

    func updateVirtualAudioDeviceObservation() {
        audio.stopObservingVirtualDevice()
        guard let listener = audio.registeredListener else { return }
        guard let device = audio.output.actualDevice ?? audio.output.selectedDevice ?? BuddyMicrophoneDevicePolicy.resolveOutputDevice(for: settings.selectedAudioDeviceUID, in: audioDevices) else { return }
        let generation = audio.observationGeneration
        let queue = audio.hardwareListenerQueue
        // A distinct registration per generation lets stale completions remove
        // only their own listener, even when the same device was reselected.
        let registration: AudioRuntime.Listener = { count, addresses in listener(count, addresses) }
        audio.deviceListener = registration
        audio.preparationQueue.async { [weak self] in
            let properties = Self.installDeviceObservation(device, queue: queue, listener: registration)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.audio.observationGeneration == generation else {
                    queue.async {
                        for (id, var address) in properties {
                            _ = AudioObjectRemovePropertyListenerBlock(id, &address, queue, registration)
                        }
                    }
                    return
                }
                self.audio.observedDeviceProperties = properties
            }
        }
    }

    nonisolated private static func installDeviceObservation(
        _ device: AudioDeviceInfo, queue: DispatchQueue, listener: @escaping AudioObjectPropertyListenerBlock
    ) -> [(objectID: AudioObjectID, address: AudioObjectPropertyAddress)] {
        var properties: [(objectID: AudioObjectID, address: AudioObjectPropertyAddress)] = []
        var observedDeviceIDs = [device.id]
        if let companion = CoreAudioDeviceCatalog.companionInputDevice(for: device), companion.id != device.id {
            observedDeviceIDs.append(companion.id)
        }
        let propertyConfigs: [(AudioObjectPropertySelector, AudioObjectPropertyScope)] = [
            (kAudioDevicePropertyMute, kAudioDevicePropertyScopeInput),
            (kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput),
            (kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyScopeInput),
            (kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyScopeOutput),
            (kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal),
        ]

        for deviceID in observedDeviceIDs {
            guard deviceID != AudioDeviceID(kAudioObjectUnknown), deviceID != 0 else { continue }
            for (selector, scope) in propertyConfigs {
                var address = AudioObjectPropertyAddress(
                    mSelector: selector,
                    mScope: scope,
                    mElement: kAudioObjectPropertyElementMain
                )
                guard AudioObjectHasProperty(deviceID, &address) else { continue }
                let result = AudioObjectAddPropertyListenerBlock(
                    deviceID,
                    &address,
                    queue,
                    listener
                )
                if result == noErr {
                    properties.append((objectID: deviceID, address: address))
                } else {
                    AppLogger.shared.write(
                        "AUDIO RECOVERY device_listener_failed selector=\(selector) scope=\(scope) " +
                            AppLogger.errorFields(domain: "os_status", code: Int(result))
                    )
                }
            }
        }
        return properties
    }

    static let observedHardwareSelectors: [AudioObjectPropertySelector] = [
        kAudioHardwarePropertyDevices,
        kAudioHardwarePropertyDefaultInputDevice,
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioHardwarePropertyDefaultSystemOutputDevice,
    ]

    func startObservingAudioHardware(
        registerSelector: ((AudioObjectPropertyAddress) -> OSStatus)? = nil
    ) {
        let observedSelectors = Set(audio.observedHardwareAddresses.map(\.mSelector))
        let missingSelectors = Self.observedHardwareSelectors.filter { !observedSelectors.contains($0) }
        guard !missingSelectors.isEmpty else { return }
        if audio.registeredListener == nil {
            audio.retainHardwareListener(audioHardwareListener)
        }
        let listener = audio.registeredListener ?? audioHardwareListener
        let register: (AudioObjectPropertyAddress) -> OSStatus =
            registerSelector ?? { [queue = audio.hardwareListenerQueue] address in
                var mutableAddress = address
                return AudioObjectAddPropertyListenerBlock(
                    AudioObjectID(kAudioObjectSystemObject),
                    &mutableAddress,
                    queue,
                    listener
                )
            }
        var addedAny = false
        for selector in missingSelectors {
            let address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let result = register(address)
            if result == noErr {
                audio.observedHardwareAddresses.append(address)
                addedAny = true
            } else {
                AppLogger.shared.write(
                    "AUDIO RECOVERY listener_failed selector=\(selector) " +
                        AppLogger.errorFields(domain: "os_status", code: Int(result))
                )
            }
        }
        if registerSelector == nil {
            updateVirtualAudioDeviceObservation()
        }
        if addedAny {
            AppLogger.shared.write("AUDIO ROUTE_MONITOR started properties=\(Self.audioHardwarePropertyNames(for: audio.observedHardwareAddresses))")
        }
    }

    func stopObservingAudioHardware() {
        if !audio.observedHardwareAddresses.isEmpty {
            AppLogger.shared.write("AUDIO ROUTE_MONITOR stopped properties=\(Self.audioHardwarePropertyNames(for: audio.observedHardwareAddresses))")
        }
        audio.stopObservingHardware()
    }

    func scheduleAudioRecovery(reason: String, details: String = "",
        schedule: ((TimeInterval, DispatchWorkItem) -> Void)? = nil) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.started else { return }
            guard !self.settings.selectedAudioDeviceUID.isEmpty else {
                AppLogger.shared.write("AUDIO RECOVERY ignored reason=\(reason) detail=\(details) no_selected_device")
                return
            }
            guard !AudioHardwareChangeProperties(details: details).affectsOnlyDefaultInput else {
                self.refreshAudioDevices()
                AppLogger.shared.write(
                    "AUDIO RECOVERY ignored reason=\(reason) detail=\(details) explicit_output_unchanged"
                )
                return
            }
            let deviceForAudibility = self.audio.output.actualDevice
                ?? self.audio.output.selectedDevice
                ?? BuddyMicrophoneDevicePolicy.resolveOutputDevice(for: self.settings.selectedAudioDeviceUID, in: self.audioDevices)
            if details.contains("device_mute") || details.contains("device_volume") {
                self.audio.output.invalidateAudibilityCache()
                self.isAudioOutputReady = false
            }
            let configurationHealthy = self.audio.output.isConfigurationHealthyForDiagnostics &&
                self.audio.output.audibilityHealthy(for: deviceForAudibility)
            guard !VirtualAudioRecoveryPolicy.shouldIgnoreDefaultSystemOutputChange(
                details: details,
                configurationHealthy: configurationHealthy
            ) else {
                self.refreshAudioDevices()
                if configurationHealthy {
                    self.isAudioOutputReady = true
                }
                AppLogger.shared.write(
                    "AUDIO RECOVERY ignored reason=\(reason) detail=\(details) " +
                        "explicit_output_healthy=true state={\(self.audio.output.diagnosticState())}"
                )
                return
            }
            guard self.shouldKeepVirtualAudioActive else {
                self.refreshAudioDevices()
                AppLogger.shared.write(
                    "AUDIO RECOVERY ignored reason=\(reason) detail=\(details) virtual_audio_inactive"
                )
                return
            }
            self.audio.recoveryCoalescingState.recordEvent(reason: reason)
            let urgent = self.hasActiveVirtualAudioSource && !configurationHealthy
            // Keep the first bounded recovery instead of extending its deadline for
            // every HAL notification. A stopped active stream bypasses the delay.
            if self.audio.recoveryWorkItem != nil && !urgent { return }
            self.audio.recoveryGeneration &+= 1
            let generation = self.audio.recoveryGeneration
            self.audio.recoveryWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self,
                      self.started,
                      self.audio.recoveryGeneration == generation
                else { return }
                self.audio.recoveryWorkItem = nil
                self.audio.preparationQueue.async { [weak self] in
                    let devices = CoreAudioDeviceCatalog.outputDevices()
                    DispatchQueue.main.async { [weak self] in
                        self?.completeAudioRecoveryDeviceRefresh(generation: generation, reason: reason,
                            details: details, devices: devices)
                    }
                }
            }
            self.audio.recoveryWorkItem = work
            if let schedule { schedule(urgent ? 0 : 1, work) }
            else { DispatchQueue.main.asyncAfter(deadline: .now() + (urgent ? 0 : 1), execute: work) }
        }
    }

    func completeAudioRecoveryDeviceRefresh(generation: UInt64, reason: String, details: String,
        devices: [AudioDeviceInfo], outputSnapshot: VirtualAudioOutputDiagnosticSnapshot? = nil,
        configureOutput: (@MainActor (@escaping (Bool) -> Void) -> Void)? = nil,
        diagnosticLog: @escaping @Sendable (String) -> Void = { AppLogger.shared.write($0) }
    ) {
        guard started, audio.recoveryGeneration == generation else { return }
        self.publishAudioDevices(devices)
        let startedAtUptime = ProcessInfo.processInfo.systemUptime
        let coalesced = self.audio.recoveryCoalescingState.consumePendingEvents()
        let effectiveReason = coalesced.includesHardwareChange
            ? "hardware_change"
            : reason
        diagnosticLog(
            "AUDIO RECOVERY operation_id=\(generation) phase=started result=pending " +
                "requested_reason=\(reason) effective_reason=\(effectiveReason) " +
                "detail=\(details) coalesced_events=\(coalesced.count) " +
                "includes_hardware_change=\(coalesced.includesHardwareChange)"
        )
        if let inFlightGeneration = activeInFlightConfigurationGeneration(for: settings.selectedAudioDeviceUID) {
            nonisolated(unsafe) let configureOutput = configureOutput
            diagnosticLog(
                "AUDIO RECOVERY operation_id=\(generation) phase=waiting result=pending " +
                    "reason=\(effectiveReason) in_flight_generation=\(inFlightGeneration) " +
                    "detail=\(details) coalesced_events=\(coalesced.count) " +
                    "includes_hardware_change=\(coalesced.includesHardwareChange) " +
                    "state={\(self.audio.output.diagnosticState())}"
            )
            self.audio.addConfigurationWaiter(generation: inFlightGeneration) { [weak self] _ in
                guard let self,
                      self.started,
                      !self.isTerminating,
                      self.allowsInFlightAudioConfiguration,
                      self.audio.recoveryGeneration == generation
                else { return }
                if coalesced.includesHardwareChange {
                    self.audio.preparationQueue.async { [weak self] in
                        let refreshedDevices = CoreAudioDeviceCatalog.outputDevices()
                        DispatchQueue.main.async { [weak self] in
                            guard let self,
                                  self.started,
                                  !self.isTerminating,
                                  self.allowsInFlightAudioConfiguration,
                                  self.audio.recoveryGeneration == generation
                            else { return }
                            self.publishAudioDevices(refreshedDevices)
                            self.evaluateAndApplyAudioRecovery(
                                generation: generation,
                                reason: reason,
                                effectiveReason: effectiveReason,
                                details: details,
                                coalesced: coalesced,
                                startedAtUptime: startedAtUptime,
                                outputSnapshot: outputSnapshot,
                                configureOutput: configureOutput,
                                diagnosticLog: diagnosticLog
                            )
                        }
                    }
                    return
                }
                self.evaluateAndApplyAudioRecovery(
                    generation: generation,
                    reason: reason,
                    effectiveReason: effectiveReason,
                    details: details,
                    coalesced: coalesced,
                    startedAtUptime: startedAtUptime,
                    outputSnapshot: outputSnapshot,
                    configureOutput: configureOutput,
                    diagnosticLog: diagnosticLog
                )
            }
            return
        }
        evaluateAndApplyAudioRecovery(
            generation: generation,
            reason: reason,
            effectiveReason: effectiveReason,
            details: details,
            coalesced: coalesced,
            startedAtUptime: startedAtUptime,
            outputSnapshot: outputSnapshot,
            configureOutput: configureOutput,
            diagnosticLog: diagnosticLog
        )
    }

    private func evaluateAndApplyAudioRecovery(
        generation: UInt64,
        reason: String,
        effectiveReason: String,
        details: String,
        coalesced: (count: Int, includesHardwareChange: Bool),
        startedAtUptime: TimeInterval,
        outputSnapshot: VirtualAudioOutputDiagnosticSnapshot? = nil,
        configureOutput: ((@escaping (Bool) -> Void) -> Void)? = nil,
        diagnosticLog: @escaping (String) -> Void = { AppLogger.shared.write($0) }
    ) {
        let snapshot = outputSnapshot ?? audio.output.diagnosticSnapshot()
        if finishUnneededAudioRecoveryIfNeeded(generation: generation, reason: effectiveReason,
            snapshot: snapshot, startedAtUptime: startedAtUptime, diagnosticLog: diagnosticLog) { return }
        let selectedDeviceAvailable = self.selectedAudioDeviceIsAvailable
        if selectedDeviceAvailable {
            let audibilityHealthy = snapshot.audibilityHealthy
            let configurationHealthy = snapshot.engineRunning &&
                snapshot.playerPlaying &&
                snapshot.boundToSelectedDevice == true &&
                audibilityHealthy
            guard self.audioRecoveryNeeded(
                engineNotificationOnly: reason == "engine_configuration_change" && !coalesced.includesHardwareChange,
                boundToSelectedDevice: snapshot.boundToSelectedDevice,
                configurationHealthy: configurationHealthy,
                hasActiveAudioSource: self.hasActiveVirtualAudioSource,
                pendingVoiceBufferCount: snapshot.pendingBuffers
            ) else {
                if configurationHealthy {
                    self.isAudioOutputReady = true
                }
                let ignoredReason = configurationHealthy
                    ? "configuration_healthy"
                    : "still_bound_idle"
                diagnosticLog(
                    "AUDIO RECOVERY operation_id=\(generation) phase=completed result=ignored " +
                        "reason=\(effectiveReason) decision=\(ignoredReason) " +
                        "detail=\(details) coalesced_events=\(coalesced.count) " +
                        "includes_hardware_change=\(coalesced.includesHardwareChange) " +
                        "active_audio=\(self.hasActiveVirtualAudioSource) " +
                        "pending_buffers=\(snapshot.pendingBuffers) pending_samples=\(snapshot.pendingSamples) " +
                        "engine_running=\(snapshot.engineRunning) player_playing=\(snapshot.playerPlaying) " +
                        "bound_to_selected=\(self.optionalDiagnosticBool(snapshot.boundToSelectedDevice)) " +
                        "audibility_healthy=\(audibilityHealthy) " +
                        "elapsed_ms=\(self.elapsedMilliseconds(since: startedAtUptime)) " +
                        "state={\(self.audio.output.diagnosticState())}"
                )
                self.audio.recoveryWorkItem = nil
                return
            }
        }
        diagnosticLog(
            "AUDIO RECOVERY operation_id=\(generation) phase=applying result=pending " +
                "reason=\(effectiveReason) detail=\(details) " +
                "coalesced_events=\(coalesced.count) " +
                "includes_hardware_change=\(coalesced.includesHardwareChange) " +
                "state={\(self.audio.output.diagnosticState())}"
        )
        let recordingGeneration = longRecordingGeneration
        let apply = configureOutput ?? {
            self.configureVirtualAudioOutput(reason: "recovery_\(effectiveReason)", completion: $0)
        }
        apply { [weak self] configured in
            guard let self,
                  self.audio.recoveryGeneration == generation
            else { return }
            let completedSnapshot = self.audio.output.diagnosticSnapshot()
            if self.finishUnneededAudioRecoveryIfNeeded(generation: generation, reason: effectiveReason,
                snapshot: completedSnapshot, startedAtUptime: startedAtUptime, diagnosticLog: diagnosticLog) { return }
            let ready = completedSnapshot.engineRunning &&
                completedSnapshot.playerPlaying &&
                completedSnapshot.boundToSelectedDevice == true &&
                completedSnapshot.audibilityHealthy
            self.isAudioOutputReady = ready
            // A successful rebind can precede a healthy diagnostic snapshot.
            if !configured, !ready, self.longRecordingGeneration == recordingGeneration,
               self.audio.activeConfigurationGeneration == nil {
                self.stopLongRecording(reason: "audio_recovery_failed")
            }
            diagnosticLog(
                "AUDIO RECOVERY operation_id=\(generation) phase=completed " +
                    "result=\(ready ? "ready" : "degraded") reason=\(effectiveReason) " +
                    "engine_running=\(completedSnapshot.engineRunning) " +
                    "player_playing=\(completedSnapshot.playerPlaying) " +
                    "bound_to_selected=\(self.optionalDiagnosticBool(completedSnapshot.boundToSelectedDevice)) " +
                    "audibility_healthy=\(completedSnapshot.audibilityHealthy) " +
                    "pending_buffers=\(completedSnapshot.pendingBuffers) " +
                    "pending_samples=\(completedSnapshot.pendingSamples) " +
                    "elapsed_ms=\(self.elapsedMilliseconds(since: startedAtUptime)) " +
                    "state={\(self.audio.output.diagnosticState())}"
            )
            self.audio.recoveryWorkItem = nil
        }
    }

    private func finishUnneededAudioRecoveryIfNeeded(
        generation: UInt64, reason: String,
        snapshot: VirtualAudioOutputDiagnosticSnapshot, startedAtUptime: TimeInterval,
        diagnosticLog: (String) -> Void
    ) -> Bool {
        guard !shouldKeepVirtualAudioActive else { return false }
        // Once source demand ends, retain the existing bounded drain instead
        // of rebuilding an engine or reporting a failure.
        let draining = snapshot.pendingBuffers > 0
        if draining { releaseVirtualAudioOutputIfUnused(reason: "recovery_\(reason)") }
        diagnosticLog(
            "AUDIO RECOVERY operation_id=\(generation) phase=completed result=ignored " +
                "reason=\(reason) decision=\(draining ? "virtual_audio_draining" : "virtual_audio_inactive") " +
                "pending_buffers=\(snapshot.pendingBuffers) pending_samples=\(snapshot.pendingSamples) " +
                "elapsed_ms=\(elapsedMilliseconds(since: startedAtUptime))"
        )
        audio.recoveryWorkItem = nil
        return true
    }

    func audioRecoveryNeeded(
        engineNotificationOnly: Bool,
        boundToSelectedDevice: Bool?,
        configurationHealthy: Bool,
        hasActiveAudioSource: Bool,
        pendingVoiceBufferCount: Int
    ) -> Bool {
        if configurationHealthy { return false }
        if !engineNotificationOnly { return true }
        return AudioEngineConfigurationChangePolicy.needsRecovery(
            boundToSelectedDevice: boundToSelectedDevice,
            configurationHealthy: configurationHealthy,
            hasActiveAudioSource: hasActiveAudioSource,
            pendingVoiceBufferCount: pendingVoiceBufferCount)
    }

    nonisolated static func audioHardwarePropertyNames(
        count: UInt32,
        addresses: UnsafePointer<AudioObjectPropertyAddress>
    ) -> String {
        guard count > 0 else { return "none" }
        return (0..<Int(count))
            .map { audioHardwarePropertyName(addresses[$0].mSelector) }
            .joined(separator: ",")
    }

    nonisolated static func audioHardwarePropertyNames(
        for addresses: [AudioObjectPropertyAddress]
    ) -> String {
        addresses.map { audioHardwarePropertyName($0.mSelector) }.joined(separator: ",")
    }

    nonisolated private static func audioHardwarePropertyName(
        _ selector: AudioObjectPropertySelector
    ) -> String {
        switch selector {
        case kAudioHardwarePropertyDevices:
            return "devices"
        case kAudioHardwarePropertyDefaultInputDevice:
            return "default_input"
        case kAudioHardwarePropertyDefaultOutputDevice:
            return "default_output"
        case kAudioHardwarePropertyDefaultSystemOutputDevice:
            return "default_system_output"
        case kAudioDevicePropertyMute:
            return "device_mute"
        case kAudioDevicePropertyVolumeScalar:
            return "device_volume"
        case kAudioDevicePropertyDeviceIsAlive:
            return "device_is_alive"
        default:
            return "selector_\(selector)"
        }
    }

}
