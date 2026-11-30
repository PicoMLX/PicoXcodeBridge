import AppKit
import ServiceManagement
import SwiftUI
import XcodeBridgeCore

@main
struct PicoXcodeBridgeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            BridgeMenu(controller: delegate.controller)
        } label: {
            Image(systemName: delegate.controller.symbolName)
        }
        .menuBarExtraStyle(.menu)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let controller = BridgeController()
    private var terminationSignal: (any DispatchSourceSignal)?
    private var isTerminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // SIGTERM (`killall`, launchd) would skip applicationWillTerminate and leave the
        // published status at "running"; quit through AppKit instead.
        //
        // Not by calling terminate(_:) here: it waits in a nested event loop for
        // applicationShouldTerminate's reply, which comes from a MainActor task. Inside this
        // main-queue callout the main queue can't run that task, so the app never quit. A
        // run-loop perform calls terminate(_:) outside the callout, as the Quit item does.
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            RunLoop.main.perform { MainActor.assumeIsolated { NSApp.terminate(nil) } }
        }
        source.resume()
        terminationSignal = source
        controller.start()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateLater }
        isTerminating = true
        Task {
            await controller.stop()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.publishStopped()
    }
}

// MARK: - Menu

struct BridgeMenu: View {
    let controller: BridgeController

