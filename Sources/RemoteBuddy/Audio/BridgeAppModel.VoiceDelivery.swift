import AppKit
import AVFoundation
import Combine
import CoreAudio
import CoreBluetooth
import Foundation

extension BridgeAppModel {
    /// Includes pending activation and draining tails, before their async callbacks
    /// publish isStreaming. Device-level identity checks remain at each entry.
    func canAcceptNewVoiceSession() -> Bool {
        !isTerminating && !audio.suspensionState.isSuspended &&
            voiceKeyReleaseRetry == nil &&
            voiceSession.pendingKeyRelease == nil
    }

    func resetCurrentVoiceSampleReceipt() {
        guard remoteInput.hasReceivedCurrentVoiceSamples else { return }
        remoteInput.hasReceivedCurrentVoiceSamples = false
    }

    func publishCurrentVoiceSampleReceiptIfNeeded(sampleCount: Int) {
        guard VoiceSamplePresentationPolicy.shouldPublishReceipt(
            hasReceivedSamples: remoteInput.hasReceivedCurrentVoiceSamples,
            sampleCount: sampleCount
        ) else { return }
        remoteInput.hasReceivedCurrentVoiceSamples = true
    }

    func voiceAudioDeliveryDiagnosticSnapshot() -> VoiceAudioDeliveryDiagnostic {
        var diagnostic = voiceSession.voiceAudioDeliveryDiagnostic
        diagnostic.observeOutput(audio.output.diagnosticSnapshot(
            deliveryGeneration: diagnostic.generation
        ))
        return diagnostic
    }

    func preserveCompletedVoiceAudioDelivery() {
        let diagnostic = voiceAudioDeliveryDiagnosticSnapshot()
        guard diagnostic.result == .deliveredToSelectedDevice else { return }
        voiceSession.voiceAudioDeliveryDiagnostic = diagnostic
    }

    func recordVoiceAudioReceipt(
        samples: [Int16],
        route: VoiceAudioDeliveryRoute
    ) {
        guard !samples.isEmpty, voiceSession.voiceAudioDeliveryDiagnostic.generation > 0 else { return }
        voiceSession.voiceAudioDeliveryDiagnostic.route = route
        voiceSession.voiceAudioDeliveryDiagnostic.receivedBatches += 1
        voiceSession.voiceAudioDeliveryDiagnostic.receivedSamples += samples.count
        if voiceSession.voiceAudioDeliveryDiagnostic.receivedBatches == 1 {
            voiceSession.voiceAudioDeliveryDiagnostic.outputAtObservation = audio.output.diagnosticSnapshot(
                deliveryGeneration: voiceSession.voiceAudioDeliveryDiagnostic.generation
            )
        }
    }

    func recordVoiceAudioEnqueueOutcome(
        accepted: Bool,
        deliveryGeneration: Int
    ) {
        guard !accepted,
              deliveryGeneration > 0,
              voiceSession.voiceAudioDeliveryDiagnostic.generation == deliveryGeneration
        else { return }
        voiceSession.voiceAudioDeliveryDiagnostic.enqueueFailures += 1
        voiceSession.voiceAudioDeliveryDiagnostic.outputAtObservation = audio.output.diagnosticSnapshot(
            deliveryGeneration: deliveryGeneration
        )
    }

    func enqueueVoiceTapAudio(_ samples: [Int16], isPreRoll: Bool = false) {
        let deliveryGeneration = voiceSession.voiceAudioDeliveryDiagnostic.generation
        let accepted = audio.output.enqueue(
            samples: samples,
            deliveryGeneration: deliveryGeneration,
            isPreRoll: isPreRoll
        )
        recordVoiceAudioEnqueueOutcome(
            accepted: accepted,
            deliveryGeneration: deliveryGeneration
        )
        if !accepted {
            voiceSession.bluetoothVoiceEnqueueFailureCount += 1
        }
    }

