import AppKit
import AVFoundation
import Combine
import CoreAudio
import CoreBluetooth
import Foundation

extension BridgeAppModel {
    func makeVoiceTapSession(
        schedule: @escaping OperationScheduler = ScheduledOperation.mainQueue
    ) -> VoiceTapSessionController {
        var startTarget: ApplicationIntegrationController.VoiceInputTarget?
        return VoiceTapSessionController(
            startTapCount: { [weak self] in
                self?.settings.onboardingVoiceTool.functionKeyStartTapCount ?? 1
            },
            schedule: schedule,
            destinationReadiness: { [weak self] completion in
                guard let self else { return .immediate }
                startTarget = self.settings.onboardingVoiceTool.functionKeyStartTapCount > 1
                    ? self.applicationIntegrationController.currentVoiceInputTarget() : nil
                return self.prepareIntegratedVoiceInputDestination(
                    completion: completion, onTarget: { target in
                        if startTarget == nil { startTarget = target }
                    }
                )
            },
            validateStart: { [weak self] in
                guard let self, let target = startTarget else { return true }
                guard self.applicationIntegrationController.isCurrentVoiceInputTarget(target) else {
                    self.recordApplicationIntegrationStatus(.cancelled(.targetChanged))
                    return false
                }
                return true
            },
            setTriggerPressed: { [weak self, trigger = voiceTapTrigger] pressed in
                let submitted = trigger.setPressed(pressed)
                if pressed {
                    self?.completeApplicationIntegrationVoiceTrigger(started: submitted)
                    if submitted { self?.preferredInputSourceMonitor.markVoiceTriggerSubmitted() }
                }
                return submitted
            },
            enqueueAudio: { [weak self] samples in
                self?.enqueueVoiceTapAudio(samples)
            },
            drainAudio: { [weak self] operationID, completion in
                guard let self else {
                    completion()
                    return
                }
                self.audio.output.endSessionAfterDraining(
                    source: "voice_tap",
                    operationID: operationID,
                    maximumDelay: self.audio.output.pendingPlaybackDuration + 0.75
                ) { outcome in
                    AppLogger.shared.write(
                        "VOICE TAP playback_stop operation_id=\(operationID) " +
                            "phase=completed result=\(outcome.rawValue)"
                    )
                    completion()
                }
            },
            onFailure: { [weak self] failure in
                self?.handleVoiceTapFailure(failure)
            },
            enqueuePreRollAudio: { [weak self] in self?.enqueueVoiceTapAudio($0, isPreRoll: true) },
            pendingPlaybackDuration: { [weak self] in self?.audio.output.pendingPlaybackDuration ?? 0 },
            logger: { AppLogger.shared.write($0) },
            onIdle: { [weak self, trigger = voiceTapTrigger] in
                trigger.reset()
                self?.preferredInputSourceMonitor.endVoiceSession()
                self?.defaultInputCoordinator.endVoiceSession(
                    owner: .tapVoiceSession,
                    reason: "voice_tap_idle"
                )
                self?.flushPendingVoiceToolMappingRefresh()
                self?.releaseVirtualAudioOutputIfUnused(reason: "voice_tap_idle")
                KeyboardInjector.startPostVoicePhantomModifierSweep()
            }
        )
    }


    /// Tap pre-roll covers one shared four-second focus/input-source/destination budget.
    /// Cancelling the returned wait is silent because the Fn session owns stop.
    func prepareIntegratedVoiceInputDestination(
        completion: @escaping (VoiceInputDestinationWaitResult) -> Void,
        schedule: @escaping OperationScheduler = ScheduledOperation.mainQueue,
        onTarget: @escaping (ApplicationIntegrationController.VoiceInputTarget) -> Void = { _ in }
    ) -> VoiceInputDestinationWait {
        clearApplicationIntegrationStatus()
        let initialIntegrationTarget = applicationIntegrationController.currentVoiceInputTarget()
        if let initialIntegrationTarget {
            if applicationIntegrationController.isEnabledVoiceInputTarget(initialIntegrationTarget) {
                recordApplicationIntegrationStatus(.waiting)
            }
            onTarget(initialIntegrationTarget)
        }
        let report: (VoiceInputDestinationWaitResult) -> Void = { [weak self] result in
            if case let .cancelled(reason) = result {
                self?.preferredInputSourceMonitor.endVoiceSession()
                self?.defaultInputCoordinator.endVoiceSession(
                    owner: .tapVoiceSession,
                    reason: "tap_prepare_cancelled",
                    immediate: true
                )
                self?.recordApplicationIntegrationStatus(.cancelled(reason))
            }
            completion(result)
        }
        let sequence = VoiceInputPreparationSequence(schedule: schedule)
        let wait = sequence.start(stages: [
            { [weak self] done in self?.prepareTapInputSource(completion: done) ?? .cancelled(.superseded) },
            { [weak self] done in
                guard let self else { return .cancelled(.superseded) }
                let switchedInputSource = self.preferredInputSourceMonitor.lastExplicitVoiceSessionSwitchedInputSource
                return self.applicationIntegrationController.prepareForVoiceInput(
                    expectedTarget: initialIntegrationTarget,
                    resyncFocusedComposer: switchedInputSource,
                    onTarget: onTarget,
                    completion: done
                )
            },
            { [weak self] done in self?.voiceInputDestinationCoordinator.waitUntilReady(completion: done) ?? .cancelled(.superseded) },
            { [weak self] done in self?.defaultInputCoordinator.prepareStage(owner: .tapVoiceSession, completion: done) ?? .cancelled(.superseded) },
        ], completion: report)
        switch wait {
        case .immediate:
            return .immediate
        case let .cancelled(reason):
            preferredInputSourceMonitor.endVoiceSession()
            defaultInputCoordinator.endVoiceSession(
                owner: .tapVoiceSession,
                reason: "tap_prepare_cancelled",
                immediate: true
            )
            recordApplicationIntegrationStatus(.cancelled(reason))
            return .cancelled(reason)
        case let .waiting(operation):
            return .waiting(.mainQueueCancellation { [weak self] in
                operation.cancel()
                self?.preferredInputSourceMonitor.endVoiceSession()
                self?.defaultInputCoordinator.endVoiceSession(
                    owner: .tapVoiceSession,
                    reason: "tap_prepare_cancelled",
                    immediate: true
                )
            })
        }
    }