    var body: some View {
        Text(controller.xcodeDescription)
        Text(controller.clientDescription)
        Text(controller.listeningDescription)
        Text(controller.profilesDescription)
        Text(controller.skillsDescription)
        Divider()
        Toggle("Open at Login", isOn: Binding(
            get: { controller.launchesAtLogin },
            set: { controller.setLaunchesAtLogin($0) }
        ))
        if controller.loginItemNeedsApproval {
            Button("Allow in Login Items Settings…") { SMAppService.openSystemSettingsLoginItems() }
        }
        Button("Open Server Profiles…") { controller.openProfiles() }
        Button("Reload Server Profiles") { controller.reloadProfiles() }
            .disabled(controller.isReloading)
        Button("Export Xcode Skills for Pico") { controller.exportSkills() }
            .disabled(controller.isExportingSkills)
        Button("Reset Token") { controller.resetToken() }
        Button("Open Logs") { controller.openLogs() }
        if let message = controller.lastError {
            Divider()
            Text(message)
        }
        Divider()
        Button("Quit Pico Xcode Bridge") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

// MARK: - Controller

@MainActor
@Observable
final class BridgeController {
    private(set) var port: Int?
    private(set) var clientCount = 0
    private(set) var xcode: Discovery.XcodeState?
    /// The running copy sessions go to because the selected Xcode isn't running, such as Xcode-beta.
    private(set) var redirectedXcode: String?
    private(set) var serverFailed = false
    private(set) var lastError: String?
    private(set) var loginItemStatus = SMAppService.mainApp.status
    private(set) var isReloading = false
    private(set) var isExportingSkills = false
    private(set) var xcodeSkillCount = 0
    private var profiles: [BridgeProfile] = []
    private var serverTask: Task<Void, Never>?
    private var reloadTask: Task<Void, Never>?
    private var isStopping = false

    private var profilesURL: URL {
        if let path = ProcessInfo.processInfo.environment["PICO_MCP_BRIDGE_CONFIG"] {
            return URL(filePath: path)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/PicoXcodeBridge/profiles.json")
    }

    var profilesDescription: String {
        profiles.isEmpty ? "Xcode profile enabled" : "Xcode and \(profiles.count) other server profiles enabled"
    }

    /// Where Pico reads Xcode's skills. A build without the app group entitlement has none of its own.
    private var skillsFolder: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Discovery.appGroup)
            .map(XcodeSkills.folder(in:))
    }

    var skillsDescription: String {
        if isExportingSkills { return "Exporting Xcode skills…" }
        return xcodeSkillCount == 0 ? "Xcode skills: not exported" : "Xcode skills: \(xcodeSkillCount) exported for Pico"
    }

    /// PICO_XCODE_BRIDGE_SUITE points a development build at other defaults than Pico's group.
    private let discovery = Discovery(suiteName: ProcessInfo.processInfo.environment["PICO_XCODE_BRIDGE_SUITE"] ?? Discovery.appGroup)
    private var server: BridgeServer?

    var symbolName: String {
        if serverFailed { return "exclamationmark.triangle" }
        return xcode == .reachable ? "hammer.fill" : "hammer"
    }

    var xcodeDescription: String {
        switch xcode {
        case nil: "Xcode: checking…"
        case .reachable:
            if let redirectedXcode { "\(redirectedXcode): reachable (not the selected Xcode)" } else { "Xcode: reachable" }
        case .notRunning: "Xcode: not running"
        case .unavailable: "Xcode: no mcpbridge (needs Xcode 26.3 or later)"
        }
    }

    var clientDescription: String {
        clientCount == 1 ? "1 client connected" : "\(clientCount) clients connected"
    }

    var listeningDescription: String {
        if serverFailed { return "Not listening" }
        guard let port else { return "Starting…" }
        return "Listening on 127.0.0.1:\(port)"
    }

    var launchesAtLogin: Bool { loginItemStatus == .enabled }
    var loginItemNeedsApproval: Bool { loginItemStatus == .requiresApproval }

    func start() {
        do { profiles = try BridgeProfileConfiguration.load(from: profilesURL) }
        catch { lastError = "Server profiles: \(error.localizedDescription)" }
        startServer()
        Task { await monitorXcode() }
        addLoginItemOnFirstLaunch()
        if let skillsFolder { xcodeSkillCount = XcodeSkills.count(in: skillsFolder) }
    }

    /// On request only: the export launches Xcode when no copy is running.
    func exportSkills() {
        guard !isExportingSkills else { return }
        guard let skillsFolder else {
            lastError = "Xcode skills: this build has no app group container."
            return
        }
        isExportingSkills = true
        Task {
            do {
                xcodeSkillCount = try await XcodeSkills.export(to: skillsFolder)
                lastError = nil
            } catch {
                lastError = "Xcode skills: \(error.localizedDescription)"
            }
            isExportingSkills = false
        }
    }

    private func startServer() {
        serverFailed = false
        var configuration = BridgeConfiguration(preferredPort: discovery.lastPort)
        configuration.profiles = profiles
        let server = BridgeServer(
            configuration: configuration,
            token: discovery.token(),
            onSessionCountChange: { [weak self] _ in
                // These tasks can run out of order, so each reads the current count.
                Task { @MainActor in
                    guard let self, let server = self.server else { return }
                    self.clientCount = await server.sessionCount
                }
            }
        )
        self.server = server
        let publishedProfiles = profiles
        serverTask = Task {
            do {
                try await server.run { port in
                    await MainActor.run {
                        self.port = port
                        self.discovery.publish(port: port)
                        self.discovery.publish(status: .running)
                        self.discovery.publish(profiles: publishedProfiles)
                    }
                }
            } catch is CancellationError {
                // Reload and application shutdown deliberately stop the previous server.
            } catch {
                serverFailed = true
                lastError = "Couldn't listen: \(error.localizedDescription)"
                discovery.publish(status: .failed)
            }
        }
    }

    /// Creates an opt-in example file; editing this local file is the only way to configure commands.
    func openProfiles() {
        do {
            try FileManager.default.createDirectory(at: profilesURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: profilesURL.path) {
                try BridgeProfileConfiguration.exampleData().write(to: profilesURL, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: profilesURL.path)
            }
            if !NSWorkspace.shared.open(profilesURL) {
                NSWorkspace.shared.activateFileViewerSelecting([profilesURL])
            }
        } catch { lastError = "Server profiles: \(error.localizedDescription)" }
    }

    func reloadProfiles() {
        guard !isReloading else { return }
        let updated: [BridgeProfile]
        do { updated = try BridgeProfileConfiguration.load(from: profilesURL) }
        catch {
            lastError = "Server profiles: \(error.localizedDescription)"
            return
        }
        isReloading = true
        discovery.publish(status: .stopped)
        let previous = serverTask
        previous?.cancel()
        reloadTask = Task {
            await previous?.value
            guard !isStopping else { return }
            profiles = updated
            port = nil
            lastError = nil
            startServer()
            isReloading = false
        }
    }

    func stop() async {
        isStopping = true
        discovery.publish(status: .stopped)
        let running = serverTask
        running?.cancel()
        await running?.value
        await reloadTask?.value
    }

    func publishStopped() {
        discovery.publish(status: .stopped)
    }

    /// Pico picks up the new token from the app group; connected clients are cut off.
    func resetToken() {
        let token = discovery.resetToken()
        Task { await server?.resetToken(to: token) }
    }

    func openLogs() {
        Task {
            let result = await Tool.run(["mcp-server", "show-logs"])
            let path = result.output.split(separator: "\n").last.map(String.init) ?? ""
            if result.status == 0, path.hasPrefix("/") {
                NSWorkspace.shared.open(URL(filePath: path))
            } else {
                lastError = "Couldn't get Xcode's logs: \(result.output)"
            }
        }
    }

    func setLaunchesAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            lastError = nil
        } catch {
            lastError = "Login item: \(error.localizedDescription)"
        }
        loginItemStatus = SMAppService.mainApp.status
    }

    /// The first time the bridge runs from an Applications folder it adds itself as a login item.
    /// Builds run from elsewhere (a build folder) don't, so a development build never becomes one.
    private func addLoginItemOnFirstLaunch() {
        let key = "didAddLoginItem"
        let path = Bundle.main.bundleURL.path
        let inApplications = path.hasPrefix("/Applications/")
            || path.hasPrefix(FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications").path + "/")
        guard inApplications, !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        if loginItemStatus != .enabled { setLaunchesAtLogin(true) }
    }

    /// Xcode is reachable when `mcpbridge` exists and Xcode runs, as an app or headless. When the
    /// selected Xcode isn't running but another copy is, sessions go to that copy, so it counts.
    private func monitorXcode() async {
        let hasMCPBridge = await Tool.run(["--find", "mcpbridge"]).status == 0
        while !Task.isCancelled {
            let running = RunningXcode.all()
            let selected = await Task.detached { RunningXcode.selectedDeveloperDirectory() }.value
            // The same choice Xcode sessions make: their children inherit this environment.
            let redirect = RunningXcode.redirect(environment: ProcessInfo.processInfo.environment,
                                                 selected: selected, among: running)
            let state: Discovery.XcodeState
            if let redirect {
                let mcpbridge = redirect.developerDirectory.appending(path: "usr/bin/mcpbridge")
                state = FileManager.default.isExecutableFile(atPath: mcpbridge.path) ? .reachable : .unavailable
            } else if !hasMCPBridge {
                state = .unavailable
            } else if !running.isEmpty {
                state = .reachable
            } else {
                state = await Tool.headlessXcodeIsRunning() ? .reachable : .notRunning
            }
            redirectedXcode = redirect?.name
            if state != xcode {
                xcode = state
                discovery.publish(xcode: state)
            }
            loginItemStatus = SMAppService.mainApp.status
            try? await Task.sleep(for: .seconds(10))
        }
    }
}

// MARK: - xcrun

/// Runs `xcrun` for the menu's checks and Open Logs.
enum Tool {
    struct Result: Sendable {
        var status: Int32
        var output: String
    }

    static func run(_ arguments: [String]) async -> Result {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let process = Process()
                process.executableURL = URL(filePath: "/usr/bin/xcrun")
                process.arguments = arguments
                let output = Pipe()
                process.standardOutput = output
                process.standardError = output
                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: Result(status: -1, output: error.localizedDescription))
                    return
                }
                // Read before waiting, so a full pipe can't stall the tool.
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                continuation.resume(returning: Result(status: process.terminationStatus, output: text))
            }
        }
    }

    /// `xcrun mcp-server status` reports `running` for headless Xcode only.
    static func headlessXcodeIsRunning() async -> Bool {
        let result = await run(["mcp-server", "status", "--format", "json"])
        guard result.status == 0,
              let data = result.output.data(using: .utf8),
              let status = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        return status["running"] as? Bool ?? false
    }
}