    func beginVoiceSessionIfNeeded() {
        guard !isTerminating, !isStreaming else { return }

        let source = currentVoiceSource
        let sessionID = UUID()
        voiceSession.voiceAudioDeliveryGeneration &+= 1
        let audioSnapshot = audio.output.diagnosticSnapshot(
            deliveryGeneration: voiceSession.voiceAudioDeliveryGeneration
        )
        voiceSession.voiceAudioDeliveryDiagnostic = VoiceAudioDeliveryDiagnostic(
            generation: voiceSession.voiceAudioDeliveryGeneration,
            source: source.rawValue,
            outputAtStart: audioSnapshot,
            outputAtObservation: audioSnapshot,
            countersAtStart: audioSnapshot.counters
        )
        activeVoiceSource = source
        voiceSession.voiceSessionID = sessionID
        isStreaming = true
    }

    func endVoiceSessionIfNeeded(flushAudio: Bool = true, applyPendingMappings: (() -> Void)? = nil) {
        defer { flushPendingVoiceToolMappingRefresh(applyMappings: applyPendingMappings) }
        guard !voiceSession.isActive,
              isStreaming
        else { return }
        voiceSession.voiceSessionID = nil
        voiceSession.voiceAudioDeliveryDiagnostic.sessionEnded = true
        voiceSession.voiceAudioDeliveryDiagnostic.outputAtObservation = audio.output.diagnosticSnapshot(
            deliveryGeneration: voiceSession.voiceAudioDeliveryDiagnostic.generation
        )
        isStreaming = false
        activeVoiceSource = nil
        if flushAudio {
            audio.output.endSession()
        }

    }

    private var currentVoiceSource: RemoteInputSource { voiceSession.isActive ? .bluetoothRemote : .unknown }

    @discardableResult
    func applyVoiceFunctionMapping(
        neutralizeVoiceKey: Bool,
        suppressPowerKey: Bool
    ) -> Bool {
        voiceFunctionMapper.additionalIdentities = Set(settings.compatibleHIDIdentities(for: [.xiaomi]))
        voiceFunctionMapper.t1Identities = Set(settings.compatibleHIDIdentities(for: [.t1Remote]))
        let applied = voiceFunctionMapper.apply(
            suppressPowerKey: suppressPowerKey,
            neutralizeVoiceKey: neutralizeVoiceKey
        )
        if !isStreaming {
            isVoiceTriggerEnabled = applied
            voiceShortcutStatus = LocalizedMessage(
                applied
                    ? "voice_button.status.\(settings.effectiveVoiceKeyMode.statusIdentifier)_enabled"
                    : "voice_button.status.waiting"
            )
        }
        return voiceFunctionMapper.isPowerKeySuppressed
    }

