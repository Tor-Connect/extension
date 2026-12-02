import Foundation
import Darwin

private let helperVersion = "1.20.8"
private let proxyPort = 9050
private let appSupport = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/TorChrome", isDirectory: true)
private let runtime = appSupport.appendingPathComponent("runtime", isDirectory: true)
private let bundleDirectory = runtime.appendingPathComponent("bundle", isDirectory: true)
private let dataDirectory = appSupport.appendingPathComponent("data", isDirectory: true)
private let configURL = appSupport.appendingPathComponent("torrc")
private let extensionIDURL = appSupport.appendingPathComponent("extension-id")
private let manualBridgeConnectTimeout: TimeInterval = 5 * 60
private let initialBridgeNoProgressTimeout: TimeInterval = 90
private let bridgeRecoveryNoProgressTimeout: TimeInterval = 60
private let maxUnattributedRecoveryAttempts = 2
private let manualBridgeTimeoutMessage = "Could not connect through this bridge within 5 minutes."
private let maxPingWorkerTimeout: TimeInterval = 90
private let pingWorkerError = "Could not ping bridges."
private let nativeOutputLock = NSLock()
private let pingRequestLock = NSLock()
private let pingProcessLock = NSLock()
private let pingWorkerQueue = DispatchQueue(label: "org.torconnect.ping-worker", qos: .utility)
private var pingRequestInProgress = false
private var activePingProcess: Process?
private var pingHostStopping = false

final class Helper {
    private var tor: Process?
    private var state = "disconnected"
    private var message = ""
    private var startupDiagnostic: String?
    private var startupDiagnostics: [String] = []
    private var transportLaunchDirectory: URL?
    private var bridgeTargets: [BridgeTarget] = []
    private var currentBridgeIndex: Int?
    private var lastAttributableBridgeIndex: Int?
    private var finalFailureBridgeIdentity: [String: Any]?
    private var bridgeActivity: String?
    private var builtCircuits: [String: Int] = [:]
    private var exitRelayCandidates: Set<String> = []
    private var exitRelayLookupsInProgress: Set<String> = []
    private var controlMonitorState = "stopped"
    private var controlMonitorError: String?
    private var controlSnapshotCount = 0
    private var exitNodesApplied = false
    private var reconnectSince: Date?
    private var autoRecoveryBridges: [String] = []
    private var autoRecoveryIndices: [Int] = []
    private var autoRecoveryTried: Set<Int> = []
    private var autoRecoveryUnattributedAttempts = 0
    private var autoRecoveryInProgress = false
    private var recoveryClaimedProcess: Process?
    private var recoveryAttemptSince: Date?
    private var recoveryStableSince: Date?
    private var lastBootstrapProgress = -1
    private var recoveryGeneration = 0
    private var connectedAt: Int64?
    private var ipv4GeoIPLoaded = false
    private var ipv6GeoIPLoaded = false
    private var ipv4CountryRanges: [IPv4CountryRange] = []
    private var ipv6CountryRanges: [IPv6CountryRange] = []
    private var lastError: String?
    private var stopping = false
    private var exitCountry = ""
    private var exitRelayIp = ""
    private var exitRelayCountry = ""
    private var exitRelayCircuitId = ""
    private var selectedExitCircuitId = ""
    private var controlReadBuffers: [Int32: Data] = [:]
    private let controlReadBufferLock = NSLock()
    private let lock = NSLock()

    private struct BridgeTarget {
        let index: Int
        let transport: String
        let address: String
        let fingerprint: String?
    }

    private struct IPv4CountryRange {
        let first: UInt32
        let last: UInt32
        let country: String
    }

    private struct IPv6CountryRange {
        let first: Data
        let last: Data
        let country: String
    }

    func handle(_ request: [String: Any]) -> [String: Any] {
        guard let id = request["id"] as? Int, let command = request["command"] as? String else {
            return ["ok": false, "error": "Invalid request."]
        }
        var response: [String: Any]
        switch command {
        case "status":
            response = status()
        case "ping":
            response = pingBridges(request["bridges"] as? String ?? "")
        case "countries":
            response = bridgeCountries(request["bridges"] as? String ?? "")
        case "start":
            response = start(
                mode: request["mode"] as? String ?? "",
                bridges: request["bridges"] as? String ?? "",
                selectedBridgeIndex: request["selectedBridgeIndex"] as? Int,
                bridgeIndices: request["bridgeIndices"] as? [Int],
                recoveryBridges: request["recoveryBridges"] as? [String],
                recoveryIndices: request["recoveryIndices"] as? [Int],
                exitCountry: request["exitCountry"] as? String ?? ""
            )
        case "stop":
            stop()
            response = status()
        default:
            response = ["ok": false, "error": "Unsupported command."]
        }
        response["id"] = id
        return response
    }

