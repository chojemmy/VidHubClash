import Cocoa
import Foundation

private let appTitle = "VidHub Clash"
private let appLogPath = "/tmp/VidHubClash.log"
private let maxSpeedSamples = 90

struct AppConfig: Codable, Equatable {
    var domains: [String]
    var targetHost: String
    var targetPort: UInt16
    var relayListenPort: UInt16
    var proxyHost: String
    var proxyPort: UInt16
    var clashSocketPath: String
    var matchKeywords: [String]

    static let defaults = AppConfig(
        domains: ["okemby.org", "link01.okemby.org"],
        targetHost: "link01.okemby.org",
        targetPort: 8443,
        relayListenPort: 8443,
        proxyHost: "127.0.0.1",
        proxyPort: 7890,
        clashSocketPath: "/var/run/clash-verge-service/users/501/verge-mihomo.sock",
        matchKeywords: ["okemby", "emby"]
    )

    static func load() -> AppConfig {
        guard let data = UserDefaults.standard.data(forKey: "AppConfig"),
              let config = try? JSONDecoder().decode(AppConfig.self, from: data) else {
            return .defaults
        }
        return config.normalized()
    }

    func save() {
        if let data = try? JSONEncoder().encode(normalized()) {
            UserDefaults.standard.set(data, forKey: "AppConfig")
        }
    }

    func normalized() -> AppConfig {
        AppConfig(
            domains: domains.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty },
            targetHost: targetHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            targetPort: max(1, targetPort),
            relayListenPort: max(1, relayListenPort),
            proxyHost: proxyHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "127.0.0.1" : proxyHost.trimmingCharacters(in: .whitespacesAndNewlines),
            proxyPort: max(1, proxyPort),
            clashSocketPath: clashSocketPath.trimmingCharacters(in: .whitespacesAndNewlines),
            matchKeywords: matchKeywords.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty }
        )
    }

    var domainsText: String { domains.joined(separator: "\n") }
    var keywordsText: String { matchKeywords.joined(separator: "\n") }
}

struct ClashConnections: Decodable {
    let uploadTotal: Int64?
    let downloadTotal: Int64?
    let connections: [ClashConnection]
}

struct ClashConnection: Decodable {
    let id: String
    let metadata: ClashMetadata
    let upload: Int64
    let download: Int64
    let chains: [String]?
    let rule: String?
    let rulePayload: String?
}