    @discardableResult
    // Main-queue state transitions; source activation completes without a nested run loop.
    func updateVoiceKeyState(
        streaming: Bool,
        forceSoftware: Bool,
        keySetter: ((VoiceKeyMode, Bool) -> Bool)? = nil,
        completion: @escaping (Bool) -> Void = { _ in }
    ) -> Bool {
        let resolvedKeySetter = keySetter ?? voiceKeyStateSetter ?? {
            KeyboardInjector.setVoiceKeyPressed($0, isPressed: $1)
        }
        guard !streaming || (!audio.suspensionState.isSuspended && voiceKeyReleaseRetry == nil) else {
            completion(false)
            return false
        }
        if !streaming {
            voiceSession.pendingKeyRelease = nil
            applicationIntegrationController.cancelPending()
        } else if !ensureVoiceToolApplicationAvailable() {
            completion(false)
            return false
        }
        // Tap conversion owns the full shortcut transaction; do not also hold its keys.
        if streaming && settings.effectiveVoiceTapModeEnabled {
            completion(true)
            return true
        }
        let mode = streaming
            ? settings.effectiveVoiceKeyMode
            : (heldVoiceKeyMode ?? pendingVoiceKeyMode ?? settings.effectiveVoiceKeyMode)
        guard forceSoftware || !mode.usesHardwareMapping || requiresOrderedVoiceFn else {
            if streaming {
                clearApplicationIntegrationStatus()
                defaultInputCoordinator.prepareForVoiceSession(owner: .hardwareVoiceKey) { }
            } else {
                defaultInputCoordinator.endVoiceSession(owner: .hardwareVoiceKey, reason: "hardware_voice_stop")
            }
            completion(true)
            return true
        }
        if VoiceKeyPendingDownPolicy.shouldRejectStart(
            streaming: streaming,
            pendingDown: pendingVoiceKeyMode != nil || voiceKeyActivationInProgress
        ) {
            AppLogger.shared.write("VOICE KEY start_rejected reason=pending_down")
            completion(false)
            return false
        }
        guard let transition = voiceKeyLatch.transition(streaming: streaming) else {
            completion(true)
            return true
        }
        let shouldHold = transition == .press
        if shouldHold {
            clearApplicationIntegrationStatus()
            pendingVoiceKeyMode = mode
            voiceKeyActivationInProgress = true
            voiceKeyActivationGeneration &+= 1
            let generation = voiceKeyActivationGeneration
            pendingVoiceKeyActivationCompletion = completion
            voiceSession.commandAudio.begin(maximumSampleCount:
                settings.hasAnyEnabledApplicationIntegration ? VoicePlaybackQueueCapacity.maximumPreRollSamples : nil)
            var immediateResult: Bool?
            let initialIntegrationTarget = applicationIntegrationController.currentVoiceInputTarget()
            if let initialIntegrationTarget,
               applicationIntegrationController.isEnabledVoiceInputTarget(initialIntegrationTarget) {
                recordApplicationIntegrationStatus(.waiting)
            }
            var integrationTarget = initialIntegrationTarget
            let activationCompleted: (Bool) -> Void = { [weak self] activated in
                guard let self else { completion(false); return }
                guard self.voiceKeyActivationGeneration == generation,
                      self.voiceKeyActivationInProgress else { immediateResult = false; return }
                self.voiceKeyActivationInProgress = false
                let finish = self.pendingVoiceKeyActivationCompletion
                self.pendingVoiceKeyActivationCompletion = nil
                defer { self.flushPendingVoiceToolMappingRefresh() }
                let targetChanged = integrationTarget.map {
                    !self.applicationIntegrationController.isCurrentVoiceInputTarget($0)
                } ?? false
                guard activated, !targetChanged, !self.isTerminating, !self.audio.suspensionState.isSuspended,
                      self.pendingVoiceKeyMode == mode else {
                    self.pendingVoiceKeyMode = nil
                    self.voiceSession.commandAudio.cancel()
                    self.voiceKeyLatch.rollback(transition)
                    self.preferredInputSourceMonitor.endVoiceSession()
                    self.defaultInputCoordinator.endVoiceSession(
                        owner: .heldVoiceKey,
                        reason: "activation_cancelled",
                        immediate: true
                    )
                    if targetChanged {
                        self.recordApplicationIntegrationStatus(.cancelled(.targetChanged))
                    } else {
                        self.completeApplicationIntegrationVoiceTrigger(started: false)
                    }
                    immediateResult = false
                    finish?(false)
                    return
                }
                let submitted = self.submitVoiceKeyState(
                    mode: mode,
                    shouldHold: true,
                    transition: transition,
                    keySetter: resolvedKeySetter
                )
                immediateResult = submitted
                finish?(submitted)
            }
            let prepareDestinationFocus: (Bool) -> Void = { [weak self] sourceActivated in
                guard let self else { completion(false); return }
                guard self.voiceKeyActivationGeneration == generation,
                      self.voiceKeyActivationInProgress else { immediateResult = false; return }
                guard sourceActivated else { activationCompleted(false); return }
                let switchedInputSource = self.preferredInputSourceMonitor.lastExplicitVoiceSessionSwitchedInputSource
                let finishFocus: (VoiceInputDestinationWaitResult) -> Void = { [weak self] result in
                    guard let self else { completion(false); return }
                    guard self.voiceKeyActivationGeneration == generation,
                          self.voiceKeyActivationInProgress else { immediateResult = false; return }
                    guard result == .ready else {
                        activationCompleted(false)
                        return
                    }
                    self.defaultInputCoordinator.prepareForVoiceSession(owner: .heldVoiceKey) { [weak self] in
                        guard let self else { completion(false); return }
                        guard self.voiceKeyActivationGeneration == generation,
                              self.voiceKeyActivationInProgress else { immediateResult = false; return }
                        activationCompleted(true)
                    }
                }
                switch self.applicationIntegrationController.prepareForVoiceInput(
                    expectedTarget: initialIntegrationTarget,
                    resyncFocusedComposer: switchedInputSource,
                    onTarget: { integrationTarget = $0 },
                    completion: finishFocus
                ) {
                case .immediate: finishFocus(.ready)
                case let .cancelled(reason): finishFocus(.cancelled(reason))
                case .waiting: break
                }
            }
            preferredInputSourceMonitor.beginVoiceSession(completion: prepareDestinationFocus)
            // An asynchronous start is accepted; the caller continues only at completion.
            return immediateResult ?? true
        }
        defer { flushPendingVoiceToolMappingRefresh() }
        if !shouldHold,
           heldVoiceKeyMode == nil, pendingVoiceKeyMode != nil {
            pendingVoiceKeyMode = nil
            voiceSession.commandAudio.cancel()
            cancelPendingVoiceKeyActivation()
            isVoiceTriggerEnabled = true
            AppLogger.shared.write(
                "VOICE KEY mode=\(mode.rawValue) pending_down_cancelled"
            )
            completion(true)
            return true
        }
        let submitted = submitVoiceKeyState(
            mode: mode,
            shouldHold: shouldHold,
            transition: transition,
            keySetter: resolvedKeySetter
        )
        completion(submitted)
        return submitted
    }

