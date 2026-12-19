import Security
import XCTest
@testable import SleepMode

@MainActor
final class AppStateTests: XCTestCase {
    func testAppIncludesBluetoothUsageDescription() {
        let description = Bundle.main.object(
            forInfoDictionaryKey: "NSBluetoothAlwaysUsageDescription"
        ) as? String

        XCTAssertFalse(description?.isEmpty ?? true)
    }

    func testStartRequestsBluetoothAccessImmediately() {
        let system = makeTestSystem()

        system.state.start()

        XCTAssertEqual(system.bluetooth.powerStateCallCount, 1)
    }

    func testPMSetSleepDisabledOutputParsing() {
        let enabledOutput = """
        System-wide power settings:
         SleepDisabled\t\t1
        Currently in use:
         sleep                1
        """
        let disabledOutput = """
        System-wide power settings:
         SleepDisabled\t\t0
        """

        XCTAssertEqual(sleepDisabledValue(from: enabledOutput), true)
        XCTAssertEqual(sleepDisabledValue(from: disabledOutput), false)
        XCTAssertNil(sleepDisabledValue(from: "Currently in use:\n sleep 1"))
    }

    func testProcessRunnerTimesOutHungProcess() {
        XCTAssertThrowsError(
            try ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["5"],
                timeout: 0.2
            )
        ) { error in
            guard case ProcessRunnerError.timedOut(_) = error else {
                XCTFail("Expected timeout, got \(error)")
                return
            }
        }
    }

    func testWiFiPowerOutputParsing() {
        XCTAssertEqual(wifiPoweredOn(from: "Wi-Fi Power (en0): On"), true)
        XCTAssertEqual(wifiPoweredOn(from: "Wi-Fi Power (en0): Off"), false)
        XCTAssertNil(wifiPoweredOn(from: "unexpected"))
    }

    func testSleepControlUsesPrivilegedPersistentSleepSetting() {
        let privileged = MockPrivilegedOperations()
        let sleepControl = SleepControlService(privilegedOperations: privileged)
        var results: [Result<Bool, Error>] = []

        sleepControl.setPreventingSleep(true) { results.append($0) }
        XCTAssertTrue(sleepControl.isPreventingSleep)
        XCTAssertEqual(privileged.requestedSleepDisabledStates, [true])

        sleepControl.setPreventingSleep(false) { results.append($0) }
        XCTAssertFalse(sleepControl.isPreventingSleep)
        XCTAssertEqual(privileged.requestedSleepDisabledStates, [true, false])
        XCTAssertEqual(results.compactMap { try? $0.get() }, [true, false])
    }

    func testSleepControlPropagatesPrivilegedFailureWithoutClaimingSuccess() {
        let privileged = MockPrivilegedOperations()
        privileged.setSleepDisabledError = SleepModeError.operationFailed("pmset failed")
        let sleepControl = SleepControlService(privilegedOperations: privileged)

        var receivedError: Error?
        sleepControl.setPreventingSleep(true) {
            if case let .failure(error) = $0 {
                receivedError = error
            }
        }
        XCTAssertNotNil(receivedError)
        XCTAssertFalse(sleepControl.isPreventingSleep)
    }

    func testMenuBarSymbolTracksConfirmedMode() {
        let system = makeTestSystem()
        system.state.start()

        XCTAssertEqual(system.state.menuBarSymbol, AppMode.normal.symbolName)

        system.state.selectMode(.stayAwake)

        XCTAssertEqual(system.state.mode, .stayAwake)
        XCTAssertEqual(system.state.menuBarSymbol, AppMode.stayAwake.symbolName)

        system.state.selectMode(.normal)

        XCTAssertEqual(system.state.menuBarSymbol, AppMode.normal.symbolName)
    }

    func testStayAwakeTransitionConfirmsAssertionAndStartsLidMonitoring() {
        let system = makeTestSystem()
        system.state.start()

        system.state.selectMode(.stayAwake)

        XCTAssertEqual(system.state.mode, .stayAwake)
        XCTAssertTrue(system.sleep.isPreventingSleep)
        XCTAssertTrue(system.lid.isMonitoring)
        XCTAssertEqual(system.sleep.preventCallCount, 1)
    }

    func testPendingModeChangeDoesNotBlockOrClaimUnconfirmedState() {
        let system = makeTestSystem()
        system.state.start()
        system.sleep.automaticallyCompletes = false

        system.state.selectMode(.stayAwake)

        XCTAssertTrue(system.state.isChangingMode)
        XCTAssertEqual(system.state.pendingMode, .stayAwake)
        XCTAssertEqual(system.state.mode, .normal)
        XCTAssertFalse(system.lid.isMonitoring)

        system.sleep.completeNextChange()

        XCTAssertFalse(system.state.isChangingMode)
        XCTAssertNil(system.state.pendingMode)
        XCTAssertEqual(system.state.mode, .stayAwake)
        XCTAssertTrue(system.lid.isMonitoring)
    }

    func testShutdownIgnoresAStaleModeCompletion() {
        let system = makeTestSystem()
        system.state.start()
        system.sleep.automaticallyCompletes = false
        system.state.selectMode(.stayAwake)

        system.state.shutdown()
        system.sleep.completeNextChange()

        XCTAssertEqual(system.state.mode, .normal)
        XCTAssertFalse(system.state.isChangingMode)
        XCTAssertFalse(system.lid.isMonitoring)
        XCTAssertEqual(system.sleep.restoreCallCount, 1)
    }

    func testNormalTransitionStopsLidMonitoringAndReleasesAssertion() {
        let system = makeTestSystem()
        system.state.start()
        system.state.selectMode(.stayAwake)

        system.state.selectMode(.normal)

        XCTAssertEqual(system.state.mode, .normal)
        XCTAssertFalse(system.sleep.isPreventingSleep)
        XCTAssertFalse(system.lid.isMonitoring)
    }

    func testFailedStayAwakeFallsBackToConfirmedNormalState() {
        let system = makeTestSystem()
        system.state.start()
        system.sleep.preventError = SleepModeError.operationFailed("No assertion")

        system.state.selectMode(.stayAwake)

        XCTAssertEqual(system.state.mode, .normal)
        XCTAssertFalse(system.lid.isMonitoring)
        XCTAssertEqual(system.state.statusMessage, "No assertion")
    }

    func testLidMonitoringFailureRollsBackStayAwake() {
        let system = makeTestSystem()
        system.state.start()
        system.lid.startError = SleepModeError.operationFailed("Lid monitor failed")

        system.state.selectMode(.stayAwake)

        XCTAssertEqual(system.state.mode, .normal)
        XCTAssertFalse(system.sleep.isPreventingSleep)
        XCTAssertFalse(system.lid.isMonitoring)
        XCTAssertEqual(system.sleep.preventCallCount, 1)
        XCTAssertEqual(system.sleep.allowCallCount, 2)
        XCTAssertEqual(system.state.statusMessage, "Lid monitor failed")
    }

    func testLidCloseTurnsDisplayOffOnlyWhileStayAwakeIsActive() {
        let system = makeTestSystem()
        system.state.start()
        system.state.selectMode(.stayAwake)

        system.lid.emit(closed: true)
        XCTAssertEqual(system.display.turnDisplayOffCallCount, 1)

        system.lid.emit(closed: false)
        XCTAssertEqual(system.display.turnDisplayOffCallCount, 1)

        system.state.selectMode(.normal)
        system.lid.emit(closed: true)
        XCTAssertEqual(system.display.turnDisplayOffCallCount, 1)
    }

    func testStayAwakeDoesNotTurnDisplayOffWhenLidIsAlreadyClosed() {
        let system = makeTestSystem()
        system.lid.initialClosed = true
        system.state.start()
        system.state.selectMode(.stayAwake)

        XCTAssertEqual(system.display.turnDisplayOffCallCount, 0)

        system.lid.emit(closed: false)
        XCTAssertEqual(system.display.turnDisplayOffCallCount, 0)

        system.lid.emit(closed: true)
        XCTAssertEqual(system.display.turnDisplayOffCallCount, 1)
    }

    func testQueuedModeChangeAppliesAfterInFlightRequest() {
        let system = makeTestSystem()
        system.state.start()
        system.sleep.automaticallyCompletes = false

        system.state.selectMode(.stayAwake)
        system.state.selectMode(.normal)

        XCTAssertTrue(system.state.isChangingMode)
        XCTAssertEqual(system.state.pendingMode, .normal)
        XCTAssertFalse(system.lid.isMonitoring)

        system.sleep.completeNextChange()
        XCTAssertEqual(system.state.mode, .stayAwake)
        XCTAssertEqual(system.state.pendingMode, .normal)
        XCTAssertFalse(system.lid.isMonitoring)

        system.sleep.completeNextChange()
        XCTAssertEqual(system.state.mode, .normal)
        XCTAssertFalse(system.state.isChangingMode)
        XCTAssertFalse(system.lid.isMonitoring)
        XCTAssertFalse(system.sleep.isPreventingSleep)
    }

    func testDelayedWiFiDisableAfterWakeRestoresRadio() {
        let system = makeTestSystem { preferences in
            preferences.turnWiFiOffDuringSleep = true
        }
        system.state.start()
        system.wifi.automaticallyCompletesSetPower = false

        system.power.emitSleep()
        XCTAssertTrue(system.preferences.wifiWasDisabledByApp)
        XCTAssertTrue(system.wifi.requestedPowerStates.isEmpty)

        system.power.emitWake()
        system.wifi.automaticallyCompletesSetPower = true
        system.wifi.completeNextSetPower()

        XCTAssertTrue(system.wifi.isPoweredOn)
        XCTAssertEqual(system.wifi.requestedPowerStates, [false, true])
        XCTAssertFalse(system.preferences.wifiWasDisabledByApp)
    }

    func testDismissStatusMessageClearsError() {
        let system = makeTestSystem()
        system.state.start()
        system.sleep.preventError = SleepModeError.operationFailed("No assertion")
        system.state.selectMode(.stayAwake)

        XCTAssertEqual(system.state.statusMessage, "No assertion")
        system.state.dismissStatusMessage()
        XCTAssertNil(system.state.statusMessage)
    }

    func testSystemSleepTurnsWiFiOffAndWakeRestoresOnlyAppChange() {
        let system = makeTestSystem { preferences in
            preferences.turnWiFiOffDuringSleep = true
        }
        system.state.start()

        system.power.emitSleep()
        XCTAssertEqual(system.wifi.requestedPowerStates, [false])
        XCTAssertTrue(system.preferences.wifiWasDisabledByApp)

        system.power.emitWake()
        XCTAssertEqual(system.wifi.requestedPowerStates, [false, true])
        XCTAssertFalse(system.preferences.wifiWasDisabledByApp)
    }

    func testSystemSleepDoesNotClaimWiFiThatWasAlreadyOff() {
        let system = makeTestSystem(wifiPoweredOn: false) { preferences in
            preferences.turnWiFiOffDuringSleep = true
        }
        system.state.start()

        system.power.emitSleep()
        system.power.emitWake()

        XCTAssertTrue(system.wifi.requestedPowerStates.isEmpty)
        XCTAssertFalse(system.preferences.wifiWasDisabledByApp)
        XCTAssertFalse(system.wifi.isPoweredOn)
    }

    func testSystemSleepTurnsBluetoothOffAndWakeRestoresOnlyAppChange() {
        let system = makeTestSystem { preferences in
            preferences.turnBluetoothOffDuringSleep = true
        }
        system.state.start()

        system.power.emitSleep()
        XCTAssertEqual(system.bluetooth.requestedPowerStates, [false])
        XCTAssertTrue(system.preferences.bluetoothWasDisabledByApp)

        system.power.emitWake()
        XCTAssertEqual(system.bluetooth.requestedPowerStates, [false, true])
        XCTAssertFalse(system.preferences.bluetoothWasDisabledByApp)
    }

    func testSystemSleepDoesNotClaimBluetoothThatWasAlreadyOff() {
        let system = makeTestSystem(bluetoothPoweredOn: false) { preferences in
            preferences.turnBluetoothOffDuringSleep = true
        }
        system.state.start()

        system.power.emitSleep()
        system.power.emitWake()

        XCTAssertTrue(system.bluetooth.requestedPowerStates.isEmpty)
        XCTAssertFalse(system.preferences.bluetoothWasDisabledByApp)
        XCTAssertFalse(system.bluetooth.isPoweredOn)
    }

    func testDisablingBluetoothSleepBehaviorRestoresAppChange() {
        let system = makeTestSystem { preferences in
            preferences.turnBluetoothOffDuringSleep = true
        }
        system.state.start()
        system.power.emitSleep()

        system.state.setBluetoothSleepBehavior(false)

        XCTAssertTrue(system.bluetooth.isPoweredOn)
        XCTAssertFalse(system.preferences.bluetoothWasDisabledByApp)
        XCTAssertFalse(system.preferences.turnBluetoothOffDuringSleep)
    }

    func testFailedWiFiDisableDoesNotClaimWiFiThatRemainedOn() {
        let system = makeTestSystem { preferences in
            preferences.turnWiFiOffDuringSleep = true
        }
        system.state.start()
        system.wifi.failWhenSetting = false

        system.power.emitSleep()

        XCTAssertTrue(system.wifi.isPoweredOn)
        XCTAssertFalse(system.preferences.wifiWasDisabledByApp)
        XCTAssertEqual(system.state.statusMessage, "Wi-Fi test failure")
    }

    func testDelayedSleepCallbackCannotTurnWiFiOffAfterWake() {
        let system = makeTestSystem { preferences in
            preferences.turnWiFiOffDuringSleep = true
        }
        system.state.start()
        system.wifi.automaticallyCompletesPowerState = false

        system.power.emitSleep()
        system.power.emitWake()
        system.wifi.completeNextPowerState()

        XCTAssertTrue(system.wifi.isPoweredOn)
        XCTAssertTrue(system.wifi.requestedPowerStates.isEmpty)
        XCTAssertFalse(system.preferences.wifiWasDisabledByApp)
    }

    func testWiFiRecoveryFailureKeepsMarkerAndRetries() {
        let system = makeTestSystem { preferences in
            preferences.turnWiFiOffDuringSleep = true
        }
        system.state.start()
        system.power.emitSleep()
        system.wifi.failWhenSetting = true

        system.power.emitWake()
        XCTAssertTrue(system.preferences.wifiWasDisabledByApp)
        XCTAssertFalse(system.wifi.isPoweredOn)

        system.wifi.failWhenSetting = nil
        system.power.emitWake()
        XCTAssertTrue(system.wifi.isPoweredOn)
        XCTAssertFalse(system.preferences.wifiWasDisabledByApp)
    }

    func testLaunchRecoversWiFiBeforeApplyingRememberedMode() {
        let system = makeTestSystem(wifiPoweredOn: false) { preferences in
            preferences.wifiWasDisabledByApp = true
            preferences.rememberSelectedMode = true
            preferences.selectedMode = .stayAwake
        }

        system.state.start()

        XCTAssertTrue(system.wifi.isPoweredOn)
        XCTAssertFalse(system.preferences.wifiWasDisabledByApp)
        XCTAssertEqual(system.state.mode, .stayAwake)
    }

    func testShutdownRestoresNormalAndRadios() {
        let system = makeTestSystem { preferences in
            preferences.turnWiFiOffDuringSleep = true
            preferences.turnBluetoothOffDuringSleep = true
        }
        system.state.start()
        system.state.selectMode(.stayAwake)
        system.power.emitSleep()

        system.state.shutdown()

        XCTAssertEqual(system.state.mode, .normal)
        XCTAssertFalse(system.sleep.isPreventingSleep)
        XCTAssertFalse(system.lid.isMonitoring)
        XCTAssertTrue(system.wifi.isPoweredOn)
        XCTAssertFalse(system.preferences.wifiWasDisabledByApp)
        XCTAssertTrue(system.bluetooth.isPoweredOn)
        XCTAssertFalse(system.preferences.bluetoothWasDisabledByApp)
        XCTAssertEqual(system.sleep.restoreCallCount, 1)
    }

    func testRememberModePersistsOnlyAfterConfirmedTransition() {
        let system = makeTestSystem()
        system.state.start()
        system.state.setRememberSelectedMode(true)
        system.state.selectMode(.stayAwake)

        XCTAssertEqual(system.preferences.selectedMode, .stayAwake)

        system.sleep.allowError = SleepModeError.operationFailed("Release failed")
        system.state.selectMode(.normal)

        XCTAssertEqual(system.state.mode, .stayAwake)
        XCTAssertEqual(system.preferences.selectedMode, .stayAwake)
    }

    func testLaunchAtLoginReflectsConfirmedServiceState() {
        let system = makeTestSystem()
        system.state.setLaunchAtLogin(true)
        XCTAssertTrue(system.state.launchAtLogin)

        system.loginItem.error = SleepModeError.operationFailed("Denied")
        system.state.setLaunchAtLogin(false)

        XCTAssertTrue(system.state.launchAtLogin)
        XCTAssertEqual(system.state.statusMessage, "Denied")
    }
}