struct ClashMetadata: Decodable {
    let host: String?
    let destinationIP: String?
    let remoteDestination: String?
    let destinationPort: String?
    let inboundPort: String?
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow!
    private var statusDot = StatusDotView()
    private var statusBadge = NSTextField(labelWithString: "Starting")
    private var statusLabel = NSTextField(labelWithString: "Starting...")
    private var routeLabel = NSTextField(labelWithString: "-")
    private var targetLabel = NSTextField(labelWithString: "-")
    private var connectionLabel = NSTextField(labelWithString: "-")
    private var trafficLabel = NSTextField(labelWithString: "-")
    private var speedLabel = NSTextField(labelWithString: "-")
    private var downloadSpeedLabel = NSTextField(labelWithString: "0 KiB/s")
    private var uploadSpeedLabel = NSTextField(labelWithString: "0 KiB/s")
    private var updatedLabel = NSTextField(labelWithString: "-")
    private var waveView = SpeedWaveView()
    private var logView = NSTextView()
    private var timer: Timer?
    private var relay: RelayServer?
    private var relayUpload: Int64 = 0
    private var relayDownload: Int64 = 0
    private var relayConnections: Int = 0
    private var lastUpload: Int64 = 0
    private var lastDownload: Int64 = 0
    private var lastSampleAt = Date()
    private var speedSamples: [Double] = []
    private var config = AppConfig.load()
    private var settingsWindow: NSWindow?
    private var settingsController: SettingsController?
    private var installed = false
    private var isStopping = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildWindow()
        window.makeKeyAndOrderFront(nil)
        startRelayAndInstall()
    }

    private func startRelayAndInstall() {
        relay?.stop()
        relay = nil
        installed = false
        relayUpload = 0
        relayDownload = 0
        relayConnections = 0
        lastUpload = 0
        lastDownload = 0
        lastSampleAt = Date()
        speedSamples.removeAll()
        waveView.samples = []
        config = config.normalized()
        targetLabel.stringValue = "\(config.targetHost):\(config.targetPort) via \(config.proxyHost):\(config.proxyPort)"

        do {
            relay = try RelayServer(
                listenPort: config.relayListenPort,
                proxyHost: config.proxyHost,
                proxyPort: config.proxyPort,
                targetHost: config.targetHost,
                targetPort: config.targetPort,
                onStats: { [weak self] uploadDelta, downloadDelta, connectionsDelta in
                    DispatchQueue.main.async {
                        self?.relayUpload += uploadDelta
                        self?.relayDownload += downloadDelta
                        self?.relayConnections += connectionsDelta
                    }
                },
                onLog: { [weak self] text in
                    DispatchQueue.main.async {
                        self?.appendLog(text)
                    }
                }
            )
            appendLog("Relay listening on 0.0.0.0:\(config.relayListenPort).")
        } catch {
            setStatus("Relay failed", state: .stopped)
            appendLog("Relay failed: \(error.localizedDescription)")
            startPolling()
            return
        }

        appendLog("Installing aliases for \(config.domains.joined(separator: ", "))...")
        runPrivilegedScript("install") { [weak self] ok, output in
            guard let self else { return }
            DispatchQueue.main.async {
                self.installed = ok
                self.setStatus(ok ? "Running" : "Install failed", state: ok ? .running : .warning)
                self.appendLog(output.isEmpty ? (ok ? "Installed." : "Install failed.") : output)
                self.startPolling()
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isStopping {
            return .terminateNow
        }

        isStopping = true
        statusLabel.stringValue = "Stopping..."
        appendLog("Removing local okemby aliases...")
        runPrivilegedScript("uninstall") { _, output in
            DispatchQueue.main.async {
                self.relay?.stop()
                self.appendLog(output.isEmpty ? "Stopped." : output)
                NSApplication.shared.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }

    func windowWillClose(_ notification: Notification) {
        NSApplication.shared.terminate(nil)
    }

    private func buildWindow() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 560),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = appTitle
        window.center()
        window.delegate = self

        let content = NSView()
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        window.contentView = content

        let title = NSTextField(labelWithString: "VidHub Clash")
        title.font = .systemFont(ofSize: 26, weight: .bold)
        title.translatesAutoresizingMaskIntoConstraints = false

        let subtitle = NSTextField(labelWithString: "Transparent redirect for media apps through Clash")
        subtitle.textColor = .secondaryLabelColor
        subtitle.font = .systemFont(ofSize: 13, weight: .medium)
        subtitle.translatesAutoresizingMaskIntoConstraints = false

        statusBadge.font = .systemFont(ofSize: 13, weight: .semibold)
        statusBadge.textColor = .controlAccentColor
        statusBadge.translatesAutoresizingMaskIntoConstraints = false

        let badgeStack = NSStackView(views: [statusDot, statusBadge])
        badgeStack.orientation = .horizontal
        badgeStack.spacing = 8
        badgeStack.alignment = .centerY
        badgeStack.translatesAutoresizingMaskIntoConstraints = false

        let header = NSStackView(views: [title, subtitle])
        header.orientation = .vertical
        header.spacing = 4
        header.alignment = .leading
        header.translatesAutoresizingMaskIntoConstraints = false

        let headerRow = NSStackView(views: [header, badgeStack])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.distribution = .gravityAreas
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        let speedTitle = NSTextField(labelWithString: "Download")
        speedTitle.font = .systemFont(ofSize: 12, weight: .semibold)
        speedTitle.textColor = .secondaryLabelColor
        speedTitle.translatesAutoresizingMaskIntoConstraints = false

        downloadSpeedLabel.font = .monospacedDigitSystemFont(ofSize: 34, weight: .bold)
        downloadSpeedLabel.textColor = .labelColor
        downloadSpeedLabel.translatesAutoresizingMaskIntoConstraints = false

        let uploadTitle = NSTextField(labelWithString: "Upload")
        uploadTitle.font = .systemFont(ofSize: 12, weight: .semibold)
        uploadTitle.textColor = .secondaryLabelColor
        uploadTitle.translatesAutoresizingMaskIntoConstraints = false

        uploadSpeedLabel.font = .monospacedDigitSystemFont(ofSize: 17, weight: .semibold)
        uploadSpeedLabel.textColor = .secondaryLabelColor
        uploadSpeedLabel.translatesAutoresizingMaskIntoConstraints = false

        let speedBox = panelView()
        let speedStack = NSStackView(views: [speedTitle, downloadSpeedLabel, uploadTitle, uploadSpeedLabel])
        speedStack.orientation = .vertical
        speedStack.spacing = 6
        speedStack.alignment = .leading
        speedStack.translatesAutoresizingMaskIntoConstraints = false
        speedBox.addSubview(speedStack)

        let waveBox = panelView()
        waveView.translatesAutoresizingMaskIntoConstraints = false
        waveBox.addSubview(waveView)

        let topPanels = NSStackView(views: [speedBox, waveBox])
        topPanels.orientation = .horizontal
        topPanels.spacing = 14
        topPanels.distribution = .fill
        topPanels.translatesAutoresizingMaskIntoConstraints = false

        let grid = NSGridView(views: [
            [label("Status"), statusLabel],
            [label("Target"), targetLabel],
            [label("Route"), routeLabel],
            [label("Connections"), connectionLabel],
            [label("Traffic"), trafficLabel],
            [label("Speed"), speedLabel],
            [label("Updated"), updatedLabel],
        ])
        grid.translatesAutoresizingMaskIntoConstraints = false
        grid.rowSpacing = 10
        grid.columnSpacing = 14
        grid.xPlacement = .leading
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .leading

        for field in [statusLabel, targetLabel, routeLabel, connectionLabel, trafficLabel, speedLabel, updatedLabel] {
            field.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
            field.lineBreakMode = .byTruncatingMiddle
        }

        let detailBox = panelView()
        detailBox.addSubview(grid)

        logView.isEditable = false
        logView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        logView.string = ""
        logView.backgroundColor = .clear
        logView.textColor = .secondaryLabelColor
        let scroll = NSScrollView()
        scroll.documentView = logView
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let logBox = panelView()
        let logTitle = NSTextField(labelWithString: "Activity")
        logTitle.font = .systemFont(ofSize: 12, weight: .semibold)
        logTitle.textColor = .secondaryLabelColor
        logTitle.translatesAutoresizingMaskIntoConstraints = false
        logBox.addSubview(logTitle)
        logBox.addSubview(scroll)

        let stopButton = NSButton(title: "Stop & Quit", target: self, action: #selector(stopAndQuit))
        stopButton.bezelStyle = .rounded
        stopButton.translatesAutoresizingMaskIntoConstraints = false

        let settingsButton = NSButton(title: "Settings", target: self, action: #selector(openSettings))
        settingsButton.bezelStyle = .rounded
        settingsButton.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(headerRow)
        content.addSubview(topPanels)
        content.addSubview(detailBox)
        content.addSubview(logBox)
        content.addSubview(settingsButton)
        content.addSubview(stopButton)

        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 10),
            statusDot.heightAnchor.constraint(equalToConstant: 10),

            headerRow.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            headerRow.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            headerRow.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),

            topPanels.topAnchor.constraint(equalTo: headerRow.bottomAnchor, constant: 20),
            topPanels.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor),
            topPanels.trailingAnchor.constraint(equalTo: headerRow.trailingAnchor),
            topPanels.heightAnchor.constraint(equalToConstant: 154),
            speedBox.widthAnchor.constraint(equalToConstant: 238),

            speedStack.leadingAnchor.constraint(equalTo: speedBox.leadingAnchor, constant: 18),
            speedStack.trailingAnchor.constraint(lessThanOrEqualTo: speedBox.trailingAnchor, constant: -18),
            speedStack.centerYAnchor.constraint(equalTo: speedBox.centerYAnchor),

            waveView.topAnchor.constraint(equalTo: waveBox.topAnchor, constant: 14),
            waveView.leadingAnchor.constraint(equalTo: waveBox.leadingAnchor, constant: 16),
            waveView.trailingAnchor.constraint(equalTo: waveBox.trailingAnchor, constant: -16),
            waveView.bottomAnchor.constraint(equalTo: waveBox.bottomAnchor, constant: -14),

            detailBox.topAnchor.constraint(equalTo: topPanels.bottomAnchor, constant: 14),
            detailBox.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor),
            detailBox.trailingAnchor.constraint(equalTo: headerRow.trailingAnchor),

            grid.topAnchor.constraint(equalTo: detailBox.topAnchor, constant: 16),
            grid.leadingAnchor.constraint(equalTo: detailBox.leadingAnchor, constant: 16),
            grid.trailingAnchor.constraint(equalTo: detailBox.trailingAnchor, constant: -16),
            grid.bottomAnchor.constraint(equalTo: detailBox.bottomAnchor, constant: -16),

            logBox.topAnchor.constraint(equalTo: detailBox.bottomAnchor, constant: 14),
            logBox.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor),
            logBox.trailingAnchor.constraint(equalTo: headerRow.trailingAnchor),
            logBox.bottomAnchor.constraint(equalTo: stopButton.topAnchor, constant: -14),

            logTitle.topAnchor.constraint(equalTo: logBox.topAnchor, constant: 14),
            logTitle.leadingAnchor.constraint(equalTo: logBox.leadingAnchor, constant: 16),
            logTitle.trailingAnchor.constraint(lessThanOrEqualTo: logBox.trailingAnchor, constant: -16),

            scroll.topAnchor.constraint(equalTo: logTitle.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: logBox.leadingAnchor, constant: 14),
            scroll.trailingAnchor.constraint(equalTo: logBox.trailingAnchor, constant: -14),
            scroll.bottomAnchor.constraint(equalTo: logBox.bottomAnchor, constant: -12),

            settingsButton.trailingAnchor.constraint(equalTo: stopButton.leadingAnchor, constant: -10),
            settingsButton.centerYAnchor.constraint(equalTo: stopButton.centerYAnchor),

            stopButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
            stopButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
        ])
    }

    private func panelView() -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.cornerRadius = 12
        view.layer?.cornerCurve = .continuous
        view.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.74).cgColor
        view.layer?.borderWidth = 1
        view.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.5).cgColor
        view.translatesAutoresizingMaskIntoConstraints = false
        return view
    }

    private func label(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text + ":")
        field.textColor = .secondaryLabelColor
        field.font = .systemFont(ofSize: 12, weight: .medium)
        return field
    }

    @objc private func stopAndQuit() {
        NSApplication.shared.terminate(nil)
    }

    @objc private func openSettings() {
        if let settingsWindow {
            settingsWindow.makeKeyAndOrderFront(nil)
            return
        }
        let controller = SettingsController(config: config) { [weak self] newConfig in
            guard let self else { return }
            self.applyConfig(newConfig)
        }
        settingsController = controller
        settingsWindow = controller.window
        settingsWindow?.delegate = controller
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    private func applyConfig(_ newConfig: AppConfig) {
        let normalized = newConfig.normalized()
        guard normalized != config else { return }
        let oldConfig = config
        config = normalized
        config.save()
        appendLog("Settings saved. Reinstalling aliases and restarting relay...")
        runPrivilegedScript("uninstall", using: oldConfig) { [weak self] _, output in
            guard let self else { return }
            DispatchQueue.main.async {
                self.appendLog(output)
                self.startRelayAndInstall()
            }
        }
    }

    private func startPolling() {
        timer?.invalidate()
        poll()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.poll()
        }
    }

    private func poll() {
        DispatchQueue.global(qos: .utility).async {
            let result = self.fetchConnections()
            DispatchQueue.main.async {
                switch result {
                case .success(let connections):
                    self.updateStats(connections)
                case .failure(let error):
                    self.setStatus(self.installed ? "Running, API unavailable" : "Not installed", state: .warning)
                    self.updatedLabel.stringValue = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
                    self.appendLog("Clash API read failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func clashSocketCandidates() -> [String] {
        var candidates: [String] = []
        let configured = config.clashSocketPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !configured.isEmpty { candidates.append(configured) }

        candidates.append("/var/run/clash-verge-service/users/501/verge-mihomo.sock")
        candidates.append("/tmp/verge/verge-mihomo.sock")

        let base = "/var/run/clash-verge-service/users"
        if let users = try? FileManager.default.contentsOfDirectory(atPath: base) {
            for user in users.sorted() {
                let path = "\(base)/\(user)/verge-mihomo.sock"
                if FileManager.default.fileExists(atPath: path) { candidates.append(path) }
            }
        }

        var seen = Set<String>()
        return candidates.filter { seen.insert($0).inserted }
    }

    private func fetchConnections() -> Result<[ClashConnection], Error> {
        var lastError: Error?
        for path in clashSocketCandidates() {
            guard FileManager.default.fileExists(atPath: path) else { continue }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            process.arguments = [
                "--unix-socket", path,
                "-sS",
                "--max-time", "3",
                "http://localhost/connections",
            ]

            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = Pipe()
            do {
                try process.run()
            } catch {
                lastError = error
                continue
            }
            process.waitUntilExit()

            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            do {
                let decoded = try JSONDecoder().decode(ClashConnections.self, from: data)
                if path != config.clashSocketPath {
                    config.clashSocketPath = path
                    config.save()
                }
                let filtered = decoded.connections.filter { conn in
                    let host = (conn.metadata.host ?? "").lowercased()
                    let port = conn.metadata.destinationPort ?? ""
                    let rulePayload = (conn.rulePayload ?? "").lowercased()
                    let configuredPort = String(config.targetPort)
                    let domainMatch = config.domains.contains { domain in
                        host == domain || host.hasSuffix("." + domain) || rulePayload.contains(domain)
                    }
                    let keywordMatch = config.matchKeywords.contains { keyword in
                        host.contains(keyword) || rulePayload.contains(keyword)
                    }
                    return domainMatch || keywordMatch || port == configuredPort
                }
                return .success(filtered)
            } catch {
                lastError = error
            }
        }
        return .failure(lastError ?? NSError(domain: "VidHubClash", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Clash API socket not found"]))
    }

    private func updateStats(_ connections: [ClashConnection]) {
        let clashUpload = connections.reduce(Int64(0)) { $0 + $1.upload }
        let clashDownload = connections.reduce(Int64(0)) { $0 + $1.download }
        let upload = relayUpload > 0 || relayDownload > 0 ? relayUpload : clashUpload
        let download = relayUpload > 0 || relayDownload > 0 ? relayDownload : clashDownload
        let now = Date()
        let elapsed = max(0.25, now.timeIntervalSince(lastSampleAt))
        let upSpeed = Double(max(0, upload - lastUpload)) / elapsed
        let downSpeed = Double(max(0, download - lastDownload)) / elapsed
        speedSamples.append(downSpeed)
        if speedSamples.count > maxSpeedSamples {
            speedSamples.removeFirst(speedSamples.count - maxSpeedSamples)
        }

        let routes = connections
            .flatMap { $0.chains ?? [] }
            .filter { !$0.isEmpty }
        let route = routes.isEmpty ? "-" : Array(NSOrderedSet(array: routes)) .compactMap { $0 as? String }.joined(separator: " -> ")

        let status = installed ? "Running" : "Not installed"
        setStatus(status, state: installed ? .running : .warning)
        routeLabel.stringValue = route
        connectionLabel.stringValue = "\(relayConnections) relayed / \(connections.count) Clash"
        trafficLabel.stringValue = "Up \(formatBytes(upload)) / Down \(formatBytes(download))"
        speedLabel.stringValue = "Up \(formatBytesPerSecond(upSpeed)) / Down \(formatBytesPerSecond(downSpeed))"
        downloadSpeedLabel.stringValue = formatBytesPerSecond(downSpeed)
        uploadSpeedLabel.stringValue = formatBytesPerSecond(upSpeed)
        updatedLabel.stringValue = DateFormatter.localizedString(from: now, dateStyle: .none, timeStyle: .medium)
        waveView.samples = speedSamples

        lastUpload = upload
        lastDownload = download
        lastSampleAt = now
    }

    private func setStatus(_ text: String, state: StatusDotView.State) {
        statusLabel.stringValue = text
        statusBadge.stringValue = text
        statusDot.state = state
    }

    private func runPrivilegedScript(_ argument: String, using scriptConfig: AppConfig? = nil, completion: @escaping (Bool, String) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let bundledScript = Bundle.main.path(forResource: "vidhub-clash-pf", ofType: "sh")
            guard let scriptPath = bundledScript else {
                completion(false, "Bundled helper script not found.")
                return
            }
            let activeConfig = (scriptConfig ?? self.config).normalized()
            let domainArgs = activeConfig.domains.map { "--domain " + shellQuote($0) }.joined(separator: " ")
            let command = "\(shellQuote(scriptPath)) --port \(activeConfig.relayListenPort) \(domainArgs) \(argument)"
            let source = "do shell script \(appleScriptQuote(command)) with administrator privileges"
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", source]

            let stdout = Pipe()
            let stderr = Pipe()
            process.standardOutput = stdout
            process.standardError = stderr

            do {
                try process.run()
                process.waitUntilExit()
                let output = String(data: stdout.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                let err = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                completion(process.terminationStatus == 0, output + err)
            } catch {
                completion(false, error.localizedDescription)
            }
        }
    }

    private func runScript(_ argument: String, completion: @escaping (Bool, String) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let bundledScript = Bundle.main.path(forResource: "vidhub-clash-pf", ofType: "sh")
            guard let scriptPath = bundledScript else {
                completion(false, "Bundled helper script not found.")
                return
            }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = [scriptPath, "--port", String(self.config.relayListenPort)]
                + self.config.domains.flatMap { ["--domain", $0] }
                + [argument]

            let stdout = Pipe()
            let stderr = Pipe()
            process.standardOutput = stdout
            process.standardError = stderr

            do {
                try process.run()
                process.waitUntilExit()
                let output = String(data: stdout.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                let err = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                completion(process.terminationStatus == 0, output + err)
            } catch {
                completion(false, error.localizedDescription)
            }
        }
    }

    private func appendLog(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        logView.textStorage?.append(NSAttributedString(string: "[\(stamp)] \(trimmed)\n"))
        logView.scrollToEndOfDocument(nil)
        if let data = "[\(stamp)] \(trimmed)\n".data(using: .utf8) {
            if FileManager.default.fileExists(atPath: appLogPath),
               let handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: appLogPath)) {
                handle.seekToEndOfFile()
                try? handle.write(contentsOf: data)
                try? handle.close()
            } else {
                try? data.write(to: URL(fileURLWithPath: appLogPath))
            }
        }
    }
}

final class StatusDotView: NSView {
    enum State {
        case running
        case warning
        case stopped
    }

    var state: State = .warning {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        let color: NSColor
        switch state {
        case .running:
            color = .systemGreen
        case .warning:
            color = .systemOrange
        case .stopped:
            color = .systemRed
        }
        color.withAlphaComponent(0.18).setFill()
        bounds.insetBy(dx: -3, dy: -3).fill()
        color.setFill()
        NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1)).fill()
    }
}

final class SettingsController: NSObject, NSWindowDelegate {
    let window: NSWindow
    private let onSave: (AppConfig) -> Void
    private let domainsView = NSTextView()
    private let targetHostField = NSTextField()
    private let targetPortField = NSTextField()
    private let relayPortField = NSTextField()
    private let proxyHostField = NSTextField()
    private let proxyPortField = NSTextField()
    private let socketPathField = NSTextField()
    private let keywordsView = NSTextView()
    private let errorLabel = NSTextField(labelWithString: "")

    init(config: AppConfig, onSave: @escaping (AppConfig) -> Void) {
        self.onSave = onSave
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 520),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        super.init()
        window.title = "VidHub Clash Settings"
        window.isReleasedWhenClosed = false
        window.center()
        build(config: config)
    }

    private func build(config: AppConfig) {
        let content = NSView()
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        window.contentView = content

        let title = NSTextField(labelWithString: "Connection Settings")
        title.font = .systemFont(ofSize: 22, weight: .bold)
        title.translatesAutoresizingMaskIntoConstraints = false

        let hint = NSTextField(labelWithString: "Changes take effect after saving. The app will reinstall local aliases and restart the relay.")
        hint.font = .systemFont(ofSize: 12, weight: .regular)
        hint.textColor = .secondaryLabelColor
        hint.translatesAutoresizingMaskIntoConstraints = false

        domainsView.string = config.domainsText
        keywordsView.string = config.keywordsText
        for view in [domainsView, keywordsView] {
            view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        }

        targetHostField.stringValue = config.targetHost
        targetPortField.stringValue = String(config.targetPort)
        relayPortField.stringValue = String(config.relayListenPort)
        proxyHostField.stringValue = config.proxyHost
        proxyPortField.stringValue = String(config.proxyPort)
        socketPathField.stringValue = config.clashSocketPath

        let domainsScroll = scrollView(for: domainsView)
        let keywordsScroll = scrollView(for: keywordsView)
        let grid = NSGridView(views: [
            [label("Capture domains"), domainsScroll],
            [label("Target host"), targetHostField],
            [label("Target port"), targetPortField],
            [label("Local relay port"), relayPortField],
            [label("Clash proxy host"), proxyHostField],
            [label("Clash proxy port"), proxyPortField],
            [label("Clash API socket"), socketPathField],
            [label("Match keywords"), keywordsScroll],
        ])
        grid.translatesAutoresizingMaskIntoConstraints = false
        grid.rowSpacing = 10
        grid.columnSpacing = 14
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .fill

        errorLabel.textColor = .systemRed
        errorLabel.font = .systemFont(ofSize: 12, weight: .medium)
        errorLabel.translatesAutoresizingMaskIntoConstraints = false

        let defaultsButton = NSButton(title: "Restore Defaults", target: self, action: #selector(restoreDefaults))
        defaultsButton.bezelStyle = .rounded
        defaultsButton.translatesAutoresizingMaskIntoConstraints = false

        let cancelButton = NSButton(title: "Cancel", target: self, action: #selector(cancel))
        cancelButton.bezelStyle = .rounded
        cancelButton.translatesAutoresizingMaskIntoConstraints = false

        let saveButton = NSButton(title: "Save & Restart", target: self, action: #selector(save))
        saveButton.bezelStyle = .rounded
        saveButton.keyEquivalent = "\r"
        saveButton.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(title)
        content.addSubview(hint)
        content.addSubview(grid)
        content.addSubview(errorLabel)
        content.addSubview(defaultsButton)
        content.addSubview(cancelButton)
        content.addSubview(saveButton)

        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            title.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            title.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),

            hint.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 6),
            hint.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            hint.trailingAnchor.constraint(equalTo: title.trailingAnchor),

            grid.topAnchor.constraint(equalTo: hint.bottomAnchor, constant: 20),
            grid.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: title.trailingAnchor),

            domainsScroll.heightAnchor.constraint(equalToConstant: 70),
            keywordsScroll.heightAnchor.constraint(equalToConstant: 54),
            targetHostField.widthAnchor.constraint(greaterThanOrEqualToConstant: 340),

            errorLabel.topAnchor.constraint(equalTo: grid.bottomAnchor, constant: 12),
            errorLabel.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            errorLabel.trailingAnchor.constraint(equalTo: title.trailingAnchor),

            defaultsButton.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            defaultsButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),

            saveButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            saveButton.bottomAnchor.constraint(equalTo: defaultsButton.bottomAnchor),

            cancelButton.trailingAnchor.constraint(equalTo: saveButton.leadingAnchor, constant: -10),
            cancelButton.bottomAnchor.constraint(equalTo: saveButton.bottomAnchor),
        ])
    }

    private func label(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text + ":")
        field.textColor = .secondaryLabelColor
        field.font = .systemFont(ofSize: 12, weight: .medium)
        return field
    }

    private func scrollView(for textView: NSTextView) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        return scroll
    }

    @objc private func restoreDefaults() {
        let config = AppConfig.defaults
        domainsView.string = config.domainsText
        targetHostField.stringValue = config.targetHost
        targetPortField.stringValue = String(config.targetPort)
        relayPortField.stringValue = String(config.relayListenPort)
        proxyHostField.stringValue = config.proxyHost
        proxyPortField.stringValue = String(config.proxyPort)
        socketPathField.stringValue = config.clashSocketPath
        keywordsView.string = config.keywordsText
        errorLabel.stringValue = ""
    }

    @objc private func cancel() {
        window.close()
    }

    @objc private func save() {
        do {
            let config = try readConfig()
            errorLabel.stringValue = ""
            onSave(config)
            window.close()
        } catch {
            errorLabel.stringValue = error.localizedDescription
        }
    }

    private func readConfig() throws -> AppConfig {
        let domains = lines(from: domainsView.string)
        let keywords = lines(from: keywordsView.string)
        guard !domains.isEmpty else { throw SettingsError.message("Add at least one capture domain.") }
        guard !targetHostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SettingsError.message("Target host is required.")
        }
        return AppConfig(
            domains: domains,
            targetHost: targetHostField.stringValue,
            targetPort: try parsePort(targetPortField.stringValue, name: "Target port"),
            relayListenPort: try parsePort(relayPortField.stringValue, name: "Local relay port"),
            proxyHost: proxyHostField.stringValue,
            proxyPort: try parsePort(proxyPortField.stringValue, name: "Clash proxy port"),
            clashSocketPath: socketPathField.stringValue,
            matchKeywords: keywords
        ).normalized()
    }

    private func lines(from text: String) -> [String] {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private func parsePort(_ text: String, name: String) throws -> UInt16 {
        guard let value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              value > 0,
              value <= 65535 else {
            throw SettingsError.message("\(name) must be between 1 and 65535.")
        }
        return UInt16(value)
    }

    enum SettingsError: LocalizedError {
        case message(String)
        var errorDescription: String? {
            switch self {
            case .message(let text): return text
            }
        }
    }
}