    /// Adapt the source monitor's callback to a cancellable preparation stage.
    /// Cancelling invalidates activation before any delayed completion can submit a key.
    func prepareTapInputSource(
        completion: @escaping (VoiceInputDestinationWaitResult) -> Void
    ) -> VoiceInputDestinationWait {
        var starting = true
        var immediateResult: Bool?
        preferredInputSourceMonitor.beginVoiceSession { ready in
            if starting { immediateResult = ready }
            else { completion(ready ? .ready : .cancelled(.actionFailed)) }
        }
        starting = false
        if let immediateResult {
            if !immediateResult { preferredInputSourceMonitor.endVoiceSession() }
            return immediateResult ? .immediate : .cancelled(.actionFailed)
        }
        return .waiting(.mainQueueCancellation { [weak self] in
            self?.preferredInputSourceMonitor.endVoiceSession()
        })
    }

    // Main-queue lifecycle, like HID settings and the remote voice callbacks.
    func voiceToolDidChange() {
        pendingVoiceToolMappingRefresh = true
        flushPendingVoiceToolMappingRefresh()
    }

    func handleVoiceShortcutResetToPrimary(hadSecondaryState: Bool) {
        let pendingChange = pendingTemporaryVoiceShortcut
        pendingTemporaryVoiceShortcut = nil
        pendingChange?.completion(false)
        if hadSecondaryState {
            voiceToolDidChange()
        }
    }

    func verifyOnboardingVoiceBinding() {
        guard settings.stagedVoiceToolBinding != nil else { return }
        settings.verifyOnboardingVoiceBinding()
    }

    var canRefreshHIDMappingsNow: Bool {
        started && !isTerminating && !audio.suspensionState.suspendsHIDMonitoring &&
            !isStreaming && !voiceSession.isActive && !hasPendingBluetoothVoiceWork &&
            voiceSession.pendingStart.identifier == nil && !voiceKeyLatch.isHeld &&
            !voiceKeyActivationInProgress && !voiceTapSession.requiresCleanupBeforeMapping
    }

    func flushPendingVoiceToolMappingRefresh(applyMappings: (() -> Void)? = nil) {
        guard canRefreshHIDMappingsNow else { return }
        if let change = pendingTemporaryVoiceShortcut, !isVoiceConfigurationBusy {
            pendingTemporaryVoiceShortcut = nil
            if change.resetGeneration == settings.voiceShortcutResetGeneration,
               !settings.isTestingVoiceTrigger,
               settings.onboardingVoiceTool != .macosDictation {
                settings.voiceShortcutState = change.state
                pendingVoiceToolMappingRefresh = false
                if let applyMappings { applyMappings() } else { applyHIDSettings(allowVoiceKeyModeFallback: false) }
                change.completion(true)
                return
            }
            change.completion(false)
        }
        if pendingVoiceToolMappingRefresh {
            pendingVoiceToolMappingRefresh = false
            if applyMappings == nil {
                pendingHIDServiceMappingRefresh = false
            }
            if let applyMappings { applyMappings() } else { applyHIDSettings() }
            if applyMappings != nil {
                flushPendingHIDServiceMappingRefreshIfNeeded(applyMappings: applyMappings)
            }
            return
        }
        flushPendingHIDServiceMappingRefreshIfNeeded(applyMappings: applyMappings)
    }