extension AppStateTests {
    func testHostedTestsNeverStartLivePowerServices() {
        XCTAssertTrue(AppDelegate.isTestHost)
    }

    func testOptOutDuringRadioDisableRestoresWithoutWaitingForWake() {
        let s = makeTestSystem { $0.turnWiFiOffDuringSleep = true }
        s.state.start()
        s.wifi.automaticallyCompletesSetPower = false
        s.power.emitSleep()
        s.power.emitSleep()
        s.state.setWiFiSleepBehavior(false)
        XCTAssertTrue(s.wifi.isPoweredOn)
        s.wifi.completeNextSetPower()
        XCTAssertFalse(s.wifi.isPoweredOn)
        s.wifi.completeNextSetPower()
        XCTAssertEqual(s.wifi.requestedPowerStates, [false, true])
        XCTAssertTrue(s.wifi.isPoweredOn)
        XCTAssertFalse(s.preferences.wifiWasDisabledByApp)
    }

    func testTerminationWaitsForBothInFlightRadioChangesAndRestoresOnlyOnce() {
        let s = makeTestSystem {
            $0.turnWiFiOffDuringSleep = true
            $0.turnBluetoothOffDuringSleep = true
        }
        s.state.start()
        s.wifi.automaticallyCompletesSetPower = false
        s.bluetooth.automaticallyCompletesSetPower = false
        s.power.emitSleep()
        var replies = 0
        XCTAssertTrue(s.state.prepareForTermination { replies += 1 })
        XCTAssertTrue(s.state.prepareForTermination { XCTFail("duplicate termination reply") })
        XCTAssertEqual(replies, 0)
        s.bluetooth.completeNextSetPower()
        s.wifi.completeNextSetPower()
        s.wifi.completeNextSetPower()
        XCTAssertEqual(replies, 0)
        s.bluetooth.completeNextSetPower()
        XCTAssertEqual(replies, 1)
        XCTAssertEqual(s.sleep.restoreCallCount, 1)
        XCTAssertTrue(s.wifi.isPoweredOn && s.bluetooth.isPoweredOn)
        XCTAssertFalse(s.state.prepareForTermination { XCTFail("already stopped") })
    }

