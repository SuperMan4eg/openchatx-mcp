import AppKit
import CoreFoundation
import Darwin
import Foundation
import Security
import WebKit

// Conservative recovery of a stuck polling loop, not a second retry policy.
// Missing or non-idle health evidence always defers to the official client.
struct TunnelRecoveryPolicy {
    private var candidate: String?
    private var firstPollAge = 0.0
    private var firstObserved = 0.0
    private var observations = 0
    private var attempted = false

    mutating func resetObservation() {
        candidate = nil
        observations = 0
    }

    mutating func markAttempt() {
        attempted = true
        resetObservation()
    }

    mutating func observe(_ snapshot: [String: Any]?, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard !attempted else { return false }
        guard let (key, age) = stalledIdlePoll(snapshot) else {
            resetObservation()
            return false
        }
        if candidate != key || age < firstPollAge {
            candidate = key
            firstPollAge = age
            firstObserved = now
            observations = 1
            return false
        }
        observations += 1
        return observations >= 3 && now - firstObserved >= 10 && age - firstPollAge >= 10
    }

    private func stalledIdlePoll(_ snapshot: [String: Any]?) -> (String, Double)? {
        guard let root = snapshot, number(root["schema_version"]) == 1,
              flag(root["live"]), flag(root["ready"]),
              root["truncated"] == nil || falseFlag(root["truncated"]),
              let runtime = root["runtime"] as? [String: Any],
              runtime["lifecycle"] as? String == "running",
              let components = root["components"] as? [String: Any],
              let plane = components["control-plane"] as? [String: Any],
              plane["state"] as? String == "polling", plane["status"] as? String == "ok",
              let poll = plane["details"] as? [String: Any],
              number(poll["consecutive_failures"]) == 0,
              poll["http_status"] == nil, poll["failure_category"] == nil, poll["next_retry"] == nil,
              let queue = components["queue"] as? [String: Any],
              queue["status"] as? String == "ok", queue["state"] as? String == "available",
              let queueDetails = queue["details"] as? [String: Any], number(queueDetails["depth"]) == 0,
              let dispatcher = components["dispatcher"] as? [String: Any],
              let dispatchDetails = dispatcher["details"] as? [String: Any],
              number(dispatchDetails["active"]) == 0, flag(dispatchDetails["accepting"]),
              let delivery = components["response-delivery"] as? [String: Any],
              let deliveryDetails = delivery["details"] as? [String: Any],
              number(deliveryDetails["in_progress"]) == 0,
              let age = number(poll["current_poll_age_seconds"]),
              let deadline = number(poll["deadline_seconds"]), deadline > 0, age >= deadline + 30,
              let instance = runtime["instance_id"] as? String, !instance.isEmpty,
              let attempt = poll["last_attempt"] as? String, isTimestamp(attempt),
              let success = poll["last_success"] as? String, isTimestamp(success)
        else { return nil }
        return (instance + "/" + attempt, age)
    }

    private func number(_ value: Any?) -> Double? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              n.doubleValue.isFinite else { return nil }
        return n.doubleValue
    }

    private func flag(_ value: Any?) -> Bool {
        guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return false }
        return n.boolValue
    }

    private func falseFlag(_ value: Any?) -> Bool {
        guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return false }
        return !n.boolValue
    }

    private func isTimestamp(_ value: String) -> Bool {
        let formatter = ISO8601DateFormatter()
        if formatter.date(from: value) != nil { return true }
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter.date(from: value) != nil
    }
}

final class RuntimeSupervisor: NSObject {
    private static let defaultRuntimePort = 8001
    private static let defaultTunnelHealthPort = 8080

    struct Snapshot {
        let backend: Bool
        let tunnel: Bool
        let tunnelProfile: Bool
        let tunnelOwned: Bool
        let epoch: UInt64
        let runtimeRequested: Bool
    }

    struct DesktopPreferences {
        let closeToTray: Bool
        let startMinimized: Bool
        let confirmTunnelRestart: Bool
        let notificationsEnabled: Bool
        let notifyTunnelDisconnected: Bool
    }

    private var backendProcess: Process?
    private var tunnelProcess: Process?
    private let maintenanceLock = NSLock()
    private let profileProbeLock = NSLock()
    private var cachedProfileName: String?
    private var cachedProfilePresent = false
    private var profileCacheUntil: TimeInterval = 0
    private var tunnelRecovery = TunnelRecoveryPolicy()
    private let shutdownLock = NSLock()
    private var shutdownRequested = false
    private var pendingStops = 0
    private var lifecycleGeneration: UInt64 = 0
    private var tunnelRestartUntil: TimeInterval = 0
    private var snapshotEpoch: UInt64 = 0
    private var snapshotInProgress = false

    private var isLifecycleCancelled: Bool {
        shutdownLock.lock()
        defer { shutdownLock.unlock() }
        return shutdownRequested || pendingStops > 0
    }

    private func requestGeneration() -> UInt64? {
        shutdownLock.lock()
        defer { shutdownLock.unlock() }
        return shutdownRequested || pendingStops > 0 ? nil : lifecycleGeneration
    }

    private func canRunLifecycle(_ generation: UInt64) -> Bool {
        shutdownLock.lock()
        defer { shutdownLock.unlock() }
        return !shutdownRequested && pendingStops == 0 && generation == lifecycleGeneration
    }

    private func invalidateSnapshots(restarting: Bool = false) {
        shutdownLock.lock()
        defer { shutdownLock.unlock() }
        snapshotEpoch &+= 1
        if restarting { tunnelRestartUntil = ProcessInfo.processInfo.systemUptime + 30 }
    }

    private func beginSnapshot() -> UInt64? {
        shutdownLock.lock()
        defer { shutdownLock.unlock() }
        guard !shutdownRequested, pendingStops == 0, !snapshotInProgress else { return nil }
        snapshotInProgress = true
        return snapshotEpoch
    }

    private func finishSnapshot() {
        shutdownLock.lock()
        snapshotInProgress = false
        shutdownLock.unlock()
    }

    // Only a sample taken after the serialized restart can clear its grace window.
    func acceptSnapshot(_ sample: Snapshot) -> Bool? {
        shutdownLock.lock()
        defer { shutdownLock.unlock() }
        guard !shutdownRequested, pendingStops == 0, sample.epoch == snapshotEpoch else { return nil }
        if sample.tunnel || !sample.runtimeRequested { tunnelRestartUntil = 0 }
        return ProcessInfo.processInfo.systemUptime < tunnelRestartUntil
    }

    func requestShutdown(completion: @escaping () -> Void) {
        shutdownLock.lock()
        shutdownRequested = true
        shutdownLock.unlock()
        requestStop(completion: completion)
    }
    private let lifecycleQueue = DispatchQueue(label: "openchatx.desktop.lifecycle", qos: .userInitiated)
    private var runtimeRequested = true
    private(set) var backendOwned = false
    private(set) var tunnelOwned = false