final class SpeedWaveView: NSView {
    var samples: [Double] = [] {
        didSet { needsDisplay = true }
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard bounds.width > 10, bounds.height > 10 else { return }

        let rect = bounds.insetBy(dx: 4, dy: 4)
        let gridColor = NSColor.separatorColor.withAlphaComponent(0.35)
        gridColor.setStroke()
        for index in 1...3 {
            let y = rect.minY + rect.height * CGFloat(index) / 4
            let path = NSBezierPath()
            path.move(to: NSPoint(x: rect.minX, y: y))
            path.line(to: NSPoint(x: rect.maxX, y: y))
            path.lineWidth = 0.5
            path.stroke()
        }

        let title = "Speed waveform"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        title.draw(at: NSPoint(x: rect.minX + 2, y: rect.minY + 2), withAttributes: attrs)

        guard samples.count > 1 else {
            let empty = "Waiting for traffic"
            let emptyAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                .foregroundColor: NSColor.tertiaryLabelColor
            ]
            let size = empty.size(withAttributes: emptyAttrs)
            empty.draw(
                at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2),
                withAttributes: emptyAttrs
            )
            return
        }

        let maxValue = max(samples.max() ?? 1, 128 * 1024)
        let step = rect.width / CGFloat(max(samples.count - 1, 1))
        let line = NSBezierPath()
        let fill = NSBezierPath()

        for (index, value) in samples.enumerated() {
            let x = rect.minX + CGFloat(index) * step
            let normalized = min(1, max(0, value / maxValue))
            let y = rect.maxY - CGFloat(normalized) * rect.height
            if index == 0 {
                line.move(to: NSPoint(x: x, y: y))
                fill.move(to: NSPoint(x: x, y: rect.maxY))
                fill.line(to: NSPoint(x: x, y: y))
            } else {
                line.line(to: NSPoint(x: x, y: y))
                fill.line(to: NSPoint(x: x, y: y))
            }
        }
        fill.line(to: NSPoint(x: rect.maxX, y: rect.maxY))
        fill.close()

        NSColor.controlAccentColor.withAlphaComponent(0.16).setFill()
        fill.fill()
        NSColor.controlAccentColor.setStroke()
        line.lineWidth = 2.4
        line.lineCapStyle = .round
        line.lineJoinStyle = .round
        line.stroke()

        let peak = "Peak \(formatBytesPerSecond(maxValue))"
        let peakAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        let peakSize = peak.size(withAttributes: peakAttrs)
        peak.draw(
            at: NSPoint(x: rect.maxX - peakSize.width - 2, y: rect.minY + 2),
            withAttributes: peakAttrs
        )
    }
}

