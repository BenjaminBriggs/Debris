import Foundation
import Testing

@testable import DebrisSymbolsKit

/// A temporary `.xcarchive` laid out as `xcodebuild archive` writes one.
/// The dSYMs are empty directories: archive reading never opens them.
private struct ArchiveFixture {
    let root: URL
    let archive: URL

    init(
        name: String = "MyApp",
        dSYMs: [String] = ["MyApp.app.dSYM"],
        applicationProperties: [String: Any]? = [
            "ApplicationPath": "Applications/MyApp.app",
            "CFBundleShortVersionString": "1.2.0",
            "CFBundleVersion": "42",
        ]
    ) throws {
        root = FileManager.default.temporaryDirectory
            .appending(component: "debris-archive-tests-\(UUID().uuidString)")
        archive = root.appending(component: "\(name).xcarchive")
        let fileManager = FileManager.default
        try fileManager.createDirectory(
            at: archive.appending(component: "Products/Applications/\(name).app"),
            withIntermediateDirectories: true)
        try fileManager.createDirectory(at: archive.appending(component: "dSYMs"), withIntermediateDirectories: true)
        for dSYM in dSYMs {
            try fileManager.createDirectory(
                at: archive.appending(component: "dSYMs/\(dSYM)"), withIntermediateDirectories: true)
        }
        var plist: [String: Any] = ["ArchiveVersion": 2, "Name": name]
        if let applicationProperties {
            plist["ApplicationProperties"] = applicationProperties
        }
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: archive.appending(component: "Info.plist"))
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

@Suite struct XcodeArchiveTests {
    @Test func readsEveryDSYMAndTheAppsVersion() throws {
        let fixture = try ArchiveFixture(dSYMs: ["Widgets.appex.dSYM", "MyApp.app.dSYM", "Kit.framework.dSYM"])
        defer { fixture.remove() }

        let archive = try XcodeArchive(path: fixture.archive.path)

        #expect(archive.dSYMPaths.map { URL(fileURLWithPath: $0).lastPathComponent } == [
            "Kit.framework.dSYM", "MyApp.app.dSYM", "Widgets.appex.dSYM",
        ])
        #expect(archive.dSYMPaths.allSatisfy { $0.hasPrefix(fixture.archive.path + "/dSYMs/") })
        #expect(archive.appVersion == "1.2.0")
        #expect(archive.buildNumber == "42")
    }

    @Test func aTrailingSlashIsTheSameArchive() throws {
        let fixture = try ArchiveFixture()
        defer { fixture.remove() }

        #expect(XcodeArchive.isArchive(fixture.archive.path + "/"))
        let archive = try XcodeArchive(path: fixture.archive.path + "/")
        #expect(archive.dSYMPaths == [fixture.archive.path + "/dSYMs/MyApp.app.dSYM"])
    }

    @Test func onlyDSYMBundlesAreTaken() throws {
        let fixture = try ArchiveFixture(dSYMs: ["MyApp.app.dSYM", ".DS_Store", "notes"])
        defer { fixture.remove() }

        #expect(try XcodeArchive(path: fixture.archive.path).dSYMPaths.count == 1)
    }

    @Test func anArchiveWithoutDSYMsIsRefused() throws {
        let fixture = try ArchiveFixture(dSYMs: [])
        defer { fixture.remove() }

        let error = #expect(throws: ExtractionError.self) {
            try XcodeArchive(path: fixture.archive.path)
        }
        #expect(error?.description.contains("dwarf-with-dsym") == true)
    }

    @Test func aMissingArchiveIsRefused() {
        #expect(throws: ExtractionError.self) {
            try XcodeArchive(path: "/nonexistent/MyApp.xcarchive")
        }
    }

    @Test func anArchiveWithoutAnAppHasNoVersion() throws {
        let fixture = try ArchiveFixture(applicationProperties: nil)
        defer { fixture.remove() }

        let archive = try XcodeArchive(path: fixture.archive.path)
        #expect(archive.appVersion == nil)
        #expect(archive.buildNumber == nil)
    }

    @Test func emptyVersionStringsCountAsMissing() throws {
        let fixture = try ArchiveFixture(applicationProperties: [
            "CFBundleShortVersionString": "", "CFBundleVersion": "7",
        ])
        defer { fixture.remove() }

        let archive = try XcodeArchive(path: fixture.archive.path)
        #expect(archive.appVersion == nil)
        #expect(archive.buildNumber == "7")
    }
}

@Suite struct ResolvedInputsTests {
    private func options(_ arguments: [String]) throws -> CommandLineOptions {
        try CommandLineOptions.parse(arguments + ["--output", "out.json"], environment: [:])
    }

    @Test func anArchiveNeedsNoVersionFlags() throws {
        let fixture = try ArchiveFixture()
        defer { fixture.remove() }

        let parsed = try options([fixture.archive.path])
        #expect(parsed.appVersion == nil)
        #expect(parsed.buildNumber == nil)

        let inputs = try parsed.resolvedInputs()
        #expect(inputs.paths == [fixture.archive.path + "/dSYMs/MyApp.app.dSYM"])
        #expect(inputs.appVersion == "1.2.0")
        #expect(inputs.buildNumber == "42")
        #expect(inputs.archives.count == 1)
    }

    @Test func flagsOverrideTheArchive() throws {
        let fixture = try ArchiveFixture()
        defer { fixture.remove() }

        let inputs = try options([fixture.archive.path, "--build-number", "43"]).resolvedInputs()
        #expect(inputs.appVersion == "1.2.0")
        #expect(inputs.buildNumber == "43")
    }

