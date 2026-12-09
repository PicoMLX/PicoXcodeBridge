import AppKit
import Combine
import ServiceManagement
import Sparkle
import SwiftUI
import XcodeBridgeCore

@main
struct PicoXcodeBridgeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            BridgeMenu(controller: delegate.controller, updates: delegate.updates)
        } label: {
            Image(nsImage: delegate.controller.menuBarImage)
                .accessibilityLabel("Pico Xcode Bridge")
            if delegate.updates?.availableVersion != nil {
                Text("↑").accessibilityLabel("Update available")
            }
        }
        .menuBarExtraStyle(.menu)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let controller = BridgeController()
    #if DEBUG
    let updates: BridgeUpdates? = nil
    #else
    private(set) lazy var updates: BridgeUpdates? = BridgeUpdates(bridge: controller)
    #endif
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
        NotificationCenter.default.addObserver(self, selector: #selector(menuBeganTracking(_:)),
                                               name: NSMenu.didBeginTrackingNotification, object: nil)
        controller.start()
        updates?.start()
    }

    @objc private func menuBeganTracking(_ notification: Notification) {
        // The menu bar extra uses a native menu. Ignore the main menu and its submenus.
        guard let menu = notification.object as? NSMenu,
              menu.supermenu == nil, menu !== NSApp.mainMenu else { return }
        controller.refreshXcodeStatus()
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
        NotificationCenter.default.removeObserver(self, name: NSMenu.didBeginTrackingNotification, object: nil)
        controller.publishStopped()
    }
}

// MARK: - Menu

struct BridgeMenu: View {
    let controller: BridgeController
    let updates: BridgeUpdates?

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
        if let updates {
            Toggle("Check for Updates Automatically", isOn: Binding(
                get: { updates.automaticallyChecksForUpdates },
                set: { updates.setAutomaticChecks($0) }
            ))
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
        if let updates {
            if let version = updates.availableVersion {
                Text("Version \(version) is available")
            }
            Button("Check for Updates…") { updates.checkForUpdates() }
                .disabled(!updates.canCheckForUpdates)
        }
        Button("Quit Pico Xcode Bridge") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

// MARK: - Software updates

@MainActor
@Observable
final class BridgeUpdates: NSObject, SPUUpdaterDelegate, @MainActor SPUStandardUserDriverDelegate {
    private let bridge: BridgeController
    @ObservationIgnored private lazy var driver = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: self, userDriverDelegate: self
    )
    @ObservationIgnored private var subscriptions = Set<AnyCancellable>()
    private(set) var canCheckForUpdates = false
    private(set) var automaticallyChecksForUpdates = false
    private(set) var availableVersion: String?

    init(bridge: BridgeController) {
        self.bridge = bridge
    }

    func start() {
        let updater = driver.updater
        updater.publisher(for: \.canCheckForUpdates)
            .sink { [weak self] in self?.canCheckForUpdates = $0 }
            .store(in: &subscriptions)
        updater.publisher(for: \.automaticallyChecksForUpdates)
            .sink { [weak self] in self?.automaticallyChecksForUpdates = $0 }
            .store(in: &subscriptions)
        driver.startUpdater()
    }

    func setAutomaticChecks(_ enabled: Bool) {
        driver.updater.automaticallyChecksForUpdates = enabled
    }

    func checkForUpdates() {
        NSApp.activate()
        driver.checkForUpdates(nil)
    }

    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        // This app lives in the menu bar. Leave scheduled reminders there until the user opens them.
        false
    }

