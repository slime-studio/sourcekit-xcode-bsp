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

        // Resolved once, now, for the same reason buildRoot is: so `serve` doesn't re-derive
        // this choice on every launch, and so it's visible rather than implicit. Unlike a
        // stale buildRoot (which just quietly stops sharing with Xcode), a stale baked path
        // here can make the build service fail to launch outright if the referenced Xcode is
        // ever moved or removed — re-run `init` after switching or reinstalling Xcode.
        let resolvedServiceBundlePath = await resolvePreferredServiceBundlePath()

        try writeConfig(
            Answers(
                workspace: workspace,
                platform: platform,
                buildRoot: buildRoot,
                syncSerialization: syncSerialization,
                resolvedServiceBundlePath: resolvedServiceBundlePath
            ),
            outPath: outPath
        )
    }

    /// The collected prompt answers (plus the one silently-resolved value), bundled so
    /// `writeConfig` takes one parameter instead of one per field.
    private struct Answers {
        let workspace: String
        let platform: String
        let buildRoot: String
        let syncSerialization: Bool
        let resolvedServiceBundlePath: String?
    }

    /// Renders and writes `buildServer.json`, then reports what was written.
    private func writeConfig(_ answers: Answers, outPath: String) throws {
        // Point argv at the binary running this command so the client launches the same one.
        let binary = Bundle.main.executablePath ?? CommandLine.arguments.first ?? "sourcekit-xcode-bsp"

        let json = try ConfigLoader.renderConfig(
            argv: [binary],
            workspace: answers.workspace,
            platform: answers.platform.isEmpty ? nil : answers.platform,
            buildRoot: answers.buildRoot.isEmpty ? nil : answers.buildRoot,
            synchronousBuildDescriptionSerialization: answers.syncSerialization ? nil : false,
            serviceBundlePath: answers.resolvedServiceBundlePath
        )

        try (json + "\n").write(toFile: outPath, atomically: true, encoding: .utf8)
        say("\nWrote \(outPath)")
        if let resolvedServiceBundlePath = answers.resolvedServiceBundlePath {
            say("Will use Xcode's own bundled build service: \(resolvedServiceBundlePath)")
        } else {
            say("Advanced options (serviceBundlePath) can be added by hand.")
        }
    }

    /// Resolves the path to bake into `serviceBundlePath`, when the selected Xcode is new
    /// enough to prefer its own bundled build service over the one pinned and co-located with
    /// this binary (see `BuildServiceProviderFactory`). `nil` below that version, or if
    /// Xcode's version/path can't be resolved — `serve` then falls back to the co-located
    /// bundle dynamically, exactly as if this field were absent.
    private func resolvePreferredServiceBundlePath() async -> String? {
        guard let xcodePaths = try? await XcodePathsService().resolve() else { return nil }
        return BuildServiceProviderFactory.preferredXcodeBundledServiceBundlePath(
            xcodeVersion: xcodePaths.version,
            xcodeServiceBundlePath: xcodePaths.swbBuildService
        )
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