    private func cancelPendingVoiceKeyActivation() {
        if applicationIntegrationStatus?.isPreparingVoiceInput == true {
            completeApplicationIntegrationVoiceTrigger(started: false)
        }
        voiceKeyActivationGeneration &+= 1
        voiceKeyActivationInProgress = false
        let completion = pendingVoiceKeyActivationCompletion
        pendingVoiceKeyActivationCompletion = nil
        preferredInputSourceMonitor.endVoiceSession()
        defaultInputCoordinator.endVoiceSession(
            owner: .heldVoiceKey,
            reason: "pending_down_cancelled",
            immediate: true
        )
        completion?(false)
    }

    private func submitVoiceKeyState(
        mode: VoiceKeyMode, shouldHold: Bool,
        transition: VoiceKeyTransition,
        keySetter: (VoiceKeyMode, Bool) -> Bool
    ) -> Bool {
        guard keySetter(mode, shouldHold) else {
            if shouldHold {
                completeApplicationIntegrationVoiceTrigger(started: false)
                pendingVoiceKeyMode = nil
                voiceSession.commandAudio.cancel()
                preferredInputSourceMonitor.endVoiceSession()
                defaultInputCoordinator.endVoiceSession(
                    owner: .heldVoiceKey,
                    reason: "key_down_failed",
                    immediate: true
                )
            }
            voiceKeyLatch.rollback(transition)
            AppLogger.shared.write(
                "VOICE KEY \(mode.rawValue) \(shouldHold ? "DOWN" : "UP") failed"
            )
            return false
        }
        if shouldHold {
            completeApplicationIntegrationVoiceTrigger(started: true)
            preferredInputSourceMonitor.markVoiceTriggerSubmitted()
        } else {
            preferredInputSourceMonitor.endVoiceSession()
            defaultInputCoordinator.endVoiceSession(owner: .heldVoiceKey, reason: "key_up")
        }
        if shouldHold {
            voiceKeyReleaseRetry?.cancel()
            voiceKeyReleaseRetry = nil
            voiceKeyReleaseRetryGeneration &+= 1
            pendingVoiceKeyMode = nil
            heldVoiceKeyMode = mode
        } else {
            heldVoiceKeyMode = nil
            KeyboardInjector.startPostVoicePhantomModifierSweep()
        }
        isVoiceTriggerEnabled = !shouldHold
        voiceShortcutStatus = LocalizedMessage(
            shouldHold
                ? "voice_button.status.\(mode.statusIdentifier)_pressed"
                : "voice_button.status.\(mode.statusIdentifier)_released"
        )
        AppLogger.shared.write(
            "VOICE KEY mode=\(mode.rawValue) edge=\(shouldHold ? "down" : "up") " +
                "result=event_submitted target_response=unknown"
        )
        return true
    }

