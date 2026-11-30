import Foundation

/// Xcode's agent skills (SKILL.md folders Apple writes, such as `swiftui-specialist`), exported
/// where Pico reads them. A sandboxed Pico can't run `xcrun agent skills export`; the bridge can.
///
/// The contract with Pico is the folder: `XcodeSkills/<skill>/SKILL.md` at the root of the app
/// group's container. Pico reads it again when the folder's modification date changes, which every
/// export does, because it swaps in a new folder.
public enum XcodeSkills {
    public static let folderName = "XcodeSkills"

    public struct ExportError: LocalizedError {
        public let message: String
        public var errorDescription: String? { message }
    }

    /// The folder in `container`, the app group's container.
    public static func folder(in container: URL) -> URL {
        container.appending(path: folderName, directoryHint: .isDirectory)
    }

    /// How many skills a folder holds: subfolders with a `SKILL.md`.
    public static func count(in folder: URL) -> Int {
        let entries = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return entries.filter {
            FileManager.default.fileExists(atPath: $0.appending(path: "SKILL.md").path)
        }.count
    }

    /// Exports into a new folder next to `destination`, then swaps it in: Pico never reads half an
    /// export, and skills a newer Xcode dropped go away. A failed export leaves the previous one.
    /// The export needs a running Xcode, and launches the selected one if none runs. Like a
    /// session, it goes to the running copy when the selected one isn't running.
    ///
    /// - Parameter command: the exporter, `--output-dir <folder>` is appended. Tests pass a fake.
    /// - Returns: how many skills the new folder holds.
    @discardableResult
    public static func export(
        to destination: URL,
        command: [String] = ["/usr/bin/xcrun", "agent", "skills", "export"]
    ) async throws -> Int {
        let environment = RunningXcode.childEnvironment(nil)
        let fileManager = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        // Same volume as the destination, so the swap is a rename.
        let staging = parent.appending(path: ".\(folderName)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: false)
        do {
            let (status, output) = try await run(command + ["--output-dir", staging.path], environment: environment)
            guard status == 0 else {
                let lastLine = output.split(separator: "\n").last.map(String.init) ?? "exit status \(status)"
                throw ExportError(message: lastLine)
            }
            let exported = count(in: staging)
            guard exported > 0 else { throw ExportError(message: "Xcode exported no skills.") }
            if fileManager.fileExists(atPath: destination.path) {
                _ = try fileManager.replaceItemAt(destination, withItemAt: staging)
            } else {
                try fileManager.moveItem(at: staging, to: destination)
            }
            return exported
        } catch {
            try? fileManager.removeItem(at: staging)
            throw error
        }
    }

    private static func run(_ command: [String], environment: [String: String]?) async throws -> (Int32, String) {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                let process = Process()
                process.executableURL = URL(filePath: command[0])
                process.arguments = Array(command.dropFirst())
                if let environment { process.environment = environment }
                process.standardInput = FileHandle.nullDevice
                let output = Pipe()
                process.standardOutput = output
                process.standardError = output
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                // Read before waiting, so a full pipe can't stall the exporter.
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                continuation.resume(returning: (process.terminationStatus, text))
            }
        }
    }
}