    func testWakeDuringDisableThenSleepDuringRecoveryRespectsLatestState() {
        let s = makeTestSystem { $0.turnBluetoothOffDuringSleep = true }
        s.state.start()
        s.bluetooth.automaticallyCompletesSetPower = false
        s.power.emitSleep()
        s.power.emitWake()
        s.power.emitWake()
        s.bluetooth.completeNextSetPower()
        s.power.emitSleep()
        s.bluetooth.completeNextSetPower()
        s.bluetooth.completeNextSetPower()
        XCTAssertEqual(s.bluetooth.requestedPowerStates, [false, true, false])
        XCTAssertFalse(s.bluetooth.isPoweredOn)
        s.power.emitWake()
        s.bluetooth.completeNextSetPower()
        XCTAssertTrue(s.bluetooth.isPoweredOn)
        XCTAssertFalse(s.preferences.bluetoothWasDisabledByApp)
    }

    func testSlowStartupRecoveryDoesNotOverrideExplicitModeSelection() {
        let s = makeTestSystem(wifiPoweredOn: false) {
            $0.wifiWasDisabledByApp = true
            $0.rememberSelectedMode = true
            $0.selectedMode = .stayAwake
        }
        s.wifi.automaticallyCompletesPowerState = false
        s.state.start()
        s.state.selectMode(.normal)
        s.wifi.completeNextPowerState()
        XCTAssertTrue(s.wifi.isPoweredOn)
        XCTAssertEqual(s.sleep.preventCallCount, 0)
        XCTAssertEqual(s.state.mode, .normal)
    }

