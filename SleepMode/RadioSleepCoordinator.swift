import Foundation

@MainActor
final class RadioSleepCoordinator {
    private enum Kind: Hashable {
        case wifi
        case bluetooth

        var displayName: String {
            switch self {
            case .wifi: "Wi-Fi"
            case .bluetooth: "Bluetooth"
            }
        }
    }

    var onError: (Error) -> Void = { _ in }

    private let wifi: RadioControlling
    private let bluetooth: RadioControlling
    private let preferences: PreferencesServing

    private var systemIsSleeping = false
    // Hardware completions can arrive after a wake, another sleep, or a
    // preference change. Only one read/write sequence may own a radio at once.
    private var busy = Set<Kind>()
    private var waiters: [Kind: [() -> Void]] = [:]

    init(
        wifi: RadioControlling,
        bluetooth: RadioControlling,
        preferences: PreferencesServing
    ) {
        self.wifi = wifi
        self.bluetooth = bluetooth
        self.preferences = preferences
    }

    func probeBluetoothAccess() {
        bluetooth.powerState { [weak self] result in
            guard case let .failure(error) = result else { return }
            self?.onMain {
                self?.onError(error)
            }
        }
    }

    func handleSystemWillSleep() {
        guard !systemIsSleeping else { return }
        systemIsSleeping = true
        reconcile(.wifi)
        reconcile(.bluetooth)
    }

    func handleSystemDidWake() {
        systemIsSleeping = false
        recoverIfNeeded()
    }

    func recoverIfNeeded(completion: (() -> Void)? = nil) {
        var remaining = 2
        let finished: () -> Void = {
            remaining -= 1
            if remaining == 0 { completion?() }
        }
        reconcile(.wifi, completion: finished)
        reconcile(.bluetooth, completion: finished)
    }

    func recoverWiFiIfNeeded() { reconcile(.wifi) }
    func recoverBluetoothIfNeeded() { reconcile(.bluetooth) }

    func stopSleepHandling() {
        systemIsSleeping = false
    }

    private func control(_ kind: Kind) -> RadioControlling {
        switch kind {
        case .wifi: wifi
        case .bluetooth: bluetooth
        }
    }

    private func isEnabled(_ kind: Kind) -> Bool {
        switch kind {
        case .wifi: preferences.turnWiFiOffDuringSleep
        case .bluetooth: preferences.turnBluetoothOffDuringSleep
        }
    }

    private func wasDisabledByApp(_ kind: Kind) -> Bool {
        switch kind {
        case .wifi: preferences.wifiWasDisabledByApp
        case .bluetooth: preferences.bluetoothWasDisabledByApp
        }
    }

    private func setWasDisabledByApp(_ kind: Kind, _ value: Bool) {
        switch kind {
        case .wifi: preferences.wifiWasDisabledByApp = value
        case .bluetooth: preferences.bluetoothWasDisabledByApp = value
        }
    }

    private func wantsOff(_ kind: Kind) -> Bool {
        systemIsSleeping && isEnabled(kind)
    }

    private func reconcile(_ kind: Kind, completion: (() -> Void)? = nil) {
        if let completion { waiters[kind, default: []].append(completion) }
        guard busy.insert(kind).inserted else { return }

        let turnOff = wantsOff(kind)
        guard turnOff || wasDisabledByApp(kind) else {
            finish(kind, attemptedOff: turnOff)
            return
        }

        control(kind).powerState { [weak self] result in
            self?.onMain {
                guard let self else { return }
                // Do not write based on a stale read if the target has changed.
                guard self.wantsOff(kind) == turnOff else {
                    self.finish(kind, attemptedOff: turnOff)
                    return
                }
                switch result {
                case let .success(poweredOn):
                    if poweredOn == turnOff {
                        self.changePower(kind, turnOff: turnOff)
                    } else {
                        // Never take ownership of a radio that was already off.
                        if poweredOn { self.setWasDisabledByApp(kind, false) }
                        self.finish(kind, attemptedOff: turnOff)
                    }
                case let .failure(error):
                    self.onError(error)
                    self.finish(kind, attemptedOff: turnOff)
                }
            }
        }
    }

    private func changePower(_ kind: Kind, turnOff: Bool) {
        // Persist intent before turning a radio off so a crash is recoverable.
        if turnOff { setWasDisabledByApp(kind, true) }
        control(kind).setPower(!turnOff) { [weak self] result in
            self?.onMain {
                guard let self else { return }
                switch result {
                case let .success(poweredOn):
                    self.setWasDisabledByApp(kind, !poweredOn)
                    if poweredOn == turnOff {
                        self.onError(SleepModeError.operationFailed(turnOff
                            ? "macOS did not turn \(kind.displayName) off before sleep."
                            : "macOS did not confirm \(kind.displayName) recovery."
                        ))
                    }
                    self.finish(kind, attemptedOff: turnOff)
                case let .failure(error) where turnOff:
                    // The write may have succeeded despite the error. Keep
                    // ownership until the verification read has completed.
                    self.control(kind).powerState { [weak self] checked in
                        self?.onMain {
                            guard let self else { return }
                            if case let .success(poweredOn) = checked {
                                self.setWasDisabledByApp(kind, !poweredOn)
                            }
                            self.onError(error)
                            self.finish(kind, attemptedOff: turnOff)
                        }
                    }
                case let .failure(error):
                    self.onError(error)
                    self.finish(kind, attemptedOff: turnOff)
                }
            }
        }
    }

    private func finish(_ kind: Kind, attemptedOff: Bool) {
        busy.remove(kind)
        // If sleep/wake or the preference changed, settle the newest target
        // before reporting completion (in particular, before allowing quit).
        if wantsOff(kind) != attemptedOff {
            reconcile(kind)
        } else {
            let callbacks = waiters.removeValue(forKey: kind) ?? []
            callbacks.forEach { $0() }
        }
    }

    private func onMain(_ action: @escaping () -> Void) {
        if Thread.isMainThread {
            action()
        } else {
            DispatchQueue.main.async(execute: action)
        }
    }
}