private func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

private func appleScriptQuote(_ value: String) -> String {
    "\"" + value
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"") + "\""
}

private func formatBytes(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .binary)
}

private func formatBytesPerSecond(_ bytes: Double) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .binary) + "/s"
}

final class RelayServer {
    typealias StatsHandler = (Int64, Int64, Int) -> Void
    typealias LogHandler = (String) -> Void

    private let listenFD: Int32
    private let proxyHost: String
    private let proxyPort: UInt16
    private let targetHost: String
    private let targetPort: UInt16
    private let onStats: StatsHandler
    private let onLog: LogHandler
    private let queue = DispatchQueue(label: "local.vidhub.relay.accept")
    private var running = true

    init(
        listenPort: UInt16,
        proxyHost: String,
        proxyPort: UInt16,
        targetHost: String,
        targetPort: UInt16,
        onStats: @escaping StatsHandler,
        onLog: @escaping LogHandler
    ) throws {
        self.proxyHost = proxyHost
        self.proxyPort = proxyPort
        self.targetHost = targetHost
        self.targetPort = targetPort
        self.onStats = onStats
        self.onLog = onLog

        listenFD = socket(AF_INET, SOCK_STREAM, 0)
        if listenFD < 0 {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }

        var yes: Int32 = 1
        setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(listenFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = listenPort.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY.bigEndian

        let bindResult = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if bindResult != 0 {
            close(listenFD)
            throw POSIXError(.init(rawValue: errno) ?? .EADDRINUSE)
        }

        if listen(listenFD, 128) != 0 {
            close(listenFD)
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }

        queue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    func stop() {
        running = false
        shutdown(listenFD, SHUT_RDWR)
        close(listenFD)
    }

    private func acceptLoop() {
        while running {
            let client = accept(listenFD, nil, nil)
            if client < 0 {
                if running { onLog("Accept failed: errno \(errno)") }
                continue
            }
            setNoSigPipe(client)
            onStats(0, 0, 1)
            DispatchQueue.global(qos: .utility).async { [weak self] in
                self?.handle(clientFD: client)
            }
        }
    }

    private func handle(clientFD: Int32) {
        defer {
            close(clientFD)
            onStats(0, 0, -1)
        }

        let proxyFD = connectTCP(host: proxyHost, port: proxyPort)
        if proxyFD < 0 {
            onLog("Could not connect to Clash proxy \(proxyHost):\(proxyPort).")
            return
        }
        let connectRequest = "CONNECT \(targetHost):\(targetPort) HTTP/1.1\r\nHost: \(targetHost):\(targetPort)\r\nProxy-Connection: Keep-Alive\r\n\r\n"
        guard sendAll(fd: proxyFD, data: Array(connectRequest.utf8)) else {
            close(proxyFD)
            onLog("Failed to send CONNECT request.")
            return
        }

        guard readProxyConnectResponse(fd: proxyFD) else {
            close(proxyFD)
            onLog("Clash proxy CONNECT failed for \(targetHost):\(targetPort).")
            return
        }

        onLog("Relaying VidHub traffic via Clash to \(targetHost):\(targetPort).")
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            self.pipe(from: clientFD, to: proxyFD, uploadDirection: true)
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            self.pipe(from: proxyFD, to: clientFD, uploadDirection: false)
            group.leave()
        }
        group.wait()
        close(proxyFD)
    }

    private func connectTCP(host: String, port: UInt16) -> Int32 {
        var hints = addrinfo(
            ai_flags: 0,
            ai_family: AF_INET,
            ai_socktype: SOCK_STREAM,
            ai_protocol: IPPROTO_TCP,
            ai_addrlen: 0,
            ai_canonname: nil,
            ai_addr: nil,
            ai_next: nil
        )
        var result: UnsafeMutablePointer<addrinfo>?
        let service = String(port)
        guard getaddrinfo(host, service, &hints, &result) == 0, let first = result else {
            return -1
        }
        defer { freeaddrinfo(result) }

        var ptr: UnsafeMutablePointer<addrinfo>? = first
        while let info = ptr {
            let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if fd >= 0 {
                setNoSigPipe(fd)
                if connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 {
                    return fd
                }
                close(fd)
            }
            ptr = info.pointee.ai_next
        }
        return -1
    }

    private func sendAll(fd: Int32, data: [UInt8]) -> Bool {
        var sent = 0
        return data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return false }
            while sent < data.count {
                let n = Darwin.send(fd, base.advanced(by: sent), data.count - sent, 0)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }

    private func readProxyConnectResponse(fd: Int32) -> Bool {
        var data = [UInt8]()
        var buffer = [UInt8](repeating: 0, count: 1)
        while data.count < 8192 {
            let n = recv(fd, &buffer, 1, 0)
            if n <= 0 { return false }
            data.append(buffer[0])
            if data.count >= 4 && data.suffix(4) == [13, 10, 13, 10] {
                let text = String(decoding: data, as: UTF8.self)
                return text.contains(" 200 ") || text.hasPrefix("HTTP/1.1 200") || text.hasPrefix("HTTP/1.0 200")
            }
        }
        return false
    }

    private func pipe(from source: Int32, to destination: Int32, uploadDirection: Bool) {
        var buffer = [UInt8](repeating: 0, count: 32 * 1024)
        while true {
            let readCount = recv(source, &buffer, buffer.count, 0)
            if readCount <= 0 { break }
            var written = 0
            while written < readCount {
                let sent = buffer.withUnsafeBytes { rawBuffer -> Int in
                    guard let base = rawBuffer.baseAddress else { return -1 }
                    return Darwin.send(destination, base.advanced(by: written), readCount - written, 0)
                }
                if sent <= 0 { return }
                written += sent
            }
            if uploadDirection {
                onStats(Int64(readCount), 0, 0)
            } else {
                onStats(0, Int64(readCount), 0)
            }
        }
        shutdown(destination, SHUT_WR)
    }

    private func setNoSigPipe(_ fd: Int32) {
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
    }
}

let app = NSApplication.shared
signal(SIGPIPE, SIG_IGN)
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.activate(ignoringOtherApps: true)
app.run()