    @Test func otherInputsKeepTheirPlaceAfterTheArchive() throws {
        let fixture = try ArchiveFixture()
        defer { fixture.remove() }

        let inputs = try options([fixture.archive.path, "Extra.dSYM"]).resolvedInputs()
        #expect(inputs.paths == [fixture.archive.path + "/dSYMs/MyApp.app.dSYM", "Extra.dSYM"])
        #expect(inputs.appVersion == "1.2.0")
    }

    @Test func archivesThatAgreeShareTheirVersion() throws {
        let iOS = try ArchiveFixture(name: "MyApp-iOS")
        let macOS = try ArchiveFixture(name: "MyApp-macOS")
        defer {
            iOS.remove()
            macOS.remove()
        }

        let inputs = try options([iOS.archive.path, macOS.archive.path]).resolvedInputs()
        #expect(inputs.paths.count == 2)
        #expect(inputs.appVersion == "1.2.0")
        #expect(inputs.buildNumber == "42")
    }

    @Test func archivesThatDisagreeAreRefusedUnlessAFlagSettlesIt() throws {
        let old = try ArchiveFixture(name: "Old")
        let new = try ArchiveFixture(name: "New", applicationProperties: [
            "CFBundleShortVersionString": "1.3.0", "CFBundleVersion": "42",
        ])
        defer {
            old.remove()
            new.remove()
        }

        let error = #expect(throws: CommandLineOptions.UsageError.self) {
            try options([old.archive.path, new.archive.path]).resolvedInputs()
        }
        #expect(error?.description.contains("1.2.0, 1.3.0") == true)

        let inputs = try options([old.archive.path, new.archive.path, "--app-version", "1.3.0"]).resolvedInputs()
        #expect(inputs.appVersion == "1.3.0")
    }

    @Test func anArchiveWithoutAnAppNeedsTheFlags() throws {
        let fixture = try ArchiveFixture(applicationProperties: nil)
        defer { fixture.remove() }

        let error = #expect(throws: CommandLineOptions.UsageError.self) {
            try options([fixture.archive.path]).resolvedInputs()
        }
        #expect(error?.description.contains("--app-version") == true)

        let inputs = try options([fixture.archive.path, "--app-version", "2.0", "--build-number", "9"])
            .resolvedInputs()
        #expect(inputs.appVersion == "2.0")
        #expect(inputs.buildNumber == "9")
    }

    @Test(arguments: ["Kit", "Kit.framework", "Kit.framework.dSYM"])
    func excludeLeavesADSYMOutByAnyOfItsNames(name: String) throws {
        let fixture = try ArchiveFixture(dSYMs: ["MyApp.app.dSYM", "Kit.framework.dSYM", "Widgets.appex.dSYM"])
        defer { fixture.remove() }

        let inputs = try options([fixture.archive.path, "--exclude", name]).resolvedInputs()
        #expect(inputs.paths.map { URL(fileURLWithPath: $0).lastPathComponent } == [
            "MyApp.app.dSYM", "Widgets.appex.dSYM",
        ])
        #expect(inputs.excluded == [fixture.archive.path + "/dSYMs/Kit.framework.dSYM"])
        #expect(inputs.unmatchedExcludes.isEmpty)
    }

    @Test func excludeIsRepeatableAndReportsNamesThatMatchNothing() throws {
        let fixture = try ArchiveFixture(dSYMs: ["MyApp.app.dSYM", "Kit.framework.dSYM", "Widgets.appex.dSYM"])
        defer { fixture.remove() }

        let inputs = try options([
            fixture.archive.path, "--exclude", "Kit", "--exclude", "Widgets", "--exclude", "Gone", "--exclude", "Gone",
        ]).resolvedInputs()
        #expect(inputs.paths == [fixture.archive.path + "/dSYMs/MyApp.app.dSYM"])
        #expect(inputs.excluded.count == 2)
        #expect(inputs.unmatchedExcludes == ["Gone"])
    }

    @Test func excludeMatchesWholeNamesOnly() throws {
        let fixture = try ArchiveFixture(dSYMs: ["MyApp.app.dSYM", "MyAppKit.framework.dSYM"])
        defer { fixture.remove() }

        let inputs = try options([fixture.archive.path, "--exclude", "MyApp"]).resolvedInputs()
        #expect(inputs.paths == [fixture.archive.path + "/dSYMs/MyAppKit.framework.dSYM"])
    }

    @Test func excludingEverythingIsAnError() throws {
        let fixture = try ArchiveFixture()
        defer { fixture.remove() }

        #expect(throws: CommandLineOptions.UsageError.self) {
            try options([fixture.archive.path, "--exclude", "MyApp"]).resolvedInputs()
        }
    }

    @Test func excludeAppliesToInputsGivenDirectly() throws {
        let inputs = try options([
            "build/MyApp.app.dSYM/Contents/Resources/DWARF/MyApp", "build/Kit.framework.dSYM",
            "--app-version", "1.0", "--build-number", "1", "--exclude", "MyApp",
        ]).resolvedInputs()
        #expect(inputs.paths == ["build/Kit.framework.dSYM"])
    }

    @Test(arguments: [
        ["App.dSYM", "--build-number", "1"],
        ["App.dSYM", "--app-version", "1.0"],
    ])
    func withoutAnArchiveBothFlagsAreRequired(arguments: [String]) {
        #expect(throws: CommandLineOptions.UsageError.self) {
            try options(arguments)
        }
    }
}
