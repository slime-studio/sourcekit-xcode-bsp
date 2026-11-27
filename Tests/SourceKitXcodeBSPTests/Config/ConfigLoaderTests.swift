import Foundation
import Testing
@testable import SourceKitXcodeBSP

@Suite("ConfigLoader.renderConfig")
struct RenderConfigTests {

    private func parse(_ json: String) throws -> [String: Any] {
        let obj = try JSONSerialization.jsonObject(with: Data(json.utf8))
        return try #require(obj as? [String: Any])
    }

    @Test("Includes BSP discovery fields and the workspace")
    func includesCoreFields() throws {
        let json = try ConfigLoader.renderConfig(argv: ["/bin/sourcekit-xcode-bsp"], workspace: "App.xcodeproj")
        let dict = try parse(json)

        #expect(dict["name"] as? String == "sourcekit-xcode-bsp")
        #expect(dict["bspVersion"] as? String == "2.1.0")
        #expect(dict["languages"] as? [String] == ["swift"])
        #expect(dict["argv"] as? [String] == ["/bin/sourcekit-xcode-bsp"])
        #expect(dict["workspace"] as? String == "App.xcodeproj")
    }

    @Test("Omits optional fields when nil")
    func omitsNilOptionals() throws {
        let json = try ConfigLoader.renderConfig(argv: ["x"], workspace: "A.xcodeproj")
        let dict = try parse(json)

        #expect(dict["platform"] == nil)
        #expect(dict["buildRoot"] == nil)
        #expect(dict["synchronousBuildDescriptionSerialization"] == nil)
        #expect(dict["serviceBundlePath"] == nil)
    }

    @Test("Emits optional fields with camelCase keys when provided")
    func includesProvidedOptionals() throws {
        let json = try ConfigLoader.renderConfig(
            argv: ["x"],
            workspace: "A.xcodeproj",
            platform: "iphonesimulator",
            buildRoot: ".build/derived-data",
            synchronousBuildDescriptionSerialization: true,
            serviceBundlePath: "/Applications/Xcode.app/.../SWBBuildService"
        )
        let dict = try parse(json)

        #expect(dict["platform"] as? String == "iphonesimulator")
        #expect(dict["buildRoot"] as? String == ".build/derived-data")
        #expect(dict["synchronousBuildDescriptionSerialization"] as? Bool == true)
        #expect(dict["serviceBundlePath"] as? String == "/Applications/Xcode.app/.../SWBBuildService")
    }

    @Test("Emits false when synchronousBuildDescriptionSerialization is explicitly disabled")
    func emitsFalseWhenSyncSerializationDisabled() throws {
        let json = try ConfigLoader.renderConfig(
            argv: ["x"],
            workspace: "A.xcodeproj",
            synchronousBuildDescriptionSerialization: false
        )
        let dict = try parse(json)

        #expect(dict["synchronousBuildDescriptionSerialization"] as? Bool == false)
    }

    @Test("Does not escape slashes in paths")
    func doesNotEscapeSlashes() throws {
        let json = try ConfigLoader.renderConfig(
            argv: ["/usr/local/bin/sourcekit-xcode-bsp"],
            workspace: "A.xcodeproj"
        )
        #expect(json.contains("/usr/local/bin/sourcekit-xcode-bsp"))
        #expect(!json.contains("\\/"))
    }

    @Test("Round-trips back into a decodable BuildServerConfig")
    func roundTrips() throws {
        let json = try ConfigLoader.renderConfig(
            argv: ["x"],
            workspace: "A.xcodeproj",
            platform: "macosx",
            buildRoot: "build",
            synchronousBuildDescriptionSerialization: true,
            serviceBundlePath: "/path/to/SWBBuildService"
        )
        let config = try JSONDecoder().decode(BuildServerConfig.self, from: Data(json.utf8))

        #expect(config.workspace == "A.xcodeproj")
        #expect(config.platform == "macosx")
        #expect(config.buildRoot == "build")
        #expect(config.synchronousBuildDescriptionSerialization == true)
        #expect(config.serviceBundlePath == "/path/to/SWBBuildService")
    }

    @Test("Does not emit indexingEnabled")
    func doesNotEmitIndexingEnabled() throws {
        let json = try ConfigLoader.renderConfig(
            argv: ["x"],
            workspace: "A.xcodeproj",
            platform: "iphonesimulator",
            buildRoot: ".build/derived-data"
        )
        let dict = try parse(json)
        #expect(dict["indexingEnabled"] == nil)
    }

    @Test("Decodes configs that still contain legacy indexingEnabled")
    func decodesLegacyIndexingEnabled() throws {
        // Pre-removal configs may still set this key; unknown keys must not fail decode.
        let json = """
        {
          "workspace": "A.xcodeproj",
          "indexingEnabled": false
        }
        """
        let config = try JSONDecoder().decode(BuildServerConfig.self, from: Data(json.utf8))
        #expect(config.workspace == "A.xcodeproj")
    }
}

@Suite("ConfigLoader.buildRoot")
struct BuildRootTests {

    @Test("An explicit absolute configuredPath is used as-is")
    func explicitAbsolutePath() {
        let result = ConfigLoader.buildRoot(
            configuredPath: "/explicit/root",
            directory: "/workspace",
            xcodeDerivedDataRoot: "/xcode/derived-data/App-abc123"
        )

        #expect(result == "/explicit/root")
    }

    @Test("An explicit relative configuredPath wins over the Xcode DerivedData root")
    func explicitPathWinsOverXcodeRoot() {
        let result = ConfigLoader.buildRoot(
            configuredPath: "build",
            directory: "/workspace",
            xcodeDerivedDataRoot: "/xcode/derived-data/App-abc123"
        )

        #expect(result == "/workspace/build")
    }

    @Test("Uses the resolved Xcode DerivedData root when no explicit configuredPath is set")
    func usesXcodeRootWhenNoExplicitPath() {
        let result = ConfigLoader.buildRoot(
            configuredPath: nil,
            directory: "/workspace",
            xcodeDerivedDataRoot: "/xcode/derived-data/App-abc123"
        )

        #expect(result == "/xcode/derived-data/App-abc123")
    }

    @Test("Falls back to .build/derived-data when neither an explicit path nor an Xcode root is available")
    func fallsBackToDefault() {
        let result = ConfigLoader.buildRoot(
            configuredPath: nil,
            directory: "/workspace",
            xcodeDerivedDataRoot: nil
        )

        #expect(result == "/workspace/.build/derived-data")
    }
}