    func testRepeatedStayAwakeAndDuplicateCloseDoNotRepeatDisplayAction() {
        let s = makeTestSystem()
        s.state.start()
        s.state.selectMode(.stayAwake)
        s.state.selectMode(.stayAwake)
        XCTAssertEqual(s.lid.startCallCount, 1)
        s.lid.emit(closed: true)
        s.lid.emit(closed: true)
        XCTAssertEqual(s.display.turnDisplayOffCallCount, 1)
        s.lid.emit(closed: false)
        s.lid.emit(closed: true)
        XCTAssertEqual(s.display.turnDisplayOffCallCount, 2)
    }
}

extension AppStateTests {
    func testInstallerReadinessRequiresRunningLaunchdState() {
        XCTAssertTrue(isRunningLaunchdService("service = {\n\tstate = running\n\tpid = 42\n}"))
        XCTAssertFalse(isRunningLaunchdService("service = {\n\tstate = not running\n}"))
        XCTAssertFalse(isRunningLaunchdService("service = {\n\tstate = spawning\n}"))
    }

    func testLateInstallerFailureDoesNotOverrideHelperReadiness() {
        var completions = 0
        let readiness = OnceReply<Void> { result in
            completions += 1
            if case .failure = result { XCTFail("late failure replaced readiness") }
        }
        readiness.send(.success(()))
        readiness.send(.failure(SleepModeError.unavailable("Late installer exit")))
        XCTAssertTrue(readiness.isConsumed)
        XCTAssertEqual(completions, 1)
    }

