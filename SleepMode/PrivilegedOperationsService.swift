import Foundation
import Security
import ServiceManagement

final class PrivilegedOperationsService: PrivilegedOperationsServing {
    private static let helperServiceName = "local.sleepmode.helper"
    private static let helperPlistName = "local.sleepmode.pmsethelper.plist"

    private let queue = DispatchQueue(
        label: "local.sleepmode.pmset",
        qos: .userInitiated
    )
    private var helperConnection: NSXPCConnection?

    private var pendingChanges: [(Bool, (Result<Bool, Error>) -> Void)] = []
    private var changingSleep = false

    func setSleepDisabled(
        _ disabled: Bool,
        completion: @escaping (Result<Bool, Error>) -> Void
    ) {
        queue.async {
            self.pendingChanges.append((disabled, completion))
            self.applyNextChange()
        }
    }

    private func applyNextChange() {
        guard !changingSleep, !pendingChanges.isEmpty else { return }
        changingSleep = true
        let (disabled, completion) = pendingChanges.removeFirst()
        let reply = OnceReply<Bool> { result in
            completion(result)
            self.queue.async {
                self.changingSleep = false
                self.applyNextChange()
            }
        }

        do {
            if try readSleepDisabled() == disabled {
                reply.send(.success(disabled))
                return
            }
        } catch {
            reply.send(.failure(error))
            return
        }

        if hasStableSigningTeam() {
            applyWithSMAppServiceHelper(disabled, reply: reply)
        } else {
            applyWithInstalledHelper(disabled, reply: reply)
        }
    }

    private func applyWithSMAppServiceHelper(
        _ disabled: Bool,
        reply: OnceReply<Bool>
    ) {
        ensureHelperIsRegistered { result in
            self.queue.async {
                guard !reply.isConsumed else { return }
                switch result {
                case .success:
                    self.completeUsingHelper(disabled, reply: reply)
                case let .failure(error):
                    reply.send(.failure(error))
                }
            }
        }
    }