    @discardableResult
    func releaseVoiceKeyIfNeeded(forceSoftware: Bool) -> Bool {
        guard !updateVoiceKeyState(
            streaming: false,
            forceSoftware: forceSoftware
        ) else { return true }
        return releaseVoiceKeyIfNeeded()
    }

    @discardableResult
    func releaseVoiceKeyIfNeeded(
        releaseKey: ((VoiceKeyMode) -> Bool)? = nil
    ) -> Bool {
        let resolvedReleaseKey: (VoiceKeyMode) -> Bool = releaseKey ?? { mode in
            self.voiceKeyStateSetter?(mode, false) ?? KeyboardInjector.setVoiceKeyPressed(mode, isPressed: false)
        }
        voiceSession.pendingKeyRelease = nil
        applicationIntegrationController.cancelPending()
        defer { flushPendingVoiceToolMappingRefresh() }
        voiceKeyReleaseRetry?.cancel()
        voiceKeyReleaseRetry = nil
        voiceKeyReleaseRetryGeneration &+= 1
        let generation = voiceKeyReleaseRetryGeneration
        guard voiceKeyLatch.isHeld else {
            heldVoiceKeyMode = nil
            pendingVoiceKeyMode = nil
            voiceSession.commandAudio.cancel()
            if pendingVoiceKeyActivationCompletion != nil { cancelPendingVoiceKeyActivation() }
            defaultInputCoordinator.endVoiceSession(
                owner: .heldVoiceKey,
                reason: "unlatched_cleanup",
                immediate: true
            )
            defaultInputCoordinator.endVoiceSession(
                owner: .hardwareVoiceKey,
                reason: "unlatched_cleanup"
            )
            return true
        }
        guard let heldVoiceKeyMode else {
            guard pendingVoiceKeyMode != nil else { return false }
            voiceKeyLatch.reset()
            pendingVoiceKeyMode = nil
            voiceSession.commandAudio.cancel()
            cancelPendingVoiceKeyActivation()
            isVoiceTriggerEnabled = true
            AppLogger.shared.write("VOICE KEY pending_down_cancelled reason=forced_release")
            return true
        }

        // A denied post must not erase the held-key safety state. Retry after permission recovery.
        guard resolvedReleaseKey(heldVoiceKeyMode) else {
            AppLogger.shared.write("VOICE KEY cleanup deferred reason=release_failed mode=\(heldVoiceKeyMode.rawValue)")
            voiceKeyReleaseRetry = scheduleVoiceKeyReleaseRetry(1) { [weak self] in
                guard let self, self.voiceKeyReleaseRetryGeneration == generation,
                      self.heldVoiceKeyMode == heldVoiceKeyMode else { return }
                _ = self.releaseVoiceKeyIfNeeded(releaseKey: resolvedReleaseKey)
            }
            return false
        }

        voiceKeyLatch.reset()
        self.heldVoiceKeyMode = nil
        preferredInputSourceMonitor.endVoiceSession()
        defaultInputCoordinator.endVoiceSession(owner: .heldVoiceKey, reason: "forced_key_up")
        isVoiceTriggerEnabled = true
        voiceShortcutStatus = LocalizedMessage(
            "voice_button.status.\(heldVoiceKeyMode.statusIdentifier)_released"
        )
        AppLogger.shared.write(
            "VOICE KEY mode=\(heldVoiceKeyMode.rawValue) edge=up " +
                "result=event_submitted target_response=unknown"
        )
        KeyboardInjector.startPostVoicePhantomModifierSweep()
        return true
    }
}
