import ArgumentParser
import Foundation
import SourceKitXcodeBSP

/// Interactively generates a `buildServer.json` in the current directory.
struct InitCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "init",
        abstract: "Interactively generate a buildServer.json in the current directory."
    )

    func run() async throws {
        let cwd = FileManager.default.currentDirectoryPath
        let outPath = (cwd as NSString).appendingPathComponent("buildServer.json")

        if FileManager.default.fileExists(atPath: outPath) {
            guard askYesNo("buildServer.json already exists. Overwrite?", default: false) else {
                say("Aborted; existing buildServer.json left unchanged.")
                return
            }
        }

        // Auto-detect a workspace/project in the current directory as the default.
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: cwd)) ?? []
        let detectedWorkspace = entries.first { $0.hasSuffix(".xcworkspace") }
            ?? entries.first { $0.hasSuffix(".xcodeproj") }

        // Speculatively start resolving against the detected default right away, overlapping
        // its ~3-6s xcodebuild subprocess cost with the time a human spends reading and
        // answering the prompts below, rather than paying that cost only after both prompts
        // return. If the user types something other than the detected default, resolveDerivedData
        // discards this and reruns for the corrected path — no worse than not speculating at all.
        let detectedWorkspacePath = detectedWorkspace.map { absolutePath($0, relativeTo: cwd) }
        let speculativeResolution: Task<String?, Never>? = detectedWorkspacePath.map { path in
            Task { await XcodeDerivedDataResolver().resolve(workspacePath: path) }
        }

        let workspace = askRequired(
            "Workspace (.xcodeproj or .xcworkspace)",
            default: detectedWorkspace
        )
        let platform = ask(
            "Platform (iphonesimulator, macosx, …; empty = let SwiftBuild choose)",
            default: "iphonesimulator"
        )
        let resolvedDerivedData = await resolveDerivedData(
            workspace: workspace,
            cwd: cwd,
            speculatedPath: detectedWorkspacePath,
            speculativeResolution: speculativeResolution
        )
        let buildRoot = ask(
            resolvedDerivedData != nil
                ? "Build root (resolved from Xcode's own DerivedData)"
                : "Build root (couldn't resolve Xcode's DerivedData; using a project-local fallback)",
            default: resolvedDerivedData ?? ".build/derived-data"
        )
        let syncSerialization = askYesNo(
            "Avoid empty diagnostics on startup? (writes build description before notifying SourceKit-LSP)",
            default: true
        )

        // Point argv at the binary running this command so the client launches the same one.
        let binary = Bundle.main.executablePath ?? CommandLine.arguments.first ?? "sourcekit-xcode-bsp"

        let json = try ConfigLoader.renderConfig(
            argv: [binary],
            workspace: workspace,
            platform: platform.isEmpty ? nil : platform,
            buildRoot: buildRoot.isEmpty ? nil : buildRoot,
            synchronousBuildDescriptionSerialization: syncSerialization ? nil : false
        )

        try (json + "\n").write(toFile: outPath, atomically: true, encoding: .utf8)
        say("\nWrote \(outPath)")
        say("Advanced options (serviceBundlePath) can be added by hand.")
    }

    /// Resolves Xcode's DerivedData root for `workspace`, reusing `speculativeResolution` when
    /// the user's answer matches `speculatedPath` and running fresh otherwise.
    ///
    /// Resolved once, now, and baked into the file — not re-resolved on every `serve` launch.
    /// If Xcode's DerivedData location ever changes (a different selected Xcode, a custom
    /// Derived Data preference, or the project moving), re-run `init` to refresh this value;
    /// buildServer.json's other fields (workspace, platform) already work the same way, so
    /// this isn't a new way of using the file.
    private func resolveDerivedData(
        workspace: String,
        cwd: String,
        speculatedPath: String?,
        speculativeResolution: Task<String?, Never>?
    ) async -> String? {
        let resolvedWorkspacePath = absolutePath(workspace, relativeTo: cwd)
        say("Resolving Xcode's DerivedData location…")
        if resolvedWorkspacePath == speculatedPath, let speculativeResolution {
            return await speculativeResolution.value
        }
        speculativeResolution?.cancel()
        return await XcodeDerivedDataResolver().resolve(workspacePath: resolvedWorkspacePath)
    }

    // MARK: - Prompts
    //
    // Prompts and confirmations go to stderr so a generated/piped buildServer.json on
    // stdout (if ever redirected) stays clean; answers are read from stdin.

    /// Prompts with a default; empty input returns the default.
    private func ask(_ label: String, default def: String) -> String {
        write("\(label) [\(def)]: ")
        let input = (readLine() ?? "").trimmingCharacters(in: .whitespaces)
        return input.isEmpty ? def : input
    }

    /// Prompts for a required value, reusing `default` when provided and input is empty.
    private func askRequired(_ label: String, default def: String?) -> String {
        while true {
            if let def, !def.isEmpty {
                write("\(label) [\(def)]: ")
            } else {
                write("\(label): ")
            }
            let input = (readLine() ?? "").trimmingCharacters(in: .whitespaces)
            if !input.isEmpty { return input }
            if let def, !def.isEmpty { return def }
            write("  (required — please enter a value)\n")
        }
    }

    /// Yes/no prompt; empty input returns the default.
    private func askYesNo(_ label: String, default def: Bool) -> Bool {
        write("\(label) [\(def ? "Y/n" : "y/N")]: ")
        let input = (readLine() ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        if input.isEmpty { return def }
        return input.hasPrefix("y")
    }

    private func write(_ s: String) {
        FileHandle.standardError.write(Data(s.utf8))
    }

    private func say(_ s: String) {
        write(s + "\n")
    }

    /// Resolves `path` to an absolute path, joining it to `directory` first if it's relative.
    private func absolutePath(_ path: String, relativeTo directory: String) -> String {
        if path.hasPrefix("/") { return path }
        return ((directory as NSString).appendingPathComponent(path) as NSString).standardizingPath
    }
}