    private func applyWithInstalledHelper(
        _ disabled: Bool,
        reply: OnceReply<Bool>
    ) {
        guard installedHelperNeedsUpdate() || !isInstalledHelperLoaded() else {
            completeUsingHelper(disabled, reply: reply)
            return
        }

        let readiness = OnceReply<Void> { result in
            self.queue.async {
                switch result {
                case .success:
                    self.dropHelperConnection()
                    self.completeUsingHelper(disabled, reply: reply)
                case let .failure(error):
                    reply.send(.failure(error))
                }
            }
        }
        let deadline = DispatchTime.now() + 125
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try self.installPrivilegedHelper()
                if self.isExpectedInstalledHelperReady() {
                    readiness.send(.success(()))
                }
            } catch {
                readiness.send(.failure(error))
            }
        }
        pollForInstalledHelper(readiness, until: deadline)
    }

    private func isExpectedInstalledHelperReady() -> Bool {
        !installedHelperNeedsUpdate() && isInstalledHelperLoaded()
    }

    private func isInstalledHelperLoaded() -> Bool {
        guard let status = try? ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/bin/launchctl"),
            arguments: ["print", "system/" + Self.helperServiceName],
            timeout: 1
        ) else { return false }
        return isRunningLaunchdService(status)
    }

    private func pollForInstalledHelper(_ readiness: OnceReply<Void>, until deadline: DispatchTime) {
        queue.asyncAfter(deadline: .now() + .milliseconds(500)) {
            guard !readiness.isConsumed else { return }
            if self.isExpectedInstalledHelperReady() {
                readiness.send(.success(()))
            } else if .now() >= deadline {
                readiness.send(.failure(SleepModeError.unavailable(
                    "The SleepMode helper did not become ready after authorization."
                )))
            } else {
                self.pollForInstalledHelper(readiness, until: deadline)
            }
        }
    }

    private func completeUsingHelper(
        _ disabled: Bool,
        reply: OnceReply<Bool>
    ) {
        runHelperPMSet(disabled: disabled, timeout: 8) { pmsetResult in
            self.queue.async {
                guard !reply.isConsumed else { return }
                self.finishHelperResult(disabled, result: pmsetResult, reply: reply)
            }
        }
    }

    private func finishHelperResult(
        _ disabled: Bool,
        result: Result<Void, Error>,
        reply: OnceReply<Bool>
    ) {
        do {
            try result.get()
            reply.send(.success(try waitForConfirmedState(disabled)))
        } catch {
            reply.send(.failure(error))
        }
    }

    func restoreSafeDefaults() {
        let completion = DispatchSemaphore(value: 0)
        restoreSafeDefaults {
            completion.signal()
        }
        _ = completion.wait(timeout: .now() + 120)
    }

    func restoreSafeDefaults(completion: @escaping () -> Void) {
        setSleepDisabled(false) { _ in
            completion()
        }
    }

    deinit {
        helperConnection?.invalidate()
    }

    private func ensureHelperIsRegistered(
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        let service = SMAppService.daemon(plistName: Self.helperPlistName)
        switch service.status {
        case .enabled:
            completion(.success(()))
            return
        case .requiresApproval:
            completion(.failure(approvalRequiredError()))
            return
        default:
            break
        }

        DispatchQueue.main.async {
            do {
                try service.register()
                if service.status == .requiresApproval {
                    completion(.failure(self.approvalRequiredError()))
                    return
                }
                completion(.success(()))
            } catch {
                completion(.failure(SleepModeError.operationFailed(
                    "Could not register the SleepMode helper: \(error.localizedDescription)"
                )))
            }
        }
    }

    private static let installedHelperPath =
        "/Library/PrivilegedHelperTools/local.sleepmode.helper"
    private static let installedPlistPath =
        "/Library/LaunchDaemons/local.sleepmode.helper.plist"

    private func bundledHelperURL() throws -> URL {
        let url = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Library/HelperTools/SleepModeHelper")
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            throw SleepModeError.unavailable("The SleepMode helper is missing from the app bundle.")
        }
        return url
    }

    private func installedHelperNeedsUpdate() -> Bool {
        let installed = URL(fileURLWithPath: Self.installedHelperPath)
        guard FileManager.default.isExecutableFile(atPath: installed.path),
              let bundled = try? bundledHelperURL(),
              let installedData = try? Data(contentsOf: installed),
              let bundledData = try? Data(contentsOf: bundled) else {
            return true
        }
        guard installedData == bundledData, let expectedPin = ClientSigningPolicy.currentCodeHash(),
              let installedPolicy = NSDictionary(contentsOf: URL(fileURLWithPath: Self.installedPlistPath)),
              let environment = installedPolicy["EnvironmentVariables"] as? [String: String] else {
            return true
        }
        return environment[ClientSigningPolicy.pinKey] != expectedPin
    }

    private func installPrivilegedHelper() throws {
        let helperURL = try bundledHelperURL()
        guard let clientPin = ClientSigningPolicy.currentCodeHash() else {
            throw SleepModeError.unavailable("SleepMode must have a valid signature before installing its helper.")
        }
        unregisterAppServiceHelper()

        // Code is fixed; all external values are quoted arguments, never script source.
        let script = """
        set -euo pipefail
        /bin/launchctl bootout system/local.sleepmode.helper </dev/null >/dev/null 2>&1 || true
        /usr/bin/install -m 755 -o root -g wheel "$1" "\(Self.installedHelperPath)"
        policy=$(/usr/bin/mktemp /Library/LaunchDaemons/.sleepmode.XXXXXXXX)
        trap '/bin/rm -f "$policy"' EXIT
        /bin/cat > "$policy" <<PLIST
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>Label</key><string>local.sleepmode.helper</string>
        <key>ProgramArguments</key><array><string>/Library/PrivilegedHelperTools/local.sleepmode.helper</string></array>
        <key>MachServices</key><dict><key>local.sleepmode.helper</key><true/></dict>
        <key>RunAtLoad</key><true/>
        <key>EnvironmentVariables</key><dict><key>\(ClientSigningPolicy.pinKey)</key><string>$2</string></dict>
        </dict></plist>
        PLIST
        /usr/sbin/chown root:wheel "$policy"
        /bin/chmod 644 "$policy"
        /bin/mv -f "$policy" "\(Self.installedPlistPath)"
        /bin/launchctl enable system/local.sleepmode.helper </dev/null >/dev/null 2>&1
        /bin/launchctl bootstrap system "\(Self.installedPlistPath)" </dev/null >/dev/null 2>&1
        """
        let appleScript = """
        on run argv
            do shell script ("/bin/bash -c " & quoted form of (item 1 of argv) & " SleepMode " & quoted form of (item 2 of argv) & " " & quoted form of (item 3 of argv)) with administrator privileges
        end run
        """
        do {
            _ = try ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/osascript"),
                arguments: ["-e", appleScript, "--", script, helperURL.path, clientPin],
                timeout: 120
            )
        } catch let ProcessRunnerError.nonzeroExit(_, detail) {
            let canceled = detail.localizedCaseInsensitiveContains("cancel")
            throw SleepModeError.operationFailed(
                canceled
                    ? "Administrator authorization was canceled."
                    : (detail.isEmpty
                        ? "Could not install the SleepMode helper."
                        : detail)
            )
        } catch {
            throw SleepModeError.operationFailed(
                "Could not install the SleepMode helper: \(error.localizedDescription)"
            )
        }
    }

    private func unregisterAppServiceHelper() {
        let service = SMAppService.daemon(plistName: Self.helperPlistName)
        let unregister = {
            try? service.unregister()
        }
        if Thread.isMainThread {
            unregister()
        } else {
            DispatchQueue.main.sync(execute: unregister)
        }
    }

    private func hasStableSigningTeam() -> Bool {
        var selfCode: SecCode?
        guard SecCodeCopySelf([], &selfCode) == errSecSuccess,
              let selfCode else {
            return false
        }

        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(selfCode, [], &staticCode) == errSecSuccess,
              let staticCode else {
            return false
        }

        var information: CFDictionary?
        guard SecCodeCopySigningInformation(
            staticCode,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &information
        ) == errSecSuccess,
        let values = information as? [CFString: Any] else {
            return false
        }
        if let teamID = values[kSecCodeInfoTeamIdentifier] as? String,
           !teamID.isEmpty {
            return true
        }
        return false
    }

    private func approvalRequiredError() -> SleepModeError {
        DispatchQueue.main.async {
            SMAppService.openSystemSettingsLoginItems()
        }
        return .operationFailed(
            "Approve SleepMode in System Settings → Login Items & Extensions → Allow in the Background."
        )
    }

    private func runHelperPMSet(
        disabled: Bool,
        timeout: TimeInterval,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        let once = OnceReply(completion)
        let connection = helperConnection ?? makeHelperConnection()
        helperConnection = connection

        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard !once.isConsumed else { return }
            once.send(.failure(SleepModeError.operationFailed(
                "The SleepMode helper did not respond."
            )))
            self?.queue.async {
                self?.dropHelperConnection()
            }
        }

        guard let helper = connection.remoteObjectProxyWithErrorHandler({ [weak self] error in
            self?.queue.async {
                self?.dropHelperConnection()
                once.send(.failure(SleepModeError.operationFailed(
                    "The SleepMode helper did not respond: \(error.localizedDescription)"
                )))
            }
        }) as? SleepModePrivilegedHelperProtocol else {
            once.send(.failure(SleepModeError.unavailable(
                "The SleepMode helper is unavailable."
            )))
            return
        }

        helper.setSleepDisabled(disabled) { succeeded, message in
            if succeeded {
                once.send(.success(()))
            } else {
                once.send(.failure(SleepModeError.operationFailed(
                    message ?? "The SleepMode helper could not change the sleep setting."
                )))
            }
        }
    }

    private func makeHelperConnection() -> NSXPCConnection {
        let connection = NSXPCConnection(
            machServiceName: Self.helperServiceName,
            options: .privileged
        )
        connection.remoteObjectInterface = NSXPCInterface(
            with: SleepModePrivilegedHelperProtocol.self
        )
        connection.interruptionHandler = { [weak self] in
            self?.queue.async {
                self?.dropHelperConnection()
            }
        }
        connection.invalidationHandler = { [weak self, weak connection] in
            self?.queue.async {
                if self?.helperConnection === connection {
                    self?.helperConnection = nil
                }
            }
        }
        connection.resume()
        return connection
    }

    private func dropHelperConnection() {
        helperConnection?.invalidate()
        helperConnection = nil
    }

    private func waitForConfirmedState(_ expected: Bool) throws -> Bool {
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if try readSleepDisabled(timeout: 1) == expected {
                return expected
            }
            Thread.sleep(forTimeInterval: 0.05)
        }

        throw SleepModeError.operationFailed(
            "macOS did not apply the requested sleep setting."
        )
    }

    private func readSleepDisabled(timeout: TimeInterval = 5) throws -> Bool {
        let output: String
        do {
            output = try ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/pmset"),
                arguments: ["-g"],
                timeout: timeout
            )
        } catch let ProcessRunnerError.launchFailed(message) {
            throw SleepModeError.operationFailed("Could not run pmset: \(message)")
        } catch ProcessRunnerError.timedOut(_) {
            throw SleepModeError.operationFailed("pmset timed out.")
        } catch let ProcessRunnerError.nonzeroExit(_, detail) {
            throw SleepModeError.operationFailed(
                detail.isEmpty ? "pmset failed." : "pmset failed: \(detail)"
            )
        } catch {
            throw SleepModeError.operationFailed(
                "Could not run pmset: \(error.localizedDescription)"
            )
        }
        guard let state = sleepDisabledValue(from: output) else {
            throw SleepModeError.operationFailed(
                "Could not read the current macOS sleep setting."
            )
        }
        return state
    }
}

func isRunningLaunchdService(_ output: String) -> Bool {
    output.split(separator: "\n").contains {
        $0.trimmingCharacters(in: .whitespaces) == "state = running"
    }
}

final class OnceReply<Success> {
    private let lock = NSLock()
    private var completion: ((Result<Success, Error>) -> Void)?

    init(_ completion: @escaping (Result<Success, Error>) -> Void) {
        self.completion = completion
    }

    var isConsumed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return completion == nil
    }

    func send(_ result: Result<Success, Error>) {
        lock.lock()
        let completion = self.completion
        self.completion = nil
        lock.unlock()
        completion?(result)
    }
}

func sleepDisabledValue(from pmsetOutput: String) -> Bool? {
    let pattern = #"(?mi)^\s*(?:SleepDisabled|disablesleep)\s+([01])\s*$"#
    guard
        let expression = try? NSRegularExpression(pattern: pattern),
        let match = expression.firstMatch(
            in: pmsetOutput,
            range: NSRange(pmsetOutput.startIndex..., in: pmsetOutput)
        ),
        let valueRange = Range(match.range(at: 1), in: pmsetOutput)
    else {
        return nil
    }
    return pmsetOutput[valueRange] == "1"
}