    let appSupport: URL
    let logsDirectory: URL
    private let profileDirectory: URL
    private let runtimeRoot: URL
    private let nodeExecutable: URL
    private let tunnelExecutable: URL
    private let fileManager = FileManager.default

    var onSnapshot: ((Snapshot) -> Void)?
    var dashboardURL: URL { URL(string: "http://127.0.0.1:\(runtimePort)/ui/")! }
    private var backendHealthURL: URL { URL(string: "http://127.0.0.1:\(runtimePort)/healthz")! }
    private var tunnelHealthURL: URL { URL(string: "http://127.0.0.1:\(tunnelHealthPort)/health?details=true")! }
    private var mcpServerURL: String { "http://127.0.0.1:\(runtimePort)/mcp" }
    private var tunnelHealthListenAddress: String { "127.0.0.1:\(tunnelHealthPort)" }

    override init() {
        let bundleResources = Bundle.main.resourceURL!
        runtimeRoot = bundleResources.appendingPathComponent("runtime", isDirectory: true)
        nodeExecutable = runtimeRoot.appendingPathComponent("bin/node")
        tunnelExecutable = runtimeRoot.appendingPathComponent("bin/tunnel-client")

        let supportBase = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        appSupport = supportBase.appendingPathComponent("OpenChatX", isDirectory: true)
        logsDirectory = appSupport.appendingPathComponent("logs", isDirectory: true)
        profileDirectory = appSupport.appendingPathComponent(
            "tunnel-profiles",
            isDirectory: true
        )
        super.init()
    }

    func prepareState() throws {
        let configDirectory = appSupport.appendingPathComponent("config", isDirectory: true)
        let toolboxDirectory = appSupport.appendingPathComponent("toolboxes", isDirectory: true)
        try fileManager.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: logsDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: profileDirectory, withIntermediateDirectories: true)