    func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState
    ) {
        if !handleShowingUpdate { availableVersion = update.displayVersionString }
    }

    func standardUserDriverWillFinishUpdateSession() {
        availableVersion = nil
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        availableVersion = nil
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock: @escaping () -> Void) -> Bool {
        availableVersion = item.displayVersionString
        return false // Keep Sparkle's standard installation on quit.
    }

    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool {
        guard bridge.clientCount > 0 || bridge.isExportingSkills || bridge.isReloading else {
            return true
        }
        let alert = NSAlert()
        alert.messageText = String(localized: "Restart Pico Xcode Bridge now?")
        alert.informativeText = String(localized: "The bridge is in use. Restarting disconnects clients and interrupts any work in progress.")
        alert.addButton(withTitle: String(localized: "Install Later"))
        alert.addButton(withTitle: String(localized: "Restart Now"))
        NSApp.activate()
        return alert.runModal() == .alertSecondButtonReturn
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
    @ObservationIgnored private var workspaceObservers: [NotificationCenter.ObservationToken] = []
    @ObservationIgnored private var xcodeStatusTask: Task<Void, Never>?
    @ObservationIgnored private var needsXcodeStatusRefresh = false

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

    /// The Pico mark between code brackets, with an SF Symbols badge when the bridge can't
    /// listen. Dimmed while Xcode isn't reachable, as the hammer used to be an outline.
    var menuBarImage: NSImage {
        if serverFailed { return Self.menuBarImage(.picoXcodebridgeTrianglebadgeExclamationmark) }
        return Self.menuBarImage(.picoXcodebridge, dimmed: xcode != .reachable)
    }

    /// A symbol as the menu bar shows it, the brackets and badge a lighter tone than the bars.
    /// MenuBarExtra drops a symbol's hierarchical tones, so the symbol is drawn into a template
    /// image, where its transparency carries them and the menu bar still tints it. Dimmed, all
    /// of it takes the brackets' tone: one tone at half opacity, as the hierarchical secondary
    /// is. Every state gets the badged symbol's size, with the brackets top left, so the item
    /// keeps its width.
    private static func menuBarImage(_ resource: ImageResource, dimmed: Bool = false) -> NSImage {
        let symbol = NSImage(resource: resource)
        let toned = dimmed ? symbol
            : symbol.withSymbolConfiguration(NSImage.SymbolConfiguration(hierarchicalColor: .black)) ?? symbol
        let size = NSImage(resource: .picoXcodebridgeTrianglebadgeExclamationmark).size
        let image = NSImage(size: size, flipped: false) { _ in
            toned.draw(in: NSRect(origin: NSPoint(x: 0, y: size.height - toned.size.height), size: toned.size),
                       from: .zero, operation: .sourceOver, fraction: dimmed ? 0.5 : 1)
            return true
        }
        image.isTemplate = true
        return image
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
        observeXcode()
        refreshXcodeStatus()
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
            refreshXcodeStatus()
        }
    }

    private func startServer() {
        serverFailed = false
        var configuration = BridgeConfiguration(preferredPort: discovery.lastPort)
        configuration.profiles = profiles
        let server = BridgeServer(
            configuration: configuration,
            token: discovery.token(),
            onXcodeSessionInitialized: { [weak self] in
                Task { @MainActor in self?.refreshXcodeStatus() }
            },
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
        let workspace = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers { workspace.removeObserver(observer) }
        workspaceObservers.removeAll()
        xcodeStatusTask?.cancel()
        xcodeStatusTask = nil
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

    private func observeXcode() {
        let workspace = NSWorkspace.shared
        workspaceObservers = [
            workspace.notificationCenter.addObserver(of: workspace, for: .didLaunchApplication) { [weak self] message in
                self?.xcodeApplicationChanged(message.application)
            },
            workspace.notificationCenter.addObserver(of: workspace, for: .didTerminateApplication) { [weak self] message in
                self?.xcodeApplicationChanged(message.application)
            },
        ]
    }

    private func xcodeApplicationChanged(_ application: NSRunningApplication) {
        guard application.bundleIdentifier == "com.apple.dt.Xcode" else { return }
        refreshXcodeStatus()
    }

    func refreshXcodeStatus() {
        guard !isStopping else { return }
        loginItemStatus = SMAppService.mainApp.status
        needsXcodeStatusRefresh = true
        guard xcodeStatusTask == nil else { return }
        xcodeStatusTask = Task { [weak self] in
            while self?.needsXcodeStatusRefresh == true, !Task.isCancelled {
                self?.needsXcodeStatusRefresh = false
                let result = await Tool.xcodeStatus()
                guard let self, !Task.isCancelled else { return }
                // A launch or quit can supersede a check while a subprocess is running.
                guard !self.needsXcodeStatusRefresh else { continue }
                self.redirectedXcode = result.redirectedXcode
                if result.state != self.xcode {
                    self.xcode = result.state
                    self.discovery.publish(xcode: result.state)
                }
            }
            self?.xcodeStatusTask = nil
        }
    }
}

// MARK: - xcrun

/// Checks Xcode status and runs tools for the menu.
enum Tool {
    struct Result: Sendable {
        var status: Int32
        var output: String
    }

    @concurrent
    static func xcodeStatus() async -> (state: Discovery.XcodeState, redirectedXcode: String?) {
        let running = RunningXcode.all()
        let environment = ProcessInfo.processInfo.environment
        // Use the same selection as a real session, including an alternate running Xcode.
        if !running.isEmpty, environment["DEVELOPER_DIR"] == nil, environment["MCP_XCODE_PID"] == nil,
           let redirect = RunningXcode.redirect(environment: environment,
                                               selected: RunningXcode.selectedDeveloperDirectory(), among: running) {
            let bridge = redirect.developerDirectory.appending(path: "usr/bin/mcpbridge")
            let state: Discovery.XcodeState = FileManager.default.isExecutableFile(atPath: bridge.path) ? .reachable : .unavailable
            return (state, redirect.name)
        }
        guard await run(["--find", "mcpbridge"]).status == 0 else { return (.unavailable, nil) }
        if !running.isEmpty { return (.reachable, nil) }
        return (await headlessXcodeIsRunning() ? .reachable : .notRunning, nil)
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