    private func status() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        if tor?.isRunning == true { return statusPayload(ok: true) }
        if tor != nil && state == "starting" {
            return statusPayload(ok: true)
        }
        if state == "failed" {
            return statusPayload(ok: false)
        }
        if state != "disconnected" { state = "disconnected" }
        if executable(named: "tor") == nil {
            return ["ok": true, "state": "missing_runtime", "message": "Install the Tor runtime first.", "helperVersion": helperVersion]
        }
        return ["ok": true, "state": "disconnected", "message": "Ready to connect.", "helperVersion": helperVersion]
    }

    private func statusPayload(ok: Bool) -> [String: Any] {
        var payload: [String: Any] = [
            "ok": ok,
            "state": state,
            "message": message,
            "diagnostics": startupDiagnostics,
            "bridgeCount": bridgeTargets.count,
            "builtCircuitCount": builtCircuits.count,
            "helperVersion": helperVersion,
            "controlMonitorState": controlMonitorState,
            "controlSnapshotCount": controlSnapshotCount
        ]
        if let lastError { payload["error"] = lastError }
        if let controlMonitorError { payload["controlMonitorError"] = controlMonitorError }
        if state == "connected", let connectedAt { payload["connectedAt"] = connectedAt }
        if let currentBridgeIndex { payload["currentBridgeIndex"] = currentBridgeIndex }
        if let bridgeActivity { payload["bridgeActivity"] = bridgeActivity }
        if let currentBridgeIndex,
           let target = bridgeTargets.first(where: { $0.index == currentBridgeIndex }) {
            payload["bridgeTransport"] = target.transport
            payload["bridgeAddress"] = target.address
            if let fingerprint = target.fingerprint { payload["bridgeFingerprint"] = fingerprint }
            if state == "connected", let country = countryCode(for: target.address) {
                payload["bridgeCountryCode"] = country
            }
        }
        if state == "failed", let finalFailureBridgeIdentity {
            payload.merge(finalFailureBridgeIdentity) { _, new in new }
        }
        if state == "connected", !exitRelayIp.isEmpty,
           !selectedExitCircuitId.isEmpty, exitRelayCircuitId == selectedExitCircuitId {
            payload["exitRelayIp"] = exitRelayIp
            if !exitRelayCountry.isEmpty { payload["exitRelayCountryCode"] = exitRelayCountry }
        }
        payload.merge(liveStatistics()) { _, new in new }
        return payload
    }

    private func liveStatistics() -> [String: Any] {
        var values: [String: Any] = [:]
        let portURL = dataDirectory.appendingPathComponent("control-port")
        let cookieURL = dataDirectory.appendingPathComponent("control_auth_cookie")
        if let portText = try? String(contentsOf: portURL, encoding: .utf8),
           let port = UInt16(portText.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":").last ?? ""),
           let cookie = try? Data(contentsOf: cookieURL), cookie.count == 32 {
            let descriptor = socket(AF_INET, SOCK_STREAM, 0)
            if descriptor >= 0 {
                defer { clearControlReadBuffer(descriptor); close(descriptor) }
                var timeout = timeval(tv_sec: 0, tv_usec: 350_000)
                _ = setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
                var address = sockaddr_in()
                address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                address.sin_family = sa_family_t(AF_INET)
                address.sin_port = port.bigEndian
                address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
                let connected = withUnsafePointer(to: &address) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                if connected == 0 {
                    let hex = cookie.map { String(format: "%02x", $0) }.joined()
                    if sendControlCommand("AUTHENTICATE \(hex)", to: descriptor),
                       readControlReply(from: descriptor)?.contains("250 OK") == true,
                       sendControlCommand("GETINFO traffic/read traffic/written", to: descriptor),
                       let reply = readControlReply(from: descriptor) {
                        for (key, field) in [("traffic/read", "downloadBytes"), ("traffic/written", "uploadBytes")] {
                            if let range = reply.range(of: "250-\(key)=") {
                                let digits = reply[range.upperBound...].prefix(while: \.isNumber)
                                if let count = Int64(digits) { values[field] = count }
                            }
                        }
                    }
                }
            }
        }
        if let pid = tor?.processIdentifier {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/ps")
            process.arguments = ["-o", "rss=", "-p", String(pid)]
            process.standardOutput = output
            if (try? process.run()) != nil {
                let text = String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                process.waitUntilExit()
                if let kb = Int64(text.trimmingCharacters(in: .whitespacesAndNewlines)) { values["memoryBytes"] = kb * 1024 }
            }
        }
        return values
    }

    private func countryCode(for endpoint: String) -> String? {
        let host: String
        if endpoint.hasPrefix("["), let close = endpoint.firstIndex(of: "]") {
            host = String(endpoint[endpoint.index(after: endpoint.startIndex)..<close])
        } else if let colon = endpoint.lastIndex(of: ":"),
                  endpoint[endpoint.index(after: colon)...].allSatisfy(\.isNumber) {
            host = String(endpoint[..<colon])
        } else {
            host = endpoint
        }

        var ipv4 = in_addr()
        if host.withCString({ inet_pton(AF_INET, $0, &ipv4) }) == 1 {
            loadIPv4GeoIPDataIfNeeded()
            return countryCode(for: UInt32(bigEndian: ipv4.s_addr))
        }

        var ipv6 = in6_addr()
        guard host.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 else { return nil }
        loadIPv6GeoIPDataIfNeeded()
        let address = withUnsafeBytes(of: &ipv6) { Data($0.prefix(16)) }
        return countryCode(for: address)
    }

    private func loadIPv4GeoIPDataIfNeeded() {
        guard !ipv4GeoIPLoaded else { return }
        ipv4GeoIPLoaded = true
        let dataDirectory = bundleDirectory.appendingPathComponent("data", isDirectory: true)
        if let contents = try? String(contentsOf: dataDirectory.appendingPathComponent("geoip"), encoding: .utf8) {
            ipv4CountryRanges = contents.split(whereSeparator: \.isNewline).compactMap { line in
                let fields = line.split(separator: ",", omittingEmptySubsequences: false)
                guard fields.count == 3,
                      let first = UInt32(fields[0]),
                      let last = UInt32(fields[1]) else { return nil }
                let country = String(fields[2]).lowercased()
                guard country.count == 2, country != "??" else { return nil }
                return IPv4CountryRange(first: first, last: last, country: country)
            }
        }
    }

    private func loadIPv6GeoIPDataIfNeeded() {
        guard !ipv6GeoIPLoaded else { return }
        ipv6GeoIPLoaded = true
        let dataDirectory = bundleDirectory.appendingPathComponent("data", isDirectory: true)
        if let contents = try? String(contentsOf: dataDirectory.appendingPathComponent("geoip6"), encoding: .utf8) {
            ipv6CountryRanges = contents.split(whereSeparator: \.isNewline).compactMap { line in
                let fields = line.split(separator: ",", omittingEmptySubsequences: false)
                guard fields.count == 3,
                      let first = ipv6Bytes(String(fields[0])),
                      let last = ipv6Bytes(String(fields[1])) else { return nil }
                let country = String(fields[2]).lowercased()
                guard country.count == 2, country != "??" else { return nil }
                return IPv6CountryRange(first: first, last: last, country: country)
            }
        }
    }

    private func ipv6Bytes(_ value: String) -> Data? {
        var address = in6_addr()
        guard value.withCString({ inet_pton(AF_INET6, $0, &address) }) == 1 else { return nil }
        return withUnsafeBytes(of: &address) { Data($0.prefix(16)) }
    }

    private func countryCode(for address: UInt32) -> String? {
        var lower = 0
        var upper = ipv4CountryRanges.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            let range = ipv4CountryRanges[middle]
            if address < range.first { upper = middle }
            else if address > range.last { lower = middle + 1 }
            else { return range.country }
        }
        return nil
    }

    private func countryCode(for address: Data) -> String? {
        var lower = 0
        var upper = ipv6CountryRanges.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            let range = ipv6CountryRanges[middle]
            if address.lexicographicallyPrecedes(range.first) { upper = middle }
            else if range.last.lexicographicallyPrecedes(address) { lower = middle + 1 }
            else { return range.country }
        }
        return nil
    }

    private func start(mode: String, bridges: String, selectedBridgeIndex: Int?,
                       bridgeIndices: [Int]? = nil,
                       recoveryBridges: [String]? = nil,
                       recoveryIndices: [Int]? = nil,
                       recoveryTried: Set<Int> = [],
                       exitCountry: String = "") -> [String: Any] {
        lock.lock(); let alreadyRunning = tor?.isRunning == true; lock.unlock()
        if alreadyRunning { return status() }
        guard mode == "snowflake" || mode == "manual" else {
            return ["ok": false, "error": "Choose Snowflake or manual bridge lines."]
        }
        guard let torURL = executable(named: "tor"),
              let transportURL = executable(named: "lyrebird") ?? executable(named: "lyrebird-macos") else {
            return ["ok": true, "state": "missing_runtime", "message": "Tor and lyrebird executables are required in the runtime folder."]
        }

        let bridgeLines: [String]
        var autoBridges: [String] = []
        var bridgeIndexOffset = 0
        if mode == "snowflake" {
            // Tor's documented example Snowflake bridge configuration; 192.0.2.3 is a
            // placeholder endpoint consumed by the Snowflake transport, not a relay address.
            bridgeLines = ["Bridge snowflake 192.0.2.3:80 2B280B23E1107BB62ABFC40DDCC8824814F80A72 fingerprint=2B280B23E1107BB62ABFC40DDCC8824814F80A72 url=https://1098762253.rsc.cdn77.org front=www.phpmyadmin.net,cdn.zk.mk ice=stun:stun.antisip.com:3478,stun:stun.epygi.com:3478,stun:stun.uls.co.za:3478,stun:stun.voipgate.com:3478,stun:stun.mixvoip.com:3478,stun:stun.nextcloud.com:443 utls-imitate=hellorandomizedalpn"]
        } else {
            guard let parsed = parseBridgeLines(bridges), !parsed.isEmpty else {
                return ["ok": false, "error": "Enter one or more valid obfs4, WebTunnel, or Snowflake bridge lines."]
            }
            autoBridges = parsed
            if let selectedBridgeIndex {
                guard selectedBridgeIndex > 0, parsed.count == 1 else {
                    return ["ok": false, "error": "Choose one valid bridge from Settings."]
                }
                bridgeIndexOffset = selectedBridgeIndex - 1
            }
            bridgeLines = parsed.map { $0.hasPrefix("Bridge ") ? $0 : "Bridge \($0)" }
        }
        var configuredRecoveryBridges: [String]?
        if let recoveryBridges {
            guard mode == "manual", (1...20).contains(recoveryBridges.count),
                  let parsedRecoveryBridges = parseBridgeLines(recoveryBridges.joined(separator: "\n")),
                  parsedRecoveryBridges.count == recoveryBridges.count else {
                return ["ok": false, "error": "Choose one or more valid recovery bridges."]
            }
            configuredRecoveryBridges = parsedRecoveryBridges
        }
        let validBridgeIndices = bridgeIndices.flatMap { indices -> [Int]? in
            guard indices.count == bridgeLines.count,
                  Set(indices).count == indices.count,
                  indices.allSatisfy({ (1...20).contains($0) }) else { return nil }
            return indices
        }
        let validRecoveryIndices = recoveryIndices.flatMap { indices -> [Int]? in
            guard let configuredRecoveryBridges,
                  indices.count == configuredRecoveryBridges.count,
                  Set(indices).count == indices.count,
                  indices.allSatisfy({ (1...20).contains($0) }) else { return nil }
            return indices
        }
        let configuredBridgeTargets = mode == "manual"
            ? parseBridgeTargets(from: bridgeLines, indexOffset: bridgeIndexOffset, indices: validBridgeIndices) : []

        do {
            try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: appSupport.path)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dataDirectory.path)
            // Tor splits the ClientTransportPlugin exec command on whitespace.
            // A quoted path under "Application Support" is still split at the space,
            // so expose Lyrebird through a private, space-free symlink.
            let launchDirectory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
                .appendingPathComponent("torchrome-\(UUID().uuidString.lowercased())", isDirectory: true)
            try FileManager.default.createDirectory(
                at: launchDirectory,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            let launchTransportURL = launchDirectory.appendingPathComponent("lyrebird")
            try FileManager.default.createSymbolicLink(at: launchTransportURL, withDestinationURL: transportURL)
            let transportPath = launchTransportURL.path
            lock.lock(); transportLaunchDirectory = launchDirectory; lock.unlock()
            let controlLines = [
                "ControlPort auto",
                "ControlListenAddress 127.0.0.1",
                "ControlPortWriteToFile \"\(dataDirectory.appendingPathComponent("control-port").path)\"",
                "CookieAuthentication 1"
            ]
            let config = ([
                "DataDirectory \"\(dataDirectory.path)\"",
                "SocksPort 127.0.0.1:\(proxyPort) IsolateSOCKSAuth"
            ] + controlLines + [
                "Log notice stdout",
                "UseBridges 1",
                "ClientTransportPlugin meek_lite,obfs4,snowflake,webtunnel exec \(transportPath)"
            ] + bridgeLines).joined(separator: "\n") + "\n"
            try config.write(to: configURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
            try? FileManager.default.removeItem(at: dataDirectory.appendingPathComponent("control-port"))
            try? FileManager.default.removeItem(at: dataDirectory.appendingPathComponent("control_auth_cookie"))

            let process = Process()
            process.executableURL = torURL
            process.currentDirectoryURL = torURL.deletingLastPathComponent()
            process.arguments = ["-f", configURL.path]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            let outputHandle = pipe.fileHandleForReading
            outputHandle.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                guard !data.isEmpty else {
                    handle.readabilityHandler = nil
                    return
                }
                guard let output = String(data: data, encoding: .utf8) else { return }
                if let diagnostics = self?.safeDiagnostics(from: output), !diagnostics.isEmpty {
                    self?.lock.lock()
                    for diagnostic in diagnostics where self?.startupDiagnostics.contains(diagnostic) != true {
                        self?.startupDiagnostics.append(diagnostic)
                    }
                    self?.startupDiagnostics = Array((self?.startupDiagnostics ?? []).suffix(5))
                    self?.startupDiagnostic = self?.startupDiagnostics.joined(separator: " ")
                    self?.lock.unlock()
                }
                if let progress = self?.bootstrapProgress(from: output) {
                    self?.lock.lock()
                    if progress > (self?.lastBootstrapProgress ?? -1), self?.autoRecoveryInProgress == true {
                        self?.recoveryAttemptSince = Date()
                    }
                    self?.lastBootstrapProgress = max(self?.lastBootstrapProgress ?? -1, progress)
                    if progress >= 100 {
                        if self?.connectedAt == nil {
                            self?.connectedAt = Int64(Date().timeIntervalSince1970 * 1000)
                        }
                        self?.state = "connected"
                        self?.message = "Tor connected."
                    } else {
                        self?.connectedAt = nil
                        self?.state = "starting"
                        self?.message = progress == 0
                            ? "Starting Tor connection… 0%"
                            : "Connecting to Tor… \(progress)%"
                    }
                    self?.lock.unlock()
                }
            }
            process.terminationHandler = { [weak self, outputHandle] finishedProcess in
                outputHandle.readabilityHandler = nil
                guard let self else { return }
                self.lock.lock()
                if self.state == "failed" && self.lastError == manualBridgeTimeoutMessage {
                    // Keep the timeout message after terminating Tor.
                } else if self.stopping || self.state == "disconnected" {
                    self.state = "disconnected"
                    self.message = "Tor stopped."
                } else if finishedProcess.terminationStatus != 0 {
                    let diagnostic = self.startupDiagnostic.map { " Tor reported: \($0)" } ?? " Check the runtime and bridge configuration."
                    let termination = finishedProcess.terminationReason == .uncaughtSignal
                        ? "signal \(finishedProcess.terminationStatus)"
                        : "exit code \(finishedProcess.terminationStatus)"
                    self.lastError = "Tor stopped before connecting (\(termination)).\(diagnostic)"
                    self.state = "failed"
                    self.message = self.lastError ?? "Tor stopped before connecting."
                } else {
                    self.state = "disconnected"
                    self.message = "Tor stopped."
                }
                self.tor = nil
                let launchDirectory = self.transportLaunchDirectory
                self.transportLaunchDirectory = nil
                self.lock.unlock()
                if let launchDirectory { try? FileManager.default.removeItem(at: launchDirectory) }
            }
            lock.lock()
            tor = process
            bridgeTargets = configuredBridgeTargets
            currentBridgeIndex = configuredBridgeTargets.count == 1 ? configuredBridgeTargets[0].index : nil
            lastAttributableBridgeIndex = currentBridgeIndex
            finalFailureBridgeIdentity = nil
            bridgeActivity = nil
            builtCircuits = [:]
            exitRelayCandidates = []
            exitRelayLookupsInProgress = []
            controlMonitorState = "starting"
            controlMonitorError = nil
            controlSnapshotCount = 0
            exitNodesApplied = false
            exitRelayIp = ""; exitRelayCountry = ""; exitRelayCircuitId = ""
            selectedExitCircuitId = ""
            reconnectSince = nil
            autoRecoveryBridges = configuredRecoveryBridges ?? ((mode == "manual" && selectedBridgeIndex == nil) ? autoBridges : [])
            if let configuredRecoveryBridges {
                autoRecoveryIndices = validRecoveryIndices ?? Array(1..<(configuredRecoveryBridges.count + 1))
            } else if !autoRecoveryBridges.isEmpty {
                autoRecoveryIndices = validBridgeIndices ?? Array((bridgeIndexOffset + 1)...(bridgeIndexOffset + autoBridges.count))
            } else {
                autoRecoveryIndices = []
            }
            autoRecoveryTried = recoveryTried
            if configuredRecoveryBridges == nil { autoRecoveryUnattributedAttempts = 0 }
            autoRecoveryInProgress = configuredRecoveryBridges != nil || (mode == "manual" && selectedBridgeIndex == nil && !autoBridges.isEmpty)
            recoveryAttemptSince = autoRecoveryInProgress ? Date() : nil
            recoveryStableSince = nil
            let shouldStartRecoveryWatchdog = !autoRecoveryBridges.isEmpty
            recoveryGeneration += 1
            let watchdogGeneration = recoveryGeneration
            connectedAt = nil
            lastBootstrapProgress = -1
            state = "starting"
            message = "Starting Tor…"
            startupDiagnostic = nil
            startupDiagnostics = []
            lastError = nil
            stopping = false
            self.exitCountry = exitCountry
            lock.unlock()
            do {
                try process.run()
                let controlPortFile = dataDirectory.appendingPathComponent("control-port")
                let cookieFile = dataDirectory.appendingPathComponent("control_auth_cookie")
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    self?.monitorControlPort(portFile: controlPortFile, cookieFile: cookieFile,
                                             targets: configuredBridgeTargets, process: process)
                }
                if shouldStartRecoveryWatchdog {
                    DispatchQueue.global(qos: .utility).async { [weak self] in
                        self?.autoRecoveryWatchdog(process: process, generation: watchdogGeneration)
                    }
                }
                if mode == "manual", selectedBridgeIndex != nil {
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + manualBridgeConnectTimeout) { [weak self] in
                        self?.manualBridgeTimeoutWatchdog(process: process, generation: watchdogGeneration)
                    }
                }
            } catch {
                lock.lock(); tor = nil; let launchDirectory = transportLaunchDirectory; transportLaunchDirectory = nil; state = "disconnected"; lock.unlock()
                if let launchDirectory { try? FileManager.default.removeItem(at: launchDirectory) }
                let detail = error as NSError
                return [
                    "ok": false,
                    "error": "macOS could not launch Tor at \(torURL.path): \(detail.localizedDescription) (\(detail.domain) code \(detail.code)). In Terminal, try: \"\(torURL.path)\" --version"
                ]
            }
            return ["ok": true, "state": "starting", "message": "Tor started. Waiting for a connection…", "bridgeCount": configuredBridgeTargets.count]
        } catch {
            lock.lock(); let launchDirectory = transportLaunchDirectory; transportLaunchDirectory = nil; lock.unlock()
            if let launchDirectory { try? FileManager.default.removeItem(at: launchDirectory) }
            return ["ok": false, "error": "Could not start Tor: \(error.localizedDescription)"]
        }
    }

    private func manualBridgeTimeoutWatchdog(process: Process, generation: Int) {
        lock.lock()
        guard recoveryGeneration == generation, tor === process, state == "starting" else {
            lock.unlock()
            return
        }
        state = "failed"
        lastError = manualBridgeTimeoutMessage
        message = manualBridgeTimeoutMessage
        lock.unlock()

        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        lock.lock()
        if tor === process { tor = nil }
        lock.unlock()
    }

    private func parseBridgeLines(_ raw: String) -> [String]? {
        let lines = raw.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard lines.count <= 20 else { return nil }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 .:/?=&,+%_-[]")
        let addressPattern = #"^(\[[\da-fA-F:]+\]|[\d.]+):(\d{1,5})$"#
        var normalizedLines = lines
        for (index, line) in lines.enumerated() {
            guard line.unicodeScalars.allSatisfy({ allowed.contains($0) }),
                  !line.contains("#"), !line.contains("\"") else { return nil }
            let hasBridgePrefix = line.split(whereSeparator: \.isWhitespace).first == "Bridge"
            let bridgeContent = hasBridgePrefix
                ? String(line.dropFirst("Bridge".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                : line
            guard let first = bridgeContent.split(whereSeparator: \.isWhitespace).first else { return nil }
            let firstStr = String(first)
            if ["obfs4", "webtunnel", "snowflake", "meek_lite"].contains(firstStr.lowercased()) {
                guard bridgeContent.split(whereSeparator: \.isWhitespace).count >= 2 else { return nil }
                let normalized = firstStr.lowercased() + String(bridgeContent.dropFirst(firstStr.count))
                normalizedLines[index] = (hasBridgePrefix ? "Bridge " : "") + normalized
                continue
            }
            // Vanilla bridge: must be numeric IP:port with port in 1…65535
            guard firstStr.range(of: addressPattern, options: .regularExpression) != nil,
                  let colonRange = firstStr.lastIndex(of: ":"),
                  let port = UInt16(firstStr[firstStr.index(after: colonRange)...]),
                  port > 0 else { return nil }
            normalizedLines[index] = (hasBridgePrefix ? "Bridge " : "") + bridgeContent
        }
        return normalizedLines
    }

    private func pingBridges(_ raw: String) -> [String: Any] {
        guard let lines = parseBridgeLines(raw), !lines.isEmpty else {
            return ["ok": false, "error": "Add valid bridge lines before pinging them."]
        }
        let originalLines = raw.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let results: [[String: Any]] = zip(originalLines, lines).map { originalLine, line in
            let normalized = line.hasPrefix("Bridge ") ? String(line.dropFirst(7)) : line
            let parts = normalized.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 2 else {
                return ["line": originalLine, "latencyMs": NSNull()]
            }
            let knownTransports = ["obfs4", "webtunnel", "snowflake", "meek_lite"]
            // Vanilla bridges: "IP:port fingerprint" — first token is the address.
            // Named-transport bridges: "transport IP:port ..." — second token is the address.
            let endpoint = knownTransports.contains(String(parts[0]).lowercased())
                ? String(parts[1]) : String(parts[0])
            let pingEndpoint = bridgePingEndpoint(line: normalized, fallback: endpoint)
            var result: [String: Any] = ["line": originalLine]
            if let latency = tcpLatency(endpoint: pingEndpoint) { result["latencyMs"] = latency }
            else { result["latencyMs"] = NSNull() }
            if let country = countryCode(for: endpoint) { result["countryCode"] = country }
            return result
        }
        return ["ok": true, "results": results]
    }

    private func bridgeCountries(_ raw: String) -> [String: Any] {
        let originalLines = raw.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let parsed = parseBridgeLines(raw), !parsed.isEmpty else {
            return ["ok": false, "error": "Add valid bridge lines before looking up countries."]
        }
        let knownTransports = ["obfs4", "webtunnel", "snowflake", "meek_lite"]
        let results: [[String: Any]] = zip(originalLines, parsed).map { line, parsedLine in
            let normalizedLine = parsedLine.hasPrefix("Bridge ") ? String(parsedLine.dropFirst(7)) : parsedLine
            let parts = normalizedLine.split(whereSeparator: \.isWhitespace)
            var result: [String: Any] = ["line": line]
            let vanilla = parts.first.map { !knownTransports.contains(String($0).lowercased()) } ?? true
            let addressToken = vanilla ? parts.first : (parts.count >= 2 ? parts[1] : nil)
            if let token = addressToken, let country = countryCode(for: String(token)) {
                result["countryCode"] = country
            }
            return result
        }
        return ["ok": true, "results": results]
    }

    private func bridgePingEndpoint(line: String, fallback: String) -> String {
        let parts = line.split(whereSeparator: \.isWhitespace)
        guard let transport = parts.first?.lowercased(), transport == "webtunnel",
              let urlField = parts.dropFirst(2).first(where: { $0.lowercased().hasPrefix("url=") }),
              let components = URLComponents(string: String(urlField.dropFirst(4))),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty else { return fallback }
        let port = components.port ?? 443
        let bareHost = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        return bareHost.contains(":") ? "[\(bareHost)]:\(port)" : "\(bareHost):\(port)"
    }

    // Measures TCP reachability of the WebTunnel URL host or other bridge
    // endpoint. This is not a Tor handshake or a guarantee that the bridge works.
    private func tcpLatency(endpoint: String) -> Double? {
        let host: String
        let port: String
        if endpoint.hasPrefix("["), let close = endpoint.firstIndex(of: "]") {
            host = String(endpoint[endpoint.index(after: endpoint.startIndex)..<close])
            let after = endpoint.index(after: close)
            guard after < endpoint.endIndex, endpoint[after] == ":" else { return nil }
            port = String(endpoint[endpoint.index(after: after)...])
        } else {
            guard let colon = endpoint.lastIndex(of: ":") else { return nil }
            host = String(endpoint[..<colon])
            port = String(endpoint[endpoint.index(after: colon)...])
        }
        guard !host.isEmpty, let portNumber = UInt16(port), portNumber > 0 else { return nil }

        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        let startedAt = DispatchTime.now().uptimeNanoseconds
        var resolved: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, port, &hints, &resolved) == 0, let first = resolved else { return nil }
        defer { freeaddrinfo(first) }

        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let info = cursor {
            let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if fd >= 0 {
                let originalFlags = fcntl(fd, F_GETFL, 0)
                _ = fcntl(fd, F_SETFL, originalFlags | O_NONBLOCK)
                let connectResult = Darwin.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
                var connected = connectResult == 0
                if !connected && errno == EINPROGRESS {
                    var pollDescriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    let ready = poll(&pollDescriptor, 1, 1800)
                    if ready > 0 {
                        var socketError: Int32 = 0
                        var errorLength = socklen_t(MemoryLayout<Int32>.size)
                        connected = getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &errorLength) == 0 && socketError == 0
                    }
                }
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000
                _ = close(fd)
                if connected { return elapsed }
            }
            cursor = info.pointee.ai_next
        }
        return nil
    }

    private func parseBridgeTargets(from lines: [String], indexOffset: Int = 0, indices: [Int]? = nil) -> [BridgeTarget] {
        let knownTransports = ["obfs4", "webtunnel", "snowflake", "meek_lite"]
        return lines.enumerated().compactMap { offset, line in
            let parts = line.split(whereSeparator: \.isWhitespace)
            let start = parts.first == "Bridge" ? 1 : 0
            guard parts.count > start else { return nil }
            let first = String(parts[start]).lowercased()
            let vanilla = !knownTransports.contains(first)
            // Named-transport bridges require an address token after the transport name
            guard vanilla || parts.count >= start + 2 else { return nil }
            let transport = vanilla ? "none" : first
            let address = vanilla ? first : String(parts[start + 1]).lowercased()
            let fpRaw = vanilla ? (parts.count > start + 1 ? String(parts[start + 1]) : "") : (parts.count > start + 2 ? String(parts[start + 2]) : "")
            let fingerprintCandidate = fpRaw.lowercased()
            let fingerprint = fingerprintCandidate.range(of: #"^[0-9a-f]{40}$"#, options: .regularExpression) != nil
                ? fingerprintCandidate
                : nil
            return BridgeTarget(
                index: indices.flatMap { $0.count == lines.count ? $0[offset] : nil } ?? (offset + 1 + indexOffset),
                transport: transport,
                address: address,
                fingerprint: fingerprint
            )
        }
    }

    private func monitorControlPort(portFile: URL, cookieFile: URL, targets: [BridgeTarget], process: Process) {
        // Pre-load GeoIP caches here, single-threaded, before any concurrent lookup
        // workers are dispatched. After this point the caches are read-only.
        loadIPv4GeoIPDataIfNeeded()
        loadIPv6GeoIPDataIfNeeded()
        let sessionProcess = process
        guard isCurrentTorProcess(sessionProcess) else { return }
        var retryDelay: TimeInterval = 1
        while isCurrentTorProcess(sessionProcess) {
            setControlMonitor(sessionProcess, state: "connecting")
            let failure = runControlSession(portFile: portFile, cookieFile: cookieFile,
                                            targets: targets, sessionProcess: sessionProcess)
            guard isCurrentTorProcess(sessionProcess) else { break }
            setControlMonitor(sessionProcess, state: "retrying", error: failure)
            Thread.sleep(forTimeInterval: retryDelay)
            retryDelay = min(10, retryDelay * 2)
        }
        setControlMonitor(sessionProcess, state: "stopped")
    }

    private func isCurrentTorProcess(_ process: Process) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return tor === process
    }

    private func setControlMonitor(_ process: Process, state: String, error: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        guard tor === process else { return }
        controlMonitorState = state
        controlMonitorError = error
    }

    private func runControlSession(portFile: URL, cookieFile: URL, targets: [BridgeTarget],
                                   sessionProcess: Process) -> String {
        let deadline = Date().addingTimeInterval(20)
        var port: UInt16?
        var cookie: Data?
        while Date() < deadline {
            guard isCurrentTorProcess(sessionProcess) else { return "process_replaced" }
            if let text = try? String(contentsOf: portFile, encoding: .utf8),
               let lastPart = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":").last {
                port = UInt16(lastPart)
            }
            if let data = try? Data(contentsOf: cookieFile), data.count == 32 { cookie = data }
            if port != nil && cookie != nil { break }
            usleep(100_000)
        }
        guard let port, let cookie else { return "control_files_unavailable" }

        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return "control_socket_unavailable" }
        controlReadBufferLock.lock(); controlReadBuffers[descriptor] = Data(); controlReadBufferLock.unlock()
        defer { clearControlReadBuffer(descriptor); close(descriptor) }
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        _ = setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var socketAddress = sockaddr_in()
        socketAddress.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        socketAddress.sin_family = sa_family_t(AF_INET)
        socketAddress.sin_port = port.bigEndian
        socketAddress.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let connected = withUnsafePointer(to: &socketAddress) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return "control_socket_failed" }

        let cookieHex = cookie.map { String(format: "%02x", $0) }.joined()
        guard sendControlCommand("AUTHENTICATE \(cookieHex)", to: descriptor),
              readControlReply(from: descriptor)?.contains("250 OK") == true else {
            return "control_authentication_failed"
        }
        guard sendControlCommand("SETEVENTS EXTENDED STATUS_CLIENT ORCONN CIRC STREAM", to: descriptor),
              let initialEvents = readControlReply(from: descriptor), initialEvents.contains("250 OK") else {
            return "control_event_subscription_failed"
        }
        processControlEvents(initialEvents, targets: targets, sessionProcess: sessionProcess)
        if !targets.isEmpty {
            guard sendControlCommand("GETINFO orconn-status", to: descriptor),
                  let snapshot = readControlReply(from: descriptor) else {
                return "control_reply_incomplete"
            }
            if controlSnapshotRows(snapshot, key: "orconn-status") != nil {
                let (before, after) = controlSnapshotEventParts(snapshot, key: "orconn-status")
                processControlEvents(before, targets: targets, sessionProcess: sessionProcess)
                processORConnectionSnapshot(snapshot, targets: targets, sessionProcess: sessionProcess)
                processControlEvents(after, targets: targets, sessionProcess: sessionProcess)
            }
        }
        guard sendControlCommand("GETINFO stream-status", to: descriptor),
              let streamSnapshot = readControlReply(from: descriptor) else {
            return "control_reply_incomplete"
        }
        if controlSnapshotRows(streamSnapshot, key: "stream-status") != nil {
            let (before, after) = controlSnapshotEventParts(streamSnapshot, key: "stream-status")
            processControlEvents(before, targets: targets, sessionProcess: sessionProcess)
            processStreamSnapshot(streamSnapshot, sessionProcess: sessionProcess)
            processControlEvents(after, targets: targets, sessionProcess: sessionProcess)
        }
        guard refreshCircuitSnapshot(from: descriptor, targets: targets,
                                     sessionProcess: sessionProcess) else {
            return "circuit_snapshot_failed"
        }

        setControlMonitor(sessionProcess, state: "watching")
        var nextSnapshot = Date().addingTimeInterval(5)
        while isCurrentTorProcess(sessionProcess) {
            let (line, closed) = readControlLine(from: descriptor)
            if closed { return "control_socket_closed" }
            if let line {
                if processControlEvents(line + "\r\n", targets: targets,
                                        sessionProcess: sessionProcess) {
                    nextSnapshot = Date()
                }
                handleControlCircuitEvent(line, targets: targets, sessionProcess: sessionProcess)
                if maybeAutoRecover(for: sessionProcess) { return "process_replaced" }
            } else if maybeAutoRecover(for: sessionProcess) {
                return "process_replaced"
            }
            guard applyExitCountryIfNeeded(to: descriptor, process: sessionProcess, targets: targets) else {
                return "control_reply_incomplete"
            }
            if Date() >= nextSnapshot {
                guard refreshCircuitSnapshot(from: descriptor, targets: targets,
                                             sessionProcess: sessionProcess) else {
                    return "circuit_snapshot_failed"
                }
                nextSnapshot = Date().addingTimeInterval(5)
            }
        }
        return "process_replaced"
    }

    private func applyExitCountryIfNeeded(to descriptor: Int32, process: Process,
                                         targets: [BridgeTarget]) -> Bool {
        lock.lock()
        guard tor === process, state == "connected", !exitNodesApplied else { lock.unlock(); return true }
        let country = exitCountry.trimmingCharacters(in: .whitespaces)
        lock.unlock()
        guard country.count == 2, country.allSatisfy({ $0.isLetter }) else {
            lock.lock(); if tor === process { exitNodesApplied = true }; lock.unlock()
            return true
        }
        guard sendControlCommand("SETCONF ExitNodes={\(country.lowercased())}", to: descriptor),
              let setReply = readControlReply(from: descriptor) else { return false }
        guard setReply.contains("250 OK") else { return true }
        processControlEvents(setReply, targets: targets, sessionProcess: process)
        guard sendControlCommand("SIGNAL NEWNYM", to: descriptor),
              let newnymReply = readControlReply(from: descriptor) else { return false }
        guard newnymReply.contains("250 OK") else { return true }
        processControlEvents(newnymReply, targets: targets, sessionProcess: process)
        lock.lock(); if tor === process { exitNodesApplied = true }; lock.unlock()
        return true
    }

    private func refreshCircuitSnapshot(from descriptor: Int32, targets: [BridgeTarget],
                                        sessionProcess: Process) -> Bool {
        guard sendControlCommand("GETINFO circuit-status", to: descriptor),
              let snapshot = readControlReply(from: descriptor),
              controlSnapshotRows(snapshot, key: "circuit-status") != nil,
              snapshot.contains("250 OK") else { return false }
        let (before, after) = controlSnapshotEventParts(snapshot, key: "circuit-status")
        processControlEvents(before, targets: targets, sessionProcess: sessionProcess)
        let lookups = processCircuitSnapshot(snapshot, targets: targets, sessionProcess: sessionProcess)
        processControlEvents(after, targets: targets, sessionProcess: sessionProcess)
        for (circuitId, fingerprint) in lookups {
            scheduleExitRelayLookup(portFile: dataDirectory.appendingPathComponent("control-port"),
                                    cookieFile: dataDirectory.appendingPathComponent("control_auth_cookie"),
                                    fingerprint: fingerprint, circuitId: circuitId, process: sessionProcess)
        }
        lock.lock()
        if tor === sessionProcess {
            controlSnapshotCount += 1
            controlMonitorError = nil
        }
        lock.unlock()
        return true
    }

    private func handleControlCircuitEvent(_ event: String, targets: [BridgeTarget],
                                           sessionProcess: Process) {
        guard event.contains(" CIRC "), !event.contains("ONEHOP_TUNNEL"), !event.contains("IS_INTERNAL") else { return }
        let fields = event.split(whereSeparator: \.isWhitespace)
        guard fields.count >= 5, String(fields[3]) == "BUILT" else { return }
        let hops = String(fields[4]).components(separatedBy: ",")
        guard hops.count >= 3 else { return }
        let circuitId = String(fields[2])
        lock.lock()
        let isSelected = tor === sessionProcess && selectedExitCircuitId == circuitId
        lock.unlock()
        guard isSelected else { return }
        let fingerprint = hops[hops.count - 1].split(whereSeparator: { $0 == "~" || $0 == "=" }).first.map(String.init) ?? ""
        scheduleExitRelayLookup(portFile: dataDirectory.appendingPathComponent("control-port"),
                                cookieFile: dataDirectory.appendingPathComponent("control_auth_cookie"),
                                fingerprint: fingerprint, circuitId: circuitId, process: sessionProcess)
    }

    private func scheduleExitRelayLookup(portFile: URL, cookieFile: URL, fingerprint: String,
                                         circuitId: String, process: Process) {
        let lookupKey = "\(ObjectIdentifier(process)):\(circuitId)"
        lock.lock()
        guard tor === process,
              !exitRelayLookupsInProgress.contains(lookupKey),
              selectedExitCircuitId == circuitId,
              builtCircuits[circuitId] != nil,
              exitRelayIp.isEmpty || exitRelayCircuitId != circuitId else { lock.unlock(); return }
        exitRelayLookupsInProgress.insert(lookupKey)
        lock.unlock()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            defer {
                self.lock.lock(); self.exitRelayLookupsInProgress.remove(lookupKey); self.lock.unlock()
            }
            self.lookupExitRelayFresh(portFile: portFile, cookieFile: cookieFile,
                                      fingerprint: fingerprint, circuitId: circuitId, sessionProcess: process)
        }
    }

    private func sendControlCommand(_ command: String, to descriptor: Int32) -> Bool {
        let data = Data((command + "\r\n").utf8)
        var noSignal: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        return data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return false }
            return Darwin.write(descriptor, base, bytes.count) == bytes.count
        }
    }

    private func readControlReply(from descriptor: Int32) -> String? {
        var chunk = [UInt8](repeating: 0, count: 1024)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline && controlReadBuffer(descriptor).count < 1_048_576 {
            let buffered = controlReadBuffer(descriptor)
            if let end = controlReplyEnd(in: buffered) {
                let reply = Data(buffered.prefix(end))
                consumeControlReadBuffer(descriptor, count: end)
                return String(data: reply, encoding: .utf8)
            }
            let count = chunk.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                appendControlReadBuffer(Data(chunk.prefix(count)), descriptor: descriptor)
                if controlReadBuffer(descriptor).count >= 1_048_576 { return nil }
            } else if count == 0 {
                return nil
            } else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                return nil
            }
        }
        return nil
    }

    private func controlReplyEnd(in data: Data) -> Int? {
        let separator = Data([13, 10])
        var start = data.startIndex
        var responseCode: Data?
        var inDataBlock = false
        while let range = data.range(of: separator, options: [], in: start..<data.endIndex) {
            let line = data[start..<range.lowerBound]
            if responseCode == nil, line.count >= 4 {
                let code = Data(line.prefix(3))
                let marker = line[line.index(line.startIndex, offsetBy: 3)]
                if code.allSatisfy({ (48...57).contains($0) }), code != Data("650".utf8),
                   marker == 32 || marker == 43 || marker == 45 {
                    responseCode = code
                    if marker == 43 {
                        inDataBlock = true
                    } else if marker == 32 {
                        return data.distance(from: data.startIndex, to: range.upperBound)
                    }
                }
            } else if let responseCode {
                if inDataBlock {
                    if line == Data([46]) { inDataBlock = false }
                } else if line.starts(with: responseCode + Data([43])) {
                    inDataBlock = true
                } else if line.starts(with: responseCode + Data([32])) {
                    return data.distance(from: data.startIndex, to: range.upperBound)
                }
            }
            start = range.upperBound
        }
        return nil
    }

    private func controlSnapshotRows(_ text: String, key: String) -> [String]? {
        var found = false
        var inSnapshot = false
        var rows: [String] = []
        for line in text.components(separatedBy: "\r\n") {
            if line.hasPrefix("250+\(key)=") {
                found = true
                inSnapshot = true
                continue
            }
            if line.hasPrefix("250-\(key)=") {
                found = true
                let value = String(line.dropFirst("250-\(key)=".count))
                if !value.isEmpty { rows.append(contentsOf: value.replacingOccurrences(of: "\\n", with: "\n").components(separatedBy: "\n")) }
                continue
            }
            if inSnapshot && line == "." {
                inSnapshot = false
                continue
            }
            if inSnapshot && !line.hasPrefix("650 ") { rows.append(line) }
        }
        return found ? rows : nil
    }

    private func controlSnapshotEventParts(_ text: String, key: String) -> (before: String, after: String) {
        let lines = text.components(separatedBy: "\r\n")
        let start = lines.firstIndex(where: {
            $0.hasPrefix("250+\(key)=") || $0.hasPrefix("250-\(key)=")
        }) ?? lines.endIndex
        var end = start < lines.endIndex ? lines.index(after: start) : lines.endIndex
        if start < lines.endIndex, lines[start].hasPrefix("250+\(key)=") {
            var index = lines.index(after: start)
            while index < lines.endIndex {
                if lines[index] == "." {
                    end = lines.index(after: index)
                    break
                }
                index = lines.index(after: index)
            }
        }
        let before = lines[..<start].joined(separator: "\r\n")
        var afterLines = lines[(start < lines.endIndex ? lines.index(after: start) : start)..<end]
            .filter { $0.hasPrefix("650 ") }
        afterLines.append(contentsOf: lines[end...])
        return (before, afterLines.joined(separator: "\r\n"))
    }

    private func controlReadBuffer(_ descriptor: Int32) -> Data {
        controlReadBufferLock.lock(); defer { controlReadBufferLock.unlock() }
        return controlReadBuffers[descriptor] ?? Data()
    }

    private func appendControlReadBuffer(_ data: Data, descriptor: Int32) {
        controlReadBufferLock.lock(); defer { controlReadBufferLock.unlock() }
        controlReadBuffers[descriptor, default: Data()].append(data)
    }

    private func consumeControlReadBuffer(_ descriptor: Int32, count: Int) {
        controlReadBufferLock.lock(); defer { controlReadBufferLock.unlock() }
        guard var buffered = controlReadBuffers[descriptor], count <= buffered.count else { return }
        buffered.removeSubrange(..<count)
        if buffered.isEmpty { controlReadBuffers.removeValue(forKey: descriptor) }
        else { controlReadBuffers[descriptor] = buffered }
    }

    private func clearControlReadBuffer(_ descriptor: Int32) {
        controlReadBufferLock.lock(); controlReadBuffers.removeValue(forKey: descriptor); controlReadBufferLock.unlock()
    }

    private func readControlLine(from descriptor: Int32) -> (String?, Bool) {
        let separator = Data([13, 10])
        var chunk = [UInt8](repeating: 0, count: 8192)
        while true {
            let buffered = controlReadBuffer(descriptor)
            if let range = buffered.range(of: separator) {
                let lineData = Data(buffered[..<range.lowerBound])
                consumeControlReadBuffer(descriptor, count: buffered.distance(from: buffered.startIndex, to: range.upperBound))
                return (String(data: lineData, encoding: .utf8), false)
            }
            let count = chunk.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                appendControlReadBuffer(Data(chunk.prefix(count)), descriptor: descriptor)
                if controlReadBuffer(descriptor).count > 65_536 {
                    clearControlReadBuffer(descriptor)
                    return (nil, false)
                }
            } else if count == 0 {
                return (nil, true)
            } else if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                return (nil, false)
            } else {
                return (nil, true)
            }
        }
    }

    @discardableResult
    private func processControlEvents(_ text: String, targets: [BridgeTarget],
                                      sessionProcess: Process) -> Bool {
        var selectedStreamChanged = false
        for line in text.components(separatedBy: "\r\n") where line.hasPrefix("650 ") {
            let fields = line.split(whereSeparator: \.isWhitespace)
            if fields.count >= 6, fields[1] == "STREAM", fields[3] == "SUCCEEDED",
               let circuitId = Int(fields[4]), circuitId > 0 {
                selectedStreamChanged = selectExitCircuitFromStream(
                    status: String(fields[3]), circuitId: String(fields[4]),
                    target: String(fields[5]), sessionProcess: sessionProcess) || selectedStreamChanged
            }
            updateBridgeActivity(from: line, targets: targets, sessionProcess: sessionProcess)
        }
        return selectedStreamChanged
    }

    private func processStreamSnapshot(_ text: String, sessionProcess: Process) {
        var latestStream: (number: Int, circuitId: String, target: String)?
        for line in controlSnapshotRows(text, key: "stream-status") ?? [] {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 4 else { continue }
            guard let streamNumber = Int(fields[0]), streamNumber > 0,
                  fields[1] == "SUCCEEDED", let circuitNumber = Int(fields[2]), circuitNumber > 0 else { continue }
            let target = String(fields[3])
            let normalizedTarget = target.lowercased()
            guard !normalizedTarget.contains(".onion"), !normalizedTarget.contains("(tor_internal)") else { continue }
            if let currentLatest = latestStream, streamNumber > currentLatest.number {
                latestStream = (streamNumber, String(fields[2]), target)
            } else if latestStream == nil {
                latestStream = (streamNumber, String(fields[2]), target)
            }
        }
        if let latestStream {
            _ = selectExitCircuitFromStream(status: "SUCCEEDED", circuitId: latestStream.circuitId,
                                            target: latestStream.target, sessionProcess: sessionProcess)
        }
    }

    private func selectExitCircuitFromStream(status: String, circuitId: String, target: String,
                                             sessionProcess: Process) -> Bool {
        guard status == "SUCCEEDED", let id = Int(circuitId), id > 0 else { return false }
        let normalizedTarget = target.lowercased()
        guard !normalizedTarget.contains(".onion"), !normalizedTarget.contains("(tor_internal)") else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard tor === sessionProcess, selectedExitCircuitId != circuitId else { return false }
        selectedExitCircuitId = circuitId
        exitRelayIp = ""; exitRelayCountry = ""; exitRelayCircuitId = ""
        return true
    }

    private func processORConnectionSnapshot(_ text: String, targets: [BridgeTarget],
                                             sessionProcess: Process) {
        for line in controlSnapshotRows(text, key: "orconn-status") ?? [] {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 2 else { continue }
            updateBridgeActivity(from: "650 ORCONN \(fields[0]) \(fields[1])", targets: targets,
                                 sessionProcess: sessionProcess)
        }
    }

    private func processCircuitSnapshot(_ text: String, targets: [BridgeTarget],
                                        sessionProcess: Process) -> [(String, String)] {
        var built: [String: Int] = [:]
        var builtPaths: [String: String] = [:]
        var candidates: Set<String> = []
        var mappedIndices: [Int] = []
        var lookups: [(String, String)] = []
        for line in controlSnapshotRows(text, key: "circuit-status") ?? [] {
            guard !line.contains("ONEHOP_TUNNEL"), !line.contains("IS_INTERNAL") else { continue }
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 3 else { continue }
            let circuitId = String(fields[0])
            let status = String(fields[1])
            let path = String(fields[2])
            let hops = path.components(separatedBy: ",")
            if status == "BUILT" {
                let index = bridgeIndex(for: hops.first ?? "", targets: targets)
                built[circuitId] = index ?? 0
                if let index { mappedIndices.append(index) }
                builtPaths[circuitId] = path
            } else if status == "LAUNCHED" || status == "EXTENDED" {
                candidates.insert(circuitId)
            }
        }
        lock.lock()
        guard tor === sessionProcess else { lock.unlock(); return [] }
        let hadBuiltCircuits = !builtCircuits.isEmpty
        builtCircuits = built
        if built.isEmpty { recoveryStableSince = nil }
        exitRelayCandidates = candidates
        if !built.keys.contains(selectedExitCircuitId) && !candidates.contains(selectedExitCircuitId) {
            selectedExitCircuitId = ""
            exitRelayIp = ""; exitRelayCountry = ""; exitRelayCircuitId = ""
        }
        if let path = builtPaths[selectedExitCircuitId] {
            let hops = path.components(separatedBy: ",")
            if hops.count >= 3 {
                lookups.append((selectedExitCircuitId,
                                hops[hops.count - 1].split(whereSeparator: { $0 == "~" || $0 == "=" }).first.map(String.init) ?? ""))
            }
        }
        let selectedBridgeIndex = built[selectedExitCircuitId] ?? 0
        if selectedBridgeIndex > 0 {
            currentBridgeIndex = selectedBridgeIndex
            lastAttributableBridgeIndex = selectedBridgeIndex
            bridgeActivity = "connected"
            reconnectSince = nil
            if state == "connected" { recoveryAttemptSince = nil }
            if (!autoRecoveryTried.isEmpty || autoRecoveryUnattributedAttempts > 0) && recoveryStableSince == nil {
                recoveryStableSince = Date()
            }
        } else if !selectedExitCircuitId.isEmpty {
            currentBridgeIndex = nil
            bridgeActivity = "connected"
            reconnectSince = nil
            if (!autoRecoveryTried.isEmpty || autoRecoveryUnattributedAttempts > 0) && recoveryStableSince == nil {
                recoveryStableSince = Date()
            }
        } else if let firstMapped = mappedIndices.first {
            let activeBridgeIsMapped = currentBridgeIndex.map { mappedIndices.contains($0) } ?? false
            if !activeBridgeIsMapped {
                currentBridgeIndex = firstMapped
            }
            lastAttributableBridgeIndex = currentBridgeIndex
            bridgeActivity = "connected"
            reconnectSince = nil
            if state == "connected" { recoveryAttemptSince = nil }
            if (!autoRecoveryTried.isEmpty || autoRecoveryUnattributedAttempts > 0) && recoveryStableSince == nil {
                recoveryStableSince = Date()
            }
        } else if !built.isEmpty {
            currentBridgeIndex = nil
            bridgeActivity = "connected"
            reconnectSince = nil
            if (!autoRecoveryTried.isEmpty || autoRecoveryUnattributedAttempts > 0) && recoveryStableSince == nil {
                recoveryStableSince = Date()
            }
        } else if hadBuiltCircuits || state == "connected" {
            currentBridgeIndex = nil
            bridgeActivity = "trying"
            if reconnectSince == nil { reconnectSince = Date() }
        }
        if !builtCircuits.keys.contains(exitRelayCircuitId) || exitRelayCircuitId != selectedExitCircuitId {
            exitRelayIp = ""; exitRelayCountry = ""; exitRelayCircuitId = ""
        }
        lock.unlock()
        return lookups
    }

    private func updateCircuitActivity(id: String, status: String, path: String,
                                       targets: [BridgeTarget], sessionProcess: Process) {
        if status == "EXTENDED", path.split(separator: ",").count >= 3 {
            lock.lock()
            if tor === sessionProcess { exitRelayCandidates.insert(id) }
            lock.unlock()
        } else if status == "BUILT" {
            let firstHop = String(path.split(separator: ",", maxSplits: 1).first ?? "")
            let index = bridgeIndex(for: firstHop, targets: targets)
            lock.lock()
            guard tor === sessionProcess else { lock.unlock(); return }
            // A built circuit proves the tunnel works even when a bridge line
            // omitted its fingerprint and cannot be mapped back to a list row.
            builtCircuits[id] = index ?? 0
            exitRelayCandidates.remove(id)
            if let index {
                currentBridgeIndex = index
                lastAttributableBridgeIndex = index
            }
            bridgeActivity = "connected"
            reconnectSince = nil
            // Guard: a CIRC BUILT event can arrive (via the control port) while
            // state is still "starting" (bootstrap < 100%, from stdout). Clearing
            // recoveryAttemptSince here would blind the watchdog — if bootstrap
            // then stalls with no further log output, maybeAutoRecover would never
            // fire because recoveryAttemptSince is nil and state != "connected".
            if state == "connected" { recoveryAttemptSince = nil }
            if (!autoRecoveryTried.isEmpty || autoRecoveryUnattributedAttempts > 0) && recoveryStableSince == nil {
                recoveryStableSince = Date()
            }
            lock.unlock()
        } else if ["CLOSED", "FAILED", "DESTROYED"].contains(status) {
            lock.lock()
            guard tor === sessionProcess else { lock.unlock(); return }
            builtCircuits.removeValue(forKey: id)
            if builtCircuits.isEmpty { recoveryStableSince = nil }
            exitRelayCandidates.remove(id)
            if id == selectedExitCircuitId || id == exitRelayCircuitId {
                exitRelayIp = ""; exitRelayCountry = ""; exitRelayCircuitId = ""
            }
            if id == selectedExitCircuitId { selectedExitCircuitId = "" }
            lock.unlock()
        }
    }

    private func lookupExitRelayFresh(portFile: URL, cookieFile: URL, fingerprint: String, circuitId: String, sessionProcess: Process?) {
        let fp = fingerprint.trimmingCharacters(in: CharacterSet(charactersIn: "$")).uppercased()
        let hexChars = CharacterSet(charactersIn: "0123456789ABCDEF")
        guard fp.count == 40, fp.unicodeScalars.allSatisfy({ hexChars.contains($0) }) else { return }
        var resolvedIp: String?
        var torCountry: String?
        for attempt in 0..<4 {
            lock.lock()
            let circuitIsCurrent = tor === sessionProcess && selectedExitCircuitId == circuitId && builtCircuits[circuitId] != nil
            lock.unlock()
            guard circuitIsCurrent else { return }

            let lookup = queryExitRelay(portFile: portFile, cookieFile: cookieFile, fingerprint: fp)
            if let lookup {
                resolvedIp = lookup.ip
                torCountry = lookup.country
                break
            }
            if attempt < 3 { Thread.sleep(forTimeInterval: 0.5 * pow(2.0, Double(attempt))) }
        }
        guard let resolvedIp else { return }
        let country = torCountry ?? countryCode(for: resolvedIp) ?? ""
        lock.lock()
        guard tor === sessionProcess, selectedExitCircuitId == circuitId, builtCircuits[circuitId] != nil else { lock.unlock(); return }
        exitRelayIp = resolvedIp; exitRelayCountry = country; exitRelayCircuitId = circuitId
        lock.unlock()
    }

    private func queryExitRelay(portFile: URL, cookieFile: URL, fingerprint: String) -> (ip: String, country: String?)? {
        guard let portString = try? String(contentsOf: portFile, encoding: .utf8),
              let port = Int(portString.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: ":").last ?? ""),
              let cookie = try? Data(contentsOf: cookieFile), cookie.count == 32 else { return nil }
        let cookieHex = cookie.map { String(format: "%02x", $0) }.joined()
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        defer { clearControlReadBuffer(descriptor); close(descriptor) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard connected == 0 else { return nil }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        guard sendControlCommand("AUTHENTICATE \(cookieHex)", to: descriptor),
              readControlReply(from: descriptor)?.contains("250 OK") == true,
              sendControlCommand("GETINFO ns/id/\(fingerprint)", to: descriptor),
              let reply = readControlReply(from: descriptor) else { return nil }
        for line in reply.components(separatedBy: "\r\n") {
            guard line.hasPrefix("r ") else { continue }
            // r <name> <b64id> <b64digest> <date> <time> <ip> <orport>
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 7 else { return nil }
            let candidate = String(parts[6])
            var addr4 = in_addr(); var addr6 = in6_addr()
            guard inet_pton(AF_INET, candidate, &addr4) == 1 || inet_pton(AF_INET6, candidate, &addr6) == 1 else { return nil }
            var country: String?
            if sendControlCommand("GETINFO ip-to-country/\(candidate)", to: descriptor),
               let countryReply = readControlReply(from: descriptor) {
                let key = "250-ip-to-country/\(candidate)="
                for countryLine in countryReply.components(separatedBy: "\r\n") where countryLine.hasPrefix(key) {
                    let value = countryLine.dropFirst(key.count).trimmingCharacters(in: CharacterSet(charactersIn: "\" \t\r\n"))
                    let normalizedCountry = value.uppercased()
                    let countryBytes = Array(normalizedCountry.utf8)
                    if countryBytes.count == 2, countryBytes.allSatisfy({ (65...90).contains($0) }) {
                        country = normalizedCountry
                    }
                    break
                }
            }
            return (candidate, country)
        }
        return nil
    }

    private func updateBridgeActivity(from event: String, targets: [BridgeTarget], sessionProcess: Process) {
        var reportedTarget: String?
        var activity: String?
        let fields = event.split(whereSeparator: \.isWhitespace)
        if event.contains(" CIRC "), fields.count >= 5 {
            if event.contains("ONEHOP_TUNNEL") || event.contains("IS_INTERNAL") { return }
            updateCircuitActivity(id: String(fields[2]), status: String(fields[3]), path: String(fields[4]),
                                  targets: targets, sessionProcess: sessionProcess)
            return
        }
        if event.contains(" STATUS_CLIENT "), event.contains(" BOOTSTRAP ") {
            reportedTarget = controlField("HOSTADDR", in: event) ?? controlField("HOST", in: event)
            if reportedTarget != nil { activity = "trying" }
        } else if event.contains(" ORCONN ") {
            guard fields.count >= 4 else { return }
            reportedTarget = String(fields[2])
            switch fields[3] {
            case "LAUNCHED": activity = "trying"
            case "CONNECTED": activity = "connected"
            case "FAILED": activity = "failed"
            case "CLOSED": activity = "closed"
            default: return
            }
        }
        guard let reportedTarget, let activity,
              let index = bridgeIndex(for: reportedTarget, targets: targets) else { return }
        lock.lock()
        guard tor === sessionProcess else { lock.unlock(); return }
        // Preserve the working route while Tor opens or closes parallel OR connections.
        if !builtCircuits.isEmpty, ["trying", "failed", "closed"].contains(activity) {
            lock.unlock()
            return
        }
        if (activity == "failed" || activity == "closed"),
           let currentBridgeIndex, currentBridgeIndex != index {
            lock.unlock()
            return
        }
        currentBridgeIndex = index
        lastAttributableBridgeIndex = index
        bridgeActivity = activity
        if ["trying", "failed", "closed"].contains(activity) {
            if reconnectSince == nil { reconnectSince = Date() }
        } else if activity == "connected" {
            reconnectSince = nil
        }
        lock.unlock()
    }

    private func maybeAutoRecover(for sessionProcess: Process) -> Bool {
        lock.lock()
        guard tor === sessionProcess, !stopping, recoveryClaimedProcess !== sessionProcess else {
            lock.unlock()
            return false
        }
        if !builtCircuits.isEmpty && state != "starting" {
            if let recoveryStableSince, Date().timeIntervalSince(recoveryStableSince) >= 60 {
                autoRecoveryTried.removeAll()
                autoRecoveryUnattributedAttempts = 0
                self.recoveryStableSince = nil
                autoRecoveryInProgress = false
            }
            lock.unlock()
            return false
        }
        let attemptTimeout = autoRecoveryTried.isEmpty
            ? initialBridgeNoProgressTimeout
            : bridgeRecoveryNoProgressTimeout
        let recoveryAttemptDue = autoRecoveryInProgress
            && ["starting", "connected", "failed"].contains(state)
            && (state == "failed" || (recoveryAttemptSince.map { Date().timeIntervalSince($0) >= attemptTimeout } ?? false))
        let outageDue = state == "connected"
            && ["trying", "failed", "closed"].contains(bridgeActivity ?? "")
            && (reconnectSince.map { Date().timeIntervalSince($0) >= 15 } ?? false)
        guard !autoRecoveryBridges.isEmpty, recoveryAttemptDue || outageDue else {
            lock.unlock()
            return false
        }
        let count = autoRecoveryBridges.count
        var attributableIndex = currentBridgeIndex
        if !autoRecoveryIndices.contains(attributableIndex ?? -1) {
            attributableIndex = lastAttributableBridgeIndex
        }
        var failedBridgeIdentity: [String: Any]?
        let current = autoRecoveryIndices.firstIndex(of: attributableIndex ?? -1) ?? -1
        var tried = autoRecoveryTried
        if current >= 0 {
            tried.insert(current)
            autoRecoveryUnattributedAttempts = 0
        } else {
            autoRecoveryUnattributedAttempts += 1
        }
        let orderedPositions = (1...count).map { (current + $0) % count }
        let remainingPositions = orderedPositions.filter { !tried.contains($0) }
        let unknownAttemptsExhausted = current < 0
            && autoRecoveryUnattributedAttempts > maxUnattributedRecoveryAttempts
        let exhausted = remainingPositions.isEmpty || unknownAttemptsExhausted
        if exhausted, let attributableIndex,
           let target = bridgeTargets.first(where: { $0.index == attributableIndex }) {
            failedBridgeIdentity = [
                "currentBridgeIndex": target.index,
                "bridgeTransport": target.transport,
                "bridgeAddress": target.address
            ]
            if let fingerprint = target.fingerprint {
                failedBridgeIdentity?["bridgeFingerprint"] = fingerprint
            }
        }
        if exhausted {
            bridgeActivity = "failed"
            self.reconnectSince = nil
            autoRecoveryInProgress = false
            message = "Saved bridges could not restore the connection."
        } else {
            message = "Starting Tor…"
            self.reconnectSince = nil
            recoveryAttemptSince = nil
        }
        let bridges = autoRecoveryBridges
        let indices = autoRecoveryIndices
        let bridgesToTry = remainingPositions.map { bridges[$0] }
        let indicesToTry = remainingPositions.map { indices[$0] }
        recoveryClaimedProcess = sessionProcess
        lock.unlock()
        defer {
            lock.lock()
            if recoveryClaimedProcess === sessionProcess {
                recoveryClaimedProcess = nil
            }
            lock.unlock()
        }

        if exhausted {
            stop(preserveAutoRecovery: true)
            lock.lock()
            state = "failed"
            message = "Saved bridges could not restore the connection. Try connecting again."
            lastError = message
            finalFailureBridgeIdentity = failedBridgeIdentity
            lock.unlock()
            return true
        }

        stop(preserveAutoRecovery: true)
        let result = start(mode: "manual", bridges: bridgesToTry.joined(separator: "\n"), selectedBridgeIndex: nil,
                           bridgeIndices: indicesToTry,
                           recoveryBridges: bridges, recoveryIndices: indices, recoveryTried: tried,
                           exitCountry: exitCountry)
        if (result["ok"] as? Bool) != true {
            lock.lock()
            state = "failed"
            message = result["error"] as? String ?? "Automatic bridge recovery failed."
            lastError = message
            lock.unlock()
        }
        return true
    }

    private func autoRecoveryWatchdog(process: Process, generation: Int) {
        while true {
            Thread.sleep(forTimeInterval: 1)
            lock.lock()
            let isCurrent = recoveryGeneration == generation && tor === process
            lock.unlock()
            if !isCurrent { return }
            if maybeAutoRecover(for: process) { return }
        }
    }

    private func controlField(_ key: String, in event: String) -> String? {
        guard let range = event.range(of: "\(key)=\"") else { return nil }
        let rest = event[range.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<end])
    }

    private func bridgeIndex(for reportedTarget: String, targets: [BridgeTarget]) -> Int? {
        let target = reportedTarget.lowercased()
        let targetFingerprint = target
            .split(maxSplits: 1, whereSeparator: { $0 == "~" || $0 == "=" }).first.map(String.init)?
            .trimmingCharacters(in: CharacterSet(charactersIn: "$"))
        for bridge in targets {
            if let fingerprint = bridge.fingerprint, targetFingerprint == fingerprint { return bridge.index }
            if target == bridge.address || target.trimmingCharacters(in: CharacterSet(charactersIn: "[]")) == bridge.address {
                return bridge.index
            }
        }
        return nil
    }

    private func stop(preserveAutoRecovery: Bool = false) {
        lock.lock()
        let process = tor
        stopping = true
        if !preserveAutoRecovery { recoveryGeneration += 1 }
        lock.unlock()
        lock.lock()
        let savedRecoveryBridges = preserveAutoRecovery ? autoRecoveryBridges : []
        let savedRecoveryIndices = preserveAutoRecovery ? autoRecoveryIndices : []
        let savedRecoveryTried = preserveAutoRecovery ? autoRecoveryTried : []
        let savedUnattributedAttempts = preserveAutoRecovery ? autoRecoveryUnattributedAttempts : 0
        let savedRecoveryInProgress = preserveAutoRecovery ? autoRecoveryInProgress : false
        let savedRecoveryAttemptSince = preserveAutoRecovery ? recoveryAttemptSince : nil
        let savedRecoveryStableSince: Date? = nil
        lock.unlock()
        if let process, process.isRunning { process.terminate(); process.waitUntilExit() }
        lock.lock(); tor = nil; state = "disconnected"; message = "Tor stopped."; lastError = nil; bridgeTargets = []; currentBridgeIndex = nil; lastAttributableBridgeIndex = nil; finalFailureBridgeIdentity = nil; bridgeActivity = nil; builtCircuits = [:]; exitRelayCandidates = []; exitRelayLookupsInProgress = []; controlMonitorState = "stopped"; controlMonitorError = nil; controlSnapshotCount = 0; exitNodesApplied = false; exitRelayIp = ""; exitRelayCountry = ""; exitRelayCircuitId = ""; selectedExitCircuitId = ""; reconnectSince = nil; autoRecoveryBridges = savedRecoveryBridges; autoRecoveryIndices = savedRecoveryIndices; autoRecoveryTried = savedRecoveryTried; autoRecoveryUnattributedAttempts = savedUnattributedAttempts; autoRecoveryInProgress = savedRecoveryInProgress; recoveryAttemptSince = savedRecoveryAttemptSince; recoveryStableSince = savedRecoveryStableSince; connectedAt = nil; stopping = false; lock.unlock()
    }

    private func executable(named name: String) -> URL? {
        guard let enumerator = FileManager.default.enumerator(at: bundleDirectory, includingPropertiesForKeys: [.isExecutableKey]) else { return nil }
        for case let url as URL in enumerator where url.lastPathComponent == name {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isExecutableKey]),
                  values.isRegularFile == true,
                  values.isExecutable == true else { continue }
            return url
        }
        return nil
    }

    private func safeDiagnostics(from output: String) -> [String] {
        let issueWords = ["[warn]", "[err]", "error", "failed", "unable", "cannot", "could not", "invalid", "fatal", "denied", "already in use", "not loaded", "not found", "not permitted", "unsupported", "killed", "couldn't", "can't"]
        let redactions: [(String, String)] = [
            (#"\b(?:\d{1,3}\.){3}\d{1,3}(?::\d+)?\b"#, "[address]"),
            (#"\[[0-9A-Fa-f:]+\](?::\d+)?"#, "[address]"),
            (#"\b(?:[0-9A-Fa-f]{1,4}:){2,}[0-9A-Fa-f:]{1,}\b"#, "[address]"),
            (#"\b[A-Fa-f0-9]{40}\b"#, "[fingerprint]"),
            (#"(?i)\b(cert|fingerprint|url|front|ice|utls-imitate)=\S+"#, "$1=[redacted]")
        ]
        return output.components(separatedBy: .newlines).compactMap { rawLine in
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = line.lowercased()
            guard !line.isEmpty, issueWords.contains(where: { lower.contains($0) }) else { return nil }
            var redacted = line
            for (pattern, replacement) in redactions {
                guard let expression = try? NSRegularExpression(pattern: pattern) else { continue }
                let range = NSRange(redacted.startIndex..<redacted.endIndex, in: redacted)
                redacted = expression.stringByReplacingMatches(in: redacted, range: range, withTemplate: replacement)
            }
            return String(redacted.prefix(240))
        }
    }

    private func bootstrapProgress(from output: String) -> Int? {
        guard let expression = try? NSRegularExpression(pattern: #"Bootstrapped\s+(\d{1,3})%\s+\([^)]*\):"#) else { return nil }
        let range = NSRange(output.startIndex..<output.endIndex, in: output)
        guard let match = expression.firstMatch(in: output, range: range),
              let valueRange = Range(match.range(at: 1), in: output) else { return nil }
        return Int(output[valueRange])
    }
}

func readExact(_ count: Int) -> Data? {
    var data = Data()
    while data.count < count {
        let chunk = FileHandle.standardInput.readData(ofLength: count - data.count)
        if chunk.isEmpty { return nil }
        data.append(chunk)
    }
    return data
}

func writeMessage(_ object: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
    var length = UInt32(data.count).littleEndian
    let prefix = Data(bytes: &length, count: 4)
    nativeOutputLock.lock()
    defer { nativeOutputLock.unlock() }
    FileHandle.standardOutput.write(prefix + data)
}

private func runPingWorker(_ request: [String: Any]) -> [String: Any] {
    let failure: [String: Any] = ["id": request["id"] ?? 0, "ok": false, "error": pingWorkerError]
    guard let requestData = try? JSONSerialization.data(withJSONObject: request) else { return failure }
    let outputURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("tor-connect-ping-\(UUID().uuidString).json")
    guard FileManager.default.createFile(atPath: outputURL.path, contents: nil, attributes: [.posixPermissions: 0o600]),
          let outputFile = try? FileHandle(forWritingTo: outputURL) else { return failure }
    let process = Process()
    defer {
        try? outputFile.close()
        try? FileManager.default.removeItem(at: outputURL)
        pingProcessLock.lock()
        if activePingProcess === process {
            activePingProcess = nil
        }
        pingProcessLock.unlock()
    }

    process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
    process.arguments = ["--internal-ping-worker"]
    let inputPipe = Pipe()
    process.standardInput = inputPipe
    process.standardOutput = outputFile
    process.standardError = FileHandle.nullDevice

    do {
        try process.run()
        pingProcessLock.lock()
        let stopping = pingHostStopping
        if !stopping {
            activePingProcess = process
        }
        pingProcessLock.unlock()
        if stopping {
            _ = Darwin.kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
            return failure
        }
        try inputPipe.fileHandleForWriting.write(contentsOf: requestData)
        try inputPipe.fileHandleForWriting.close()
    } catch {
        if process.isRunning {
            _ = Darwin.kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
        }
        return failure
    }

    let deadline = ProcessInfo.processInfo.systemUptime + maxPingWorkerTimeout
    while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
        Thread.sleep(forTimeInterval: 0.02)
    }
    guard !process.isRunning else {
        _ = Darwin.kill(process.processIdentifier, SIGKILL)
        process.waitUntilExit()
        return failure
    }
    process.waitUntilExit()
    guard process.terminationStatus == 0,
          let data = try? Data(contentsOf: outputURL),
          let response = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return failure }
    return response
}

private func dispatchPingWorker(_ request: [String: Any]) {
    pingRequestLock.lock()
    guard !pingRequestInProgress else {
        pingRequestLock.unlock()
        var response: [String: Any] = ["ok": false, "error": pingWorkerError]
        response["id"] = request["id"]
        writeMessage(response)
        return
    }
    pingRequestInProgress = true
    pingRequestLock.unlock()

    pingWorkerQueue.async {
        var response = runPingWorker(request)
        response["id"] = request["id"]
        pingRequestLock.lock()
        pingRequestInProgress = false
        pingRequestLock.unlock()
        writeMessage(response)
    }
}

private func stopActivePingWorker() {
    pingProcessLock.lock()
    pingHostStopping = true
    let process = activePingProcess
    pingProcessLock.unlock()
    if let process, process.isRunning {
        _ = Darwin.kill(process.processIdentifier, SIGKILL)
    }
}

let firefoxAddonID = "{92FAAAD1-58C8-461B-8447-0A43AE6CF002}"
let callerArguments = Array(CommandLine.arguments.dropFirst())
let isFirefoxCaller = callerArguments.contains(firefoxAddonID)
let isChromeCaller = callerArguments.contains { argument in
    guard argument.hasPrefix("chrome-extension://"),
          let callerOrigin = URL(string: argument),
          let expectedExtensionID = try? String(contentsOf: extensionIDURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
    return callerOrigin.scheme == "chrome-extension"
        && callerOrigin.host == expectedExtensionID
        && (callerOrigin.path.isEmpty || callerOrigin.path == "/")
}
if callerArguments.contains("--internal-ping-worker") {
    let data = FileHandle.standardInput.readDataToEndOfFile()
    guard let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          request["command"] as? String == "ping" else { exit(2) }
    let response = Helper().handle(request)
    if let output = try? JSONSerialization.data(withJSONObject: response) {
        FileHandle.standardOutput.write(output)
        exit(0)
    }
    exit(2)
}
guard isChromeCaller || isFirefoxCaller else { exit(2) }
let helper = Helper()
while let prefix = readExact(4) {
    let length = prefix.withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
    guard length > 0, length <= 1_048_576, let data = readExact(Int(length)),
          let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { break }
    if request["command"] as? String == "ping" {
        dispatchPingWorker(request)
    } else {
        writeMessage(helper.handle(request))
    }
}
stopActivePingWorker()
_ = helper.handle(["id": 0, "command": "stop"])