    func testDeniedInstallCannotBeOverriddenByLateReadiness() {
        var completions = 0
        let readiness = OnceReply<Void> { result in
            completions += 1
            if case .success = result { XCTFail("late readiness replaced denial") }
        }
        readiness.send(.failure(SleepModeError.unavailable("Denied")))
        readiness.send(.success(()))
        XCTAssertEqual(completions, 1)
    }
}

extension AppStateTests {
    func testAdHocClientPolicyIsPinnedAndFailsClosed() {
        let hash = String(repeating: "a1", count: 20)
        XCTAssertEqual(ClientSigningPolicy.requirement(teamID: nil, pinnedHash: hash),
                       "identifier \"local.sleepmode.app\" and cdhash H\"\(hash)\"")
        for invalid in [nil, "", "1234", String(repeating: "z", count: 40)] {
            XCTAssertNil(ClientSigningPolicy.requirement(teamID: nil, pinnedHash: invalid))
        }
        XCTAssertEqual(ClientSigningPolicy.currentCodeHash()?.count, 40)
    }

    func testSignedClientPolicyRequiresAppleAnchorIdentifierAndTeam() {
        XCTAssertEqual(ClientSigningPolicy.requirement(teamID: "ABCD123456", pinnedHash: nil),
                       "anchor apple generic and identifier \"local.sleepmode.app\" and certificate leaf[subject.OU] = \"ABCD123456\"")
        XCTAssertNil(ClientSigningPolicy.requirement(teamID: "ABCD12345\"", pinnedHash: String(repeating: "a", count: 40)))
    }
}

extension AppStateTests {
    func testSecurityFrameworkAcceptsPinnedRequirementForThisSignedTestHost() throws {
        let hash = try XCTUnwrap(ClientSigningPolicy.currentCodeHash())
        let source = try XCTUnwrap(ClientSigningPolicy.requirement(teamID: nil, pinnedHash: hash))
        var requirement: SecRequirement?
        XCTAssertEqual(SecRequirementCreateWithString(source as CFString, [], &requirement), errSecSuccess)
        var code: SecCode?
        XCTAssertEqual(SecCodeCopySelf([], &code), errSecSuccess)
        XCTAssertEqual(SecCodeCheckValidity(try XCTUnwrap(code), [], try XCTUnwrap(requirement)), errSecSuccess)
    }
}