    func toggleTemporaryVoiceShortcut(_ target: VoiceKeyMode, completion: @escaping (Bool) -> Void) {
        let previousChange = pendingTemporaryVoiceShortcut
        let currentState = previousChange?.state ?? settings.voiceShortcutState
        let nextState = currentState.toggling(to: target, primary: settings.voiceKeyMode)
        let willChange = nextState != settings.voiceShortcutState
        pendingTemporaryVoiceShortcut = willChange ? (nextState, settings.voiceShortcutResetGeneration, completion) : nil
        previousChange?.completion(false)
        guard willChange else {
            completion(false)
            return
        }
        flushPendingVoiceToolMappingRefresh()
    }
    var requiresOrderedVoiceFn: Bool {
        (settings.effectiveVoiceKeyMode == .function && !settings.effectiveVoiceTapModeEnabled &&
            settings.hasAnyEnabledApplicationIntegration) || OrderedVoiceActivationPolicy.needsSoftwareFn(
            mode: settings.effectiveVoiceKeyMode,
            tapModeEnabled: settings.effectiveVoiceTapModeEnabled,
            preferredInputSourceID: settings.onboardingVoiceTool.preferredInputSourceID
        )
    }
    /// Native Xiaomi services remain present when the selected card is a
    /// G9N9N. Their mapping follows the global trigger, not the selected family.
    var shouldNeutralizeNativeVoiceKey: Bool {
        settings.effectiveVoiceKeyMode != .function || settings.effectiveVoiceTapModeEnabled || requiresOrderedVoiceFn
    }

    var isVoiceConfigurationBusy: Bool {
        isStreaming || hasActiveVirtualAudioSource || voiceKeyLatch.isHeld ||
            voiceKeyActivationInProgress || voiceSession.pendingStart.identifier != nil ||
            voiceTapSession.requiresCleanupBeforeMapping || voiceKeyReleaseRetry != nil ||
            smartToggle.isActive
    }

    func handleVoiceTapFailure(_ failure: VoiceTapFailure) {
        releaseVirtualAudioOutputIfUnused(reason: "voice_tap_failed")
        if voiceTapSession.releaseRecoveryBlocked {
            voiceShortcutStatus = LocalizedMessage("voice_button.status.cleanup_failed")
            AppLogger.shared.write("VOICE TAP cleanup blocked reason=accessibility_unavailable")
            return
        }
        let fallback = settings.isTestingVoiceTrigger ? "discard_trial" : "preserve_tap_mode"
        AppLogger.shared.write("VOICE TAP failed reason=\(failure.rawValue) fallback=\(fallback)")
        if settings.isTestingVoiceTrigger {
            settings.discardOnboardingVoiceTrial()
        }
        voiceTapSession.setEnabled(false)
        applyHIDSettings()
    }

    func nextHIDPermissionRequest(
        permissionSnapshot: HIDPermissionSnapshot
    ) -> HIDPermissionRequest {
        let requiresInputMonitoring = settings.onboardingControlSource.isSelected
            || !settings.remoteDeviceProfiles.isEmpty
        let requiresAccessibility = settings.effectiveVoiceTapModeEnabled
            || requiresOrderedVoiceFn
            || settings.effectiveVoiceKeyMode.requiresAccessibility
            || settings.hasAnyEnabledApplicationIntegration
        return HIDPermissionGate.nextPermissionRequest(
            requiresInputMonitoring: requiresInputMonitoring,
            requiresAccessibility: requiresAccessibility,
            inputMonitoringGranted: permissionSnapshot.inputMonitoringGranted,
            accessibilityGranted: permissionSnapshot.accessibilityGranted
        )
    }

    func requestNextHIDPermissionIfNeeded() {
        let request = nextHIDPermissionRequest(permissionSnapshot: currentPermissionSnapshot())
        guard request != .none else {
            lastNotifiedMissingHIDPermission = nil
            return
        }
        guard settings.isOnboardingComplete else { return }
        guard lastNotifiedMissingHIDPermission != request else { return }
        lastNotifiedMissingHIDPermission = request

        let localization = LocalizationStore(settings: settings)
        let contextOverride: String?
        let detailKey: String
        let actionID: String
        switch request {
        case .none:
            return
        case .inputMonitoring:
            actionID = "hid_permission_input_monitoring"
            contextOverride = localization.text("action_feedback.failure.input_monitoring_denied.context")
            detailKey = "button_mapping.permission.input_monitoring_required"
        case .accessibility:
            actionID = "hid_permission_accessibility"
            contextOverride = nil
            detailKey = "button_mapping.permission.accessibility_required"
        }
        let event = ActionFeedbackEvent(
            operationID: UUID().uuidString,
            actionID: actionID,
            actionName: localization.text("button_mapping.page.title"),
            result: .failure(.permissionDenied),
            elapsedMilliseconds: 0,
            presentsSuccess: false,
            presentsFailure: !settings.hideAllActionFeedback,
            contextOverride: contextOverride,
            detailOverride: localization.text(detailKey)
        )
        actionFeedbackCenter.record(
            event,
            strings: ActionFeedbackStrings(localization: localization)
        )
    }

    func requestInputMonitoringPermission() {
        openPrivacyPane("Privacy_ListenEvent")
    }

    func requestPostEventPermission() {
        let permissions = KeyboardPermissionSettings.current
        guard permissions == .split else {
            requestAccessibilityPermission()
            return
        }
        openPrivacyPane("Privacy")
    }

    func requestAccessibilityPermission() {
        openPrivacyPane("Privacy_Accessibility")
    }
}