        let publicConfig = configDirectory.appendingPathComponent("openchatx.toml")
        try copyDefault(
            from: runtimeRoot.appendingPathComponent(".openchatx/config.toml"),
            to: publicConfig
        )
        try migrateLegacyRuntimePort(publicConfig)
        try copyDefault(
            from: runtimeRoot.appendingPathComponent("defaults/mcp-servers.json"),
            to: configDirectory.appendingPathComponent("mcp-servers.json")
        )
        try copyDefault(
            from: runtimeRoot.appendingPathComponent("defaults/subagents.json"),
            to: configDirectory.appendingPathComponent("subagents.json")
        )
        try syncDefaultToolboxes(
            from: runtimeRoot.appendingPathComponent("defaults/toolboxes", isDirectory: true),
            to: toolboxDirectory
        )
    }

    func start() {
        guard let generation = requestGeneration() else { return }
        lifecycleQueue.async {
            self.maintenanceLock.lock()
            if self.canRunLifecycle(generation) {
                if !self.runtimeRequested { self.invalidateSnapshots() }
                self.runtimeRequested = true
                self.maintainRuntimeCore()
            }
            self.maintenanceLock.unlock()
            self.publishSnapshot()
        }
    }

    func maintainRuntime() {
        guard maintenanceLock.try() else { return }
        defer { maintenanceLock.unlock() }
        guard !isLifecycleCancelled else { return }
        // Capture the epoch before maintenance; if a restart changes it, sample again.
        let epoch = beginSnapshot()
        var sample: Snapshot?
        if runtimeRequested {
            sample = maintainRuntimeCore(snapshotEpoch: epoch)
        }
        if let epoch {
            deliverSnapshot(sample ?? readSnapshot(epoch: epoch))
        }
    }

    @discardableResult
    private func maintainRuntimeCore(snapshotEpoch epoch: UInt64? = nil) -> Snapshot? {
        do {
            guard !isLifecycleCancelled else { return nil }
            try prepareState()
            guard !isLifecycleCancelled else { return nil }
            var backendHealthy = isHealthy(backendHealthURL)
            if !backendHealthy, backendProcess?.isRunning != true {
                try startBackend()
                backendHealthy = waitUntilHealthy(backendHealthURL, attempts: 50)
            }
            guard !isLifecycleCancelled else { return nil }
            if tunnelOwned, tunnelProcess?.isRunning == true {
                let health = readTunnelHealth(tunnelHealthURL)
                let rechecked = try recoverStalledTunnel(health)
                if let epoch, !rechecked {
                    return Snapshot(backend: backendHealthy, tunnel: isTunnelHealthy(health),
                                    tunnelProfile: hasTunnelProfile(allowCached: true),
                                    tunnelOwned: tunnelOwned && tunnelProcess?.isRunning == true,
                                    epoch: epoch, runtimeRequested: runtimeRequested)
                }
            } else {
                tunnelRecovery.resetObservation()
                if tunnelProcess?.isRunning != true, !isTunnelHealthy(), hasTunnelProfile() {
                    try startTunnel()
                }

            }
        } catch {
            appendDesktopLog("Runtime maintenance failed: \(error.localizedDescription)")
        }
        return nil
    }

    func requestStop(completion: (() -> Void)? = nil) {
        shutdownLock.lock()
        pendingStops += 1
        lifecycleGeneration &+= 1
        snapshotEpoch &+= 1
        tunnelRestartUntil = 0
        shutdownLock.unlock()
        lifecycleQueue.async {
            self.stopRequestedRuntime()
            self.publishSnapshot()
            if let completion {
                DispatchQueue.main.async { completion() }
            }
        }
    }

    private func stopRequestedRuntime() {
        maintenanceLock.lock()
        defer { maintenanceLock.unlock() }
        runtimeRequested = false
        stopCore()
        shutdownLock.lock()
        pendingStops -= 1
        shutdownLock.unlock()
    }

    private func stopCore() {
        invalidateSnapshots()
        terminate(&tunnelProcess, owned: &tunnelOwned)
        terminate(&backendProcess, owned: &backendOwned)
    }

    func restart() {
        guard let generation = requestGeneration() else { return }
        lifecycleQueue.async {
            self.maintenanceLock.lock()
            if self.canRunLifecycle(generation) {
                self.runtimeRequested = true
                self.invalidateSnapshots(restarting: true)
                self.stopCore()
                Thread.sleep(forTimeInterval: 0.4)
                self.maintainRuntimeCore()
            }
            self.maintenanceLock.unlock()
            self.publishSnapshot()
        }
    }

    func restartTunnel(completion: @escaping (Error?) -> Void) {
        guard let generation = requestGeneration() else {
            DispatchQueue.main.async { completion(nil) }
            return
        }
        lifecycleQueue.async {
            self.maintenanceLock.lock()
            let error: Error?
            do {
                guard self.canRunLifecycle(generation) else { throw DesktopError.message("Runtime stop requested.") }
                try self.restartTunnelCore(automatic: false)
                error = nil
            } catch let failure {
                error = failure
            }
            self.maintenanceLock.unlock()
            self.publishSnapshot()
            DispatchQueue.main.async {
                completion(self.canRunLifecycle(generation) ? error : nil)
            }
        }
    }

    // A recheck or restart invalidates the first observation for UI reuse.
    private func recoverStalledTunnel(_ health: [String: Any]?) throws -> Bool {
        guard tunnelRecovery.observe(health) else { return false }
        guard isHealthy(backendHealthURL), hasTunnelProfile(),
              tunnelRecovery.observe(readTunnelHealth(tunnelHealthURL)) else {
            tunnelRecovery.resetObservation()
            return true
        }
        try restartTunnelCore(automatic: true)
        return true
    }

    private func restartTunnelCore(automatic: Bool) throws {
        guard !isLifecycleCancelled, runtimeRequested, automatic || (isHealthy(backendHealthURL) && hasTunnelProfile()) else {
            throw DesktopError.message("The runtime and tunnel profile must be available.")
        }
        guard tunnelOwned, tunnelProcess?.isRunning == true else {
            throw DesktopError.message("No running tunnel owned by OpenChatX.")
        }
        guard !isLifecycleCancelled else { throw DesktopError.message("Application is shutting down.") }
        invalidateSnapshots(restarting: true)
        if automatic { tunnelRecovery.markAttempt() } else { tunnelRecovery.resetObservation() }
        appendDesktopLog(automatic
            ? "Automatic tunnel recovery: stalled idle poll exceeded its deadline; keeping local runtime running."
            : "Restarting owned tunnel; keeping local runtime running.")
        guard terminate(&tunnelProcess, owned: &tunnelOwned, requireExit: true) else {
            throw DesktopError.message("Tunnel process did not exit.")
        }
        guard !isHealthy(tunnelHealthURL) else {
            throw DesktopError.message("Another tunnel is already running.")
        }
        try startTunnel()
    }

    func setupTunnel(tunnelID: String?, apiKey: String) {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let generation = requestGeneration() else { return }

        lifecycleQueue.async {
            self.maintenanceLock.lock()
            defer { self.maintenanceLock.unlock() }
            do {
                guard self.canRunLifecycle(generation) else { return }
                self.invalidateSnapshots()
                try KeychainStore.save(apiKey: trimmed)
                if !self.hasTunnelProfile() {
                    guard !self.isLifecycleCancelled else { return }
                    let trimmedTunnelID = tunnelID?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    guard !trimmedTunnelID.isEmpty else {
                        throw DesktopError.message("Tunnel ID is required for first-time setup.")
                    }
                    let result = try self.runAndWait(
                        executable: self.tunnelExecutable,
                        arguments: [
                            "init",
                            "--profile-dir", self.profileDirectory.path,
                            "--profile", "openchatx",
                            "--tunnel-id", trimmedTunnelID,
                            "--mcp-server-url", self.mcpServerURL,
                            "--health-listen-addr", self.tunnelHealthListenAddress,
                            "--control-plane-api-key-ref", "env:CONTROL_PLANE_API_KEY",
                            "--force"
                        ],
                        environment: self.runtimeEnvironment(apiKey: trimmed)
                    )
                    guard result == 0 else {
                        throw DesktopError.message("tunnel-client init exited with code \(result)")
                    }
                    _ = self.hasTunnelProfile() // Refresh the display cache after setup.
                }
                if !self.isLifecycleCancelled, self.runtimeRequested, !self.isTunnelHealthy() {
                    try self.startTunnel()
                }
            } catch {
                self.appendDesktopLog("Tunnel setup failed: \(error.localizedDescription)")
            }
            self.publishSnapshot()
        }
    }

    func mainTunnelID() -> String? {
        profileTunnelID(profile: "openchatx")
    }

    private func profileTunnelID(profile: String) -> String? {
        let url = profileDirectory.appendingPathComponent("\(profile).yaml")
        guard let source = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        for rawLine in source.split(whereSeparator: { $0.isNewline }) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("tunnel_id"), let equals = line.firstIndex(of: ":") else { continue }
            let rawValue = String(line[line.index(after: equals)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"\""))
            return rawValue.isEmpty ? nil : rawValue
        }
        return nil
    }

    func publishSnapshot() {
        DispatchQueue.global(qos: .utility).async {
            guard self.maintenanceLock.try() else { return }
            defer { self.maintenanceLock.unlock() }
            guard let epoch = self.beginSnapshot() else { return }
            self.deliverSnapshot(self.readSnapshot(epoch: epoch))
        }
    }

    private func readSnapshot(epoch: UInt64) -> Snapshot {
        Snapshot(
            backend: isHealthy(backendHealthURL),
            tunnel: isTunnelHealthy(),
            tunnelProfile: hasTunnelProfile(allowCached: true),
            tunnelOwned: tunnelOwned && tunnelProcess?.isRunning == true,
            epoch: epoch,
            runtimeRequested: runtimeRequested
        )
    }

    private func deliverSnapshot(_ snapshot: Snapshot) {
        DispatchQueue.main.async {
            self.finishSnapshot()
            self.onSnapshot?(snapshot)
        }
    }

    func fetchDesktopPreferences(completion: @escaping (DesktopPreferences?) -> Void) {
        let url = dashboardURL.appendingPathComponent("api/recovery/state")
        var request = URLRequest(url: url)
        request.timeoutInterval = 1.0
        URLSession.shared.dataTask(with: request) { data, response, _ in
            guard
                let http = response as? HTTPURLResponse,
                (200..<300).contains(http.statusCode),
                let data,
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let desktop = object["desktop"] as? [String: Any]
            else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let closeToTray = desktop["closeToTray"] as? Bool ?? true
            let startMinimized = desktop["startMinimized"] as? Bool ?? false
            let confirmTunnelRestart = desktop["confirmTunnelRestart"] as? Bool ?? true
            let notifications = object["notifications"] as? [String: Any]
            let notificationsEnabled = notifications?["enabled"] as? Bool ?? true
            let notifyTunnelDisconnected = notifications?["tunnelDisconnected"] as? Bool ?? true
            DispatchQueue.main.async {
                completion(
                    DesktopPreferences(
                        closeToTray: closeToTray,
                        startMinimized: startMinimized,
                        confirmTunnelRestart: confirmTunnelRestart,
                        notificationsEnabled: notificationsEnabled,
                        notifyTunnelDisconnected: notifyTunnelDisconnected
                    )
                )
            }
        }.resume()
    }

    func setAgentAccessPaused(_ paused: Bool) {
        let url = dashboardURL.appendingPathComponent("api/runtime-control/pause")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 1.0
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(
            withJSONObject: ["paused": paused, "stopRunning": paused]
        )
        URLSession.shared.dataTask(with: request).resume()
    }

    private func startBackend() throws {
        guard !isLifecycleCancelled else { return }
        if backendProcess?.isRunning == true { return }
        let configDirectory = appSupport.appendingPathComponent("config", isDirectory: true)
        let process = Process()
        process.executableURL = nodeExecutable
        process.arguments = [runtimeRoot.appendingPathComponent("dist/index.js").path]
        process.currentDirectoryURL = runtimeRoot
        process.environment = runtimeEnvironment().merging([
            "OPENCHATX_PUBLIC_CONFIG": configDirectory.appendingPathComponent("openchatx.toml").path,
            "OPENCHATX_EXTERNAL_MCP_CONFIG": configDirectory.appendingPathComponent("mcp-servers.json").path,
            "OPENCHATX_SUBAGENT_CONFIG": configDirectory.appendingPathComponent("subagents.json").path,
            "OPENCHATX_TOOLBOX_ROOT": appSupport.appendingPathComponent("toolboxes").path,
            "OPENCHATX_AUDIT_LOG": logsDirectory.appendingPathComponent("agent-commands.yaml").path,
            "OPENCHATX_SESSION_DIAGNOSTICS": "1"
        ]) { _, new in new }
        let log = try openLog("runtime.log")
        process.standardOutput = log
        process.standardError = log
        process.terminationHandler = { [weak self] _ in
            // The supervisor owns process references under maintenanceLock.
            // A delayed callback from an old child must not clear a replacement.
            self?.publishSnapshot()
        }
        guard !isLifecycleCancelled else { return }
        invalidateSnapshots()
        try process.run()
        backendProcess = process
        backendOwned = true
        appendDesktopLog("Started OpenChatX runtime pid=\(process.processIdentifier)")
    }

    private func startTunnel() throws {
        guard !isLifecycleCancelled else { return }
        if tunnelProcess?.isRunning == true { return }
        tunnelRecovery.resetObservation()
        let process = Process()
        process.executableURL = tunnelExecutable
        process.arguments = [
            "run",
            "--profile-dir", profileDirectory.path,
            "--profile", "openchatx",
            "--mcp.server-url", "url=\(mcpServerURL)",
            "--health.listen-addr", tunnelHealthListenAddress
        ]
        process.currentDirectoryURL = runtimeRoot
        process.environment = runtimeEnvironment(apiKey: discoverTunnelAPIKey())
        let log = try openLog("tunnel.log")
        process.standardOutput = log
        process.standardError = log
        process.terminationHandler = { [weak self] _ in
            self?.publishSnapshot()
        }
        guard !isLifecycleCancelled else { return }
        invalidateSnapshots()
        try process.run()
        tunnelProcess = process
        tunnelOwned = true
        appendDesktopLog("Started tunnel-client pid=\(process.processIdentifier)")
    }

    private var runtimePort: Int {
        readConfiguredPort(section: nil, key: "port", fallback: Self.defaultRuntimePort)
    }

    private var tunnelHealthPort: Int {
        readConfiguredPort(
            section: "tunnel",
            key: "health_port",
            fallback: Self.defaultTunnelHealthPort
        )
    }

    private func readConfiguredPort(section: String?, key: String, fallback: Int) -> Int {
        let config = appSupport
            .appendingPathComponent("config", isDirectory: true)
            .appendingPathComponent("openchatx.toml")
        guard let source = try? String(contentsOf: config, encoding: .utf8) else {
            return fallback
        }

        var currentSection: String?
        for rawLine in source.split(whereSeparator: { $0.isNewline }) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                currentSection = String(line.dropFirst().dropLast())
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                continue
            }
            guard currentSection == section else { continue }
            guard line.hasPrefix(key), let equals = line.firstIndex(of: "=") else { continue }
            let valueStart = line.index(after: equals)
            let rawValue = line[valueStart...].split(separator: "#", maxSplits: 1)[0]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let port = Int(rawValue), (1...65535).contains(port) { return port }
        }
        return fallback
    }

    private func readConfiguredString(section: String, key: String, fallback: String) -> String {
        guard let raw = readConfiguredRaw(section: section, key: key) else { return fallback }
        let unquoted = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        return unquoted.isEmpty ? fallback : unquoted
    }

    private func readConfiguredBool(section: String, key: String, fallback: Bool) -> Bool {
        guard let raw = readConfiguredRaw(section: section, key: key) else { return fallback }
        switch raw.lowercased() {
        case "true": return true
        case "false": return false
        default: return fallback
        }
    }

    private func readConfiguredRaw(section: String, key: String) -> String? {
        let config = appSupport
            .appendingPathComponent("config", isDirectory: true)
            .appendingPathComponent("openchatx.toml")
        guard let source = try? String(contentsOf: config, encoding: .utf8) else { return nil }
        var currentSection: String?
        for rawLine in source.split(whereSeparator: { $0.isNewline }) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                currentSection = String(line.dropFirst().dropLast())
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                continue
            }
            guard currentSection == section else { continue }
            guard line.hasPrefix(key), let equals = line.firstIndex(of: "=") else { continue }
            let rawValue = line[line.index(after: equals)...].split(separator: "#", maxSplits: 1)[0]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return rawValue.isEmpty ? nil : rawValue
        }
        return nil
    }

    private func migrateLegacyRuntimePort(_ config: URL) throws {
        guard var source = try? String(contentsOf: config, encoding: .utf8) else { return }
        var lines = source.components(separatedBy: .newlines)

        for index in lines.indices {
            let line = lines[index].trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("[") { break }
            guard line.hasPrefix("port"), let equals = line.firstIndex(of: "=") else { continue }
            let rawValue = line[line.index(after: equals)...].split(separator: "#", maxSplits: 1)[0]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard rawValue == "3333" else { break }
            guard let range = lines[index].range(of: "3333") else { break }
            lines[index].replaceSubrange(range, with: String(Self.defaultRuntimePort))
            source = lines.joined(separator: "\n")
            try source.write(to: config, atomically: true, encoding: .utf8)
            return
        }
    }

    private func migrateLegacyTunnelProfile() throws {
        let destination = profileDirectory.appendingPathComponent("openchatx.yaml")
        guard !fileManager.fileExists(atPath: destination.path) else { return }

        let legacy = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("tunnel-client", isDirectory: true)
            .appendingPathComponent("openchatx.yaml")
        guard fileManager.fileExists(atPath: legacy.path) else { return }
        try fileManager.copyItem(at: legacy, to: destination)
        appendDesktopLog("Migrated existing tunnel profile into OpenChatX app data.")
    }

    private func discoverTunnelAPIKey() -> String? {
        if let key = KeychainStore.loadAPIKey(), !key.isEmpty { return key }
        if let key = ProcessInfo.processInfo.environment["CONTROL_PLANE_API_KEY"], !key.isEmpty {
            return key
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", "printf %s \"$CONTROL_PLANE_API_KEY\""]
        do {
            guard let data = try captureLifecycleOutput(process, timeout: 3) else { return nil }
            let value = String(decoding: data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        } catch {
            return nil
        }
    }

    private func runtimeEnvironment(apiKey: String? = nil) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        let bundledBin = runtimeRoot.appendingPathComponent("bin").path
        let inherited = environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        environment["PATH"] = "\(bundledBin):/opt/homebrew/bin:/usr/local/bin:\(inherited)"
        if let apiKey, !apiKey.isEmpty {
            environment["CONTROL_PLANE_API_KEY"] = apiKey
        } else {
            environment.removeValue(forKey: "CONTROL_PLANE_API_KEY")
        }
        environment["OPENCHATX_DESKTOP"] = "1"
        environment["OPENCHATX_DESKTOP_APP_PATH"] = Bundle.main.bundleURL.path
        environment["OPENCHATX_DESKTOP_APP_PID"] = String(ProcessInfo.processInfo.processIdentifier)
        return environment
    }

    // Cache only presentation queries; lifecycle decisions use the official CLI.
    private func hasTunnelProfile(named name: String = "openchatx", allowCached: Bool = false) -> Bool {
        profileProbeLock.lock()
        defer { profileProbeLock.unlock() }
        guard !isLifecycleCancelled else { return false }
        if allowCached, cachedProfileName == name,
           ProcessInfo.processInfo.systemUptime < profileCacheUntil {
            return cachedProfilePresent
        }
        let present = probeTunnelProfile(named: name)
        cachedProfileName = name
        cachedProfilePresent = present
        profileCacheUntil = ProcessInfo.processInfo.systemUptime + (present ? 10 : 2)
        return present
    }

    private func probeTunnelProfile(named name: String) -> Bool {
        guard !isLifecycleCancelled else { return false }
        do {
            let process = Process()
            process.executableURL = tunnelExecutable
            process.arguments = ["profiles", "list", "--profile-dir", profileDirectory.path]
            guard let data = try captureLifecycleOutput(process, timeout: 3) else { return false }
            let text = String(decoding: data, as: UTF8.self)
            return text.split(separator: "\n").contains { line in
                line.split(separator: "\t").first == Substring(name)
            }
        } catch {
            return false
        }
    }

    private func isHealthy(_ url: URL) -> Bool {
        let semaphore = DispatchSemaphore(value: 0)
        var healthy = false
        var request = URLRequest(url: url)
        request.timeoutInterval = 0.7
        request.setValue("close", forHTTPHeaderField: "Connection")
        let session = URLSession(configuration: .ephemeral)
        let task = session.dataTask(with: request) { _, response, _ in
            if let http = response as? HTTPURLResponse {
                healthy = (200..<300).contains(http.statusCode)
            }
            semaphore.signal()
        }
        task.resume()
        let result = semaphore.wait(timeout: .now() + 1.0)
        task.cancel()
        session.invalidateAndCancel()
        return result == .success && healthy
    }

    private func isTunnelHealthy() -> Bool {
        isTunnelHealthy(tunnelHealthURL)
    }

    private func isTunnelHealthy(_ url: URL) -> Bool {
        isTunnelHealthy(readTunnelHealth(url))
    }

    private func isTunnelHealthy(_ health: [String: Any]?) -> Bool {
        guard let json = health,
              json["live"] as? Bool == true,
              let components = json["components"] as? [String: Any],
              let controlPlane = components["control-plane"] as? [String: Any]
        else { return false }
        return controlPlane["status"] as? String == "ok"
    }

    private func readTunnelHealth(_ url: URL) -> [String: Any]? {
        let semaphore = DispatchSemaphore(value: 0)
        var snapshot: [String: Any]?
        var request = URLRequest(url: url)
        request.timeoutInterval = 0.7
        request.setValue("close", forHTTPHeaderField: "Connection")
        let session = URLSession(configuration: .ephemeral)
        let task = session.dataTask(with: request) { data, response, _ in
            defer { semaphore.signal() }
            guard
                let http = response as? HTTPURLResponse,
                (200..<300).contains(http.statusCode),
                let data,
                let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return }
            snapshot = json
        }
        task.resume()
        let result = semaphore.wait(timeout: .now() + 1.0)
        task.cancel()
        session.invalidateAndCancel()
        return result == .success ? snapshot : nil
    }

    private func waitUntilHealthy(_ url: URL, attempts: Int) -> Bool {
        for _ in 0..<attempts {
            guard !isLifecycleCancelled else { return false }
            if isHealthy(url) { return true }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return false
    }

    @discardableResult
    private func terminate(_ process: inout Process?, owned: inout Bool, requireExit: Bool = false) -> Bool {
        guard owned, let value = process, value.isRunning else {
            process = nil
            owned = false
            return true
        }
        value.terminate()
        let deadline = Date().addingTimeInterval(3)
        while value.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if value.isRunning {
            kill(value.processIdentifier, SIGKILL)
            if requireExit {
                let killDeadline = Date().addingTimeInterval(3)
                while value.isRunning && Date() < killDeadline {
                    Thread.sleep(forTimeInterval: 0.05)
                }
                guard !value.isRunning else { return false }
            }
        }
        process = nil
        owned = false
        return true
    }

    private func openLog(_ name: String) throws -> FileHandle {
        let url = logsDirectory.appendingPathComponent(name)
        if !fileManager.fileExists(atPath: url.path) {
            fileManager.createFile(atPath: url.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        return handle
    }

    private func appendDesktopLog(_ message: String) {
        do {
            let handle = try openLog("desktop.log")
            let timestamp = ISO8601DateFormatter().string(from: Date())
            let data = Data("[\(timestamp)] \(message)\n".utf8)
            try handle.write(contentsOf: data)
            try handle.close()
        } catch {
            NSLog("OpenChatX desktop log error: \(error.localizedDescription)")
        }
    }

    private func copyDefault(from source: URL, to destination: URL) throws {
        guard !fileManager.fileExists(atPath: destination.path) else { return }
        try fileManager.copyItem(at: source, to: destination)
    }

    private func syncDefaultToolboxes(from sourceRoot: URL, to destinationRoot: URL) throws {
        try fileManager.createDirectory(at: destinationRoot, withIntermediateDirectories: true)
        let defaultToolboxes = try fileManager.contentsOfDirectory(
            at: sourceRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        for sourceToolbox in defaultToolboxes {
            let values = try sourceToolbox.resourceValues(forKeys: [.isDirectoryKey])
            guard values.isDirectory == true else { continue }
            let destinationToolbox = destinationRoot.appendingPathComponent(
                sourceToolbox.lastPathComponent,
                isDirectory: true
            )
            if !fileManager.fileExists(atPath: destinationToolbox.path) {
                try fileManager.copyItem(at: sourceToolbox, to: destinationToolbox)
                continue
            }

            try syncBuiltinToolboxManifest(from: sourceToolbox, to: destinationToolbox)

            let sourceSkills = sourceToolbox.appendingPathComponent("skills", isDirectory: true)
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: sourceSkills.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else { continue }
            let destinationSkills = destinationToolbox.appendingPathComponent("skills", isDirectory: true)
            try fileManager.createDirectory(at: destinationSkills, withIntermediateDirectories: true)
            for sourceSkill in try fileManager.contentsOfDirectory(
                at: sourceSkills,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) {
                let skillValues = try sourceSkill.resourceValues(forKeys: [.isDirectoryKey])
                guard skillValues.isDirectory == true else { continue }
                let destinationSkill = destinationSkills.appendingPathComponent(
                    sourceSkill.lastPathComponent,
                    isDirectory: true
                )
                if !fileManager.fileExists(atPath: destinationSkill.path) {
                    try fileManager.copyItem(at: sourceSkill, to: destinationSkill)
                }
            }
        }
    }

    private func syncBuiltinToolboxManifest(from sourceToolbox: URL, to destinationToolbox: URL) throws {
        let sourceManifestURL = sourceToolbox.appendingPathComponent("toolbox.json")
        let destinationManifestURL = destinationToolbox.appendingPathComponent("toolbox.json")
        guard
            fileManager.fileExists(atPath: sourceManifestURL.path),
            fileManager.fileExists(atPath: destinationManifestURL.path)
        else { return }

        let sourceData = try Data(contentsOf: sourceManifestURL)
        let destinationData = try Data(contentsOf: destinationManifestURL)
        guard
            var source = try JSONSerialization.jsonObject(with: sourceData) as? [String: Any],
            let destination = try JSONSerialization.jsonObject(with: destinationData) as? [String: Any],
            source["builtin"] as? String != nil
        else { return }

        if let enabled = destination["enabled"] {
            source["enabled"] = enabled
        }

        if var sourceTools = source["tools"] as? [String: Any],
           let destinationTools = destination["tools"] as? [String: Any] {
            for (name, rawSourceTool) in sourceTools {
                guard
                    var sourceTool = rawSourceTool as? [String: Any],
                    let destinationTool = destinationTools[name] as? [String: Any],
                    let enabled = destinationTool["enabled"]
                else { continue }
                sourceTool["enabled"] = enabled
                sourceTools[name] = sourceTool
            }
            source["tools"] = sourceTools
        }

        var output = try JSONSerialization.data(
            withJSONObject: source,
            options: [.prettyPrinted, .sortedKeys]
        )
        output.append(0x0A)
        try output.write(to: destinationManifestURL, options: .atomic)
    }

    private func runAndWait(
        executable: URL,
        arguments: [String],
        environment: [String: String]
    ) throws -> Int32 {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.standardOutput = try openLog("tunnel.log")
        process.standardError = process.standardOutput
        guard !isLifecycleCancelled else { throw DesktopError.message("Runtime stop requested.") }
        try process.run()
        guard waitForLifecycleProcess(process, timeout: 30) else {
            throw DesktopError.message("Tunnel setup canceled or timed out.")
        }
        return process.terminationStatus
    }

    // Drain stdout while the child runs, without waiting indefinitely for EOF
    // if a descendant inherits the pipe. Never persist credential probe output.
    private func captureLifecycleOutput(_ process: Process, timeout: TimeInterval) throws -> Data? {
        guard !isLifecycleCancelled else { return nil }
        let pipe = Pipe()
        let reader = pipe.fileHandleForReading
        defer { try? reader.close() }
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let fd = reader.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0 else { return nil }
        try process.run()
        try? pipe.fileHandleForWriting.close()
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        var reachedEOF = false
        while !isLifecycleCancelled && ProcessInfo.processInfo.systemUptime < deadline {
            if reachedEOF {
                if !process.isRunning {
                    return process.terminationStatus == 0 ? output : nil
                }
            } else {
                let count = buffer.withUnsafeMutableBytes { bytes in
                    Darwin.read(fd, bytes.baseAddress, bytes.count)
                }
                if count > 0 {
                    output.append(contentsOf: buffer.prefix(count))
                    // A profile listing or credential should not require unbounded memory.
                    if output.count > 1024 * 1024 { break }
                    continue
                }
                if count == 0 {
                    reachedEOF = true
                    continue
                }
                if errno == EINTR { continue }
                if errno != EAGAIN && errno != EWOULDBLOCK { break }
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        _ = waitForLifecycleProcess(process, timeout: 0)
        return nil
    }

    private func waitForLifecycleProcess(_ process: Process, timeout: TimeInterval) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while process.isRunning && !isLifecycleCancelled && ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if !process.isRunning { return !isLifecycleCancelled }
        process.terminate()
        let stopDeadline = ProcessInfo.processInfo.systemUptime + 0.5
        while process.isRunning && ProcessInfo.processInfo.systemUptime < stopDeadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        return false
    }
}

enum KeychainStore {
    private static let service = "com.openchatx.desktop"
    static let defaultAccount = "CONTROL_PLANE_API_KEY"

    static func save(apiKey: String, account: String = defaultAccount) throws {
        let data = Data(apiKey.utf8)
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(base as CFDictionary)
        var item = base
        item[kSecValueData as String] = data
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw DesktopError.message("Could not store tunnel credential in Keychain (\(status)).")
        }
    }

    static func loadAPIKey(account: String = defaultAccount) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}

enum DesktopError: Error {
    case message(String)
}

extension DesktopError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}

private extension NSToolbarItem.Identifier {
    static let runtimeControl = NSToolbarItem.Identifier("openchatx.runtime-control")
    static let moreActions = NSToolbarItem.Identifier("openchatx.more-actions")
}

final class AppDelegate: NSObject, NSApplicationDelegate, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandlerWithReply, NSToolbarDelegate {
    private let supervisor = RuntimeSupervisor()
    private var window: NSWindow!
    private var webView: WKWebView!
    private var runtimeToolbarItem: NSToolbarItem?
    private var moreToolbarItem: NSMenuToolbarItem?
    private var timer: Timer?
    private var lastSnapshot: RuntimeSupervisor.Snapshot?
    private var tunnelRestartInProgress = false
    private var pendingRestartDisconnect = false
    private var terminationPending = false
    private var statusItem: NSStatusItem?
    private var desktopPreferencesLoaded = false
    private var closeToTray = true
    private var confirmTunnelRestart = true
    private var notificationsEnabled = true
    private var tunnelDisconnectedNotificationsEnabled = true

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMainMenu()
        buildWindow()
        buildStatusItem()
        supervisor.onSnapshot = { [weak self] snapshot in
            self?.render(snapshot)
        }
        supervisor.start()
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            DispatchQueue.global(qos: .utility).async {
                self.supervisor.maintainRuntime()
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminationPending else { return .terminateLater }
        terminationPending = true
        timer?.invalidate()
        supervisor.requestShutdown {
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !closeToTray
    }

    private func buildStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = NSImage(
                systemSymbolName: "bubble.left.and.bubble.right.fill",
                accessibilityDescription: "OpenChatX"
            )
            button.toolTip = "OpenChatX"
        }

        let menu = NSMenu()
        menu.addItem(
            withTitle: "Open OpenChatX",
            action: #selector(showMainWindow),
            keyEquivalent: ""
        )
        menu.addItem(.separator())
        menu.addItem(
            withTitle: "Pause Agent Access",
            action: #selector(pauseAgentAccess),
            keyEquivalent: ""
        )
        menu.addItem(
            withTitle: "Resume Agent Access",
            action: #selector(resumeAgentAccess),
            keyEquivalent: ""
        )
        menu.addItem(.separator())
        menu.addItem(
            withTitle: "Quit OpenChatX",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        item.menu = menu
        statusItem = item
    }

    @objc private func showMainWindow() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func pauseAgentAccess() {
        supervisor.setAgentAccessPaused(true)
    }

    @objc private func resumeAgentAccess() {
        supervisor.setAgentAccessPaused(false)
    }

    private func applyDesktopPreferencesIfNeeded(_ snapshot: RuntimeSupervisor.Snapshot) {
        guard snapshot.backend else { return }
        supervisor.fetchDesktopPreferences { [weak self] preferences in
            guard let self, !self.terminationPending, let preferences else { return }
            let firstLoad = !self.desktopPreferencesLoaded
            self.desktopPreferencesLoaded = true
            self.closeToTray = preferences.closeToTray
            self.confirmTunnelRestart = preferences.confirmTunnelRestart
            self.notificationsEnabled = preferences.notificationsEnabled
            self.tunnelDisconnectedNotificationsEnabled = preferences.notifyTunnelDisconnected
            if firstLoad, preferences.startMinimized {
                self.window.orderOut(nil)
            }
        }
    }

    private func notifyTunnelDisconnected() {
        guard notificationsEnabled, tunnelDisconnectedNotificationsEnabled else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = [
            "-e",
            "display notification \"The Secure MCP Tunnel lost its control-plane connection.\" with title \"OpenChatX Tunnel disconnected\""
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }

    private func buildMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu(title: "OpenChatX")
        appMenuItem.submenu = appMenu
        appMenu.addItem(
            withTitle: "Quit OpenChatX",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )

        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "Edit")
        editMenuItem.submenu = editMenu
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(
            withTitle: "Paste and Match Style",
            action: #selector(NSTextView.pasteAsPlainText(_:)),
            keyEquivalent: "V"
        )
        editMenu.addItem(withTitle: "Delete", action: #selector(NSText.delete(_:)), keyEquivalent: "")
        editMenu.addItem(.separator())
        editMenu.addItem(
            withTitle: "Select All",
            action: #selector(NSText.selectAll(_:)),
            keyEquivalent: "a"
        )

        NSApp.mainMenu = mainMenu
    }

    private func buildWindow() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1240, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "OpenChatX"
        window.center()
        window.minSize = NSSize(width: 900, height: 620)
        window.tabbingMode = .disallowed
        window.toolbarStyle = .unifiedCompact

        let toolbar = NSToolbar(identifier: "openchatx.main-toolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        window.toolbar = toolbar

        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false
        window.contentView = root

        let webViewConfiguration = WKWebViewConfiguration()
        let userContentController = WKUserContentController()
        userContentController.addScriptMessageHandler(
            self,
            contentWorld: .page,
            name: "openExternal"
        )
        webViewConfiguration.userContentController = userContentController
        webView = WKWebView(frame: .zero, configuration: webViewConfiguration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(webView)

        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            webView.topAnchor.constraint(equalTo: root.topAnchor),
            webView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])

        showStartingPage()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [
            .flexibleSpace,
            .runtimeControl,
            .moreActions,
        ]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [
            .flexibleSpace,
            .runtimeControl,
            .moreActions,
        ]
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        switch itemIdentifier {
        case .runtimeControl:
            let item = toolbarButton(
                identifier: itemIdentifier,
                label: "Start Runtime",
                symbol: "play.fill",
                action: #selector(toggleRuntime)
            )
            runtimeToolbarItem = item
            return item
        case .moreActions:
            let item = NSMenuToolbarItem(itemIdentifier: itemIdentifier)
            item.label = "More"
            item.paletteLabel = "More"
            item.toolTip = "More"
            item.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: "More")
            item.menu = makeMoreMenu()
            moreToolbarItem = item
            return item
        default:
            return nil
        }
    }

    private func toolbarButton(
        identifier: NSToolbarItem.Identifier,
        label: String,
        symbol: String,
        action: Selector
    ) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = label
        item.paletteLabel = label
        item.toolTip = label
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        item.target = self
        item.action = action
        return item
    }

    private func render(_ snapshot: RuntimeSupervisor.Snapshot) {
        guard !terminationPending, let restartPending = supervisor.acceptSnapshot(snapshot) else { return }
        let previous = lastSnapshot
        lastSnapshot = snapshot
        runtimeToolbarItem?.label = snapshot.backend ? "Stop Runtime" : "Start Runtime"
        runtimeToolbarItem?.toolTip = runtimeToolbarItem?.label
        runtimeToolbarItem?.image = NSImage(
            systemSymbolName: snapshot.backend ? "stop.fill" : "play.fill",
            accessibilityDescription: runtimeToolbarItem?.label
        )
        moreToolbarItem?.menu = makeMoreMenu()
        applyDesktopPreferencesIfNeeded(snapshot)
        if !snapshot.runtimeRequested || snapshot.tunnel {
            pendingRestartDisconnect = false
        } else {
            if previous?.tunnel == true, restartPending {
                pendingRestartDisconnect = true
            }
            if (previous?.tunnel == true || pendingRestartDisconnect),
               !restartPending, snapshot.tunnelProfile {
                pendingRestartDisconnect = false
                notifyTunnelDisconnected()
            }
        }

        if snapshot.backend {
            let dashboardURL = supervisor.dashboardURL
            if webView.url?.host != dashboardURL.host || webView.url?.port != dashboardURL.port {
                webView.load(URLRequest(url: dashboardURL))
            }
        } else {
            showStartingPage()
        }
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil,
           let url = navigationAction.request.url,
           let scheme = url.scheme?.lowercased(),
           ["http", "https", "mailto"].contains(scheme) {
            NSWorkspace.shared.open(url)
        }
        return nil
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping (Any?, String?) -> Void
    ) {
        guard
            message.name == "openExternal",
            message.frameInfo.isMainFrame,
            let rawURL = message.body as? String,
            let url = URL(string: rawURL),
            let scheme = url.scheme?.lowercased(),
            ["http", "https"].contains(scheme),
            url.host != nil
        else {
            replyHandler(false, "Invalid external URL.")
            return
        }
        let opened = NSWorkspace.shared.open(url)
        replyHandler(opened, opened ? nil : "macOS could not open the external URL.")
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        completionHandler(alert.runModal() == .alertFirstButtonReturn)
    }

    private func showStartingPage() {
        webView.loadHTMLString(
            """
            <html>
            <head>
              <meta name="color-scheme" content="light dark">
              <style>
                :root {
                  color-scheme: light dark;
                  --bg: #f7f7f7;
                  --fg: #222225;
                  --muted: #6e6e73;
                }
                @media (prefers-color-scheme: dark) {
                  :root {
                    --bg: #1c1c1e;
                    --fg: #f2f2f7;
                    --muted: #aeaeb2;
                  }
                }
                body {
                  font-family: -apple-system, BlinkMacSystemFont, sans-serif;
                  display: flex;
                  align-items: center;
                  justify-content: center;
                  height: 100vh;
                  margin: 0;
                  background: var(--bg);
                  color: var(--fg);
                }
                .startup { text-align: center; }
                .startup h2 { margin: 0; font-size: 28px; }
                .startup p { margin: 18px 0 0; color: var(--muted); font-size: 16px; }
              </style>
            </head>
            <body>
              <div class="startup"><h2>OpenChatX</h2><p>Starting local capability runtime…</p></div>
            </body>
            </html>
            """,
            baseURL: nil
        )
    }

    @objc private func toggleRuntime() {
        guard !terminationPending else { return }
        if lastSnapshot?.backend == true {
            supervisor.requestStop()
        } else {
            supervisor.start()
        }
    }

    @objc private func restartRuntime() {
        guard !terminationPending else { return }
        supervisor.restart()
    }

    @objc private func restartTunnel() {
        guard !terminationPending, !tunnelRestartInProgress else { return }
        if confirmTunnelRestart {
            let alert = NSAlert()
            alert.messageText = "Restart Tunnel"
            alert.informativeText = "Restart only the tunnel? In-flight remote requests may be interrupted."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Restart Tunnel")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn, !terminationPending else { return }
        }
        tunnelRestartInProgress = true
        moreToolbarItem?.menu = makeMoreMenu()
        supervisor.restartTunnel { [weak self] error in
            guard let self else { return }
            self.tunnelRestartInProgress = false
            self.moreToolbarItem?.menu = self.makeMoreMenu()
            if !self.terminationPending, let error {
                let failure = NSAlert(error: error)
                failure.runModal()
            }
        }
    }

    @objc private func openLogs() {
        NSWorkspace.shared.open(supervisor.logsDirectory)
    }

    private func makeMoreMenu() -> NSMenu {
        let menu = NSMenu(title: "")
        menu.autoenablesItems = false

        let restart = NSMenuItem(
            title: "Restart Runtime",
            action: #selector(restartRuntime),
            keyEquivalent: ""
        )
        restart.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
        restart.target = self
        restart.isEnabled = lastSnapshot?.backend == true
        menu.addItem(restart)

        let tunnel = NSMenuItem(
            title: lastSnapshot?.tunnel == true ? "Tunnel Connected" : "Connect Tunnel…",
            action: #selector(setupTunnel),
            keyEquivalent: ""
        )
        tunnel.image = NSImage(systemSymbolName: "link", accessibilityDescription: nil)
        tunnel.target = self
        tunnel.isEnabled = lastSnapshot?.tunnel != true
        menu.addItem(tunnel)

        let restartTunnelItem = NSMenuItem(
            title: "Restart Tunnel",
            action: #selector(restartTunnel),
            keyEquivalent: ""
        )
        restartTunnelItem.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
        restartTunnelItem.target = self
        restartTunnelItem.isEnabled = !tunnelRestartInProgress && lastSnapshot?.backend == true &&
            lastSnapshot?.tunnelProfile == true && lastSnapshot?.tunnelOwned == true
        menu.addItem(restartTunnelItem)

        menu.addItem(.separator())

        let logs = NSMenuItem(title: "Open Logs", action: #selector(openLogs), keyEquivalent: "")
        logs.image = NSImage(
            systemSymbolName: "doc.text.magnifyingglass",
            accessibilityDescription: nil
        )
        logs.target = self
        menu.addItem(logs)

        return menu
    }

    @objc private func setupTunnel() {
        guard !terminationPending else { return }
        let hasProfile = lastSnapshot?.tunnelProfile ?? false
        let alert = NSAlert()
        alert.messageText = "Connect OpenAI Secure MCP Tunnel"
        alert.informativeText = hasProfile
            ? "Enter the tunnel control-plane API key. It is stored only in your macOS Keychain and passed to tunnel-client locally."
            : "Enter the Tunnel ID and control-plane API key from your OpenAI tunnel setup. The API key is stored only in your macOS Keychain."
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.frame = NSRect(x: 0, y: 0, width: 380, height: hasProfile ? 54 : 98)

        var tunnelIDField: NSTextField?
        if !hasProfile {
            stack.addArrangedSubview(NSTextField(labelWithString: "Tunnel ID"))
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 380, height: 24))
            field.placeholderString = "tun_…"
            field.widthAnchor.constraint(equalToConstant: 380).isActive = true
            stack.addArrangedSubview(field)
            tunnelIDField = field
        }

        stack.addArrangedSubview(NSTextField(labelWithString: "Control-plane API key"))
        let apiKeyField = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 380, height: 24))
        apiKeyField.placeholderString = "API key"
        apiKeyField.widthAnchor.constraint(equalToConstant: 380).isActive = true
        stack.addArrangedSubview(apiKeyField)

        alert.accessoryView = stack
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        supervisor.setupTunnel(tunnelID: tunnelIDField?.stringValue, apiKey: apiKeyField.stringValue)
    }

}

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.regular)
application.run()
