import Foundation

/// An Xcode archive (`.xcarchive`), as `xcodebuild archive` and the
/// Organizer write it: the dSYMs in its `dSYMs/` folder (the app's and each
/// embedded framework's and extension's), and the app's version and build
/// number from the `ApplicationProperties` in its `Info.plist`. Those are
/// the `CFBundleShortVersionString` and `CFBundleVersion` that MetricKit
/// reports as `applicationVersion` and `applicationBuildVersion`.
///
/// The archive's `Products/` are never read: their binaries are stripped.
public struct XcodeArchive: Equatable, Sendable {
    public let path: String
    /// Sorted, so a run is repeatable.
    public let dSYMPaths: [String]
    /// Nil when the archive holds no app, such as a framework's archive.
    public let appVersion: String?
    public let buildNumber: String?

    public static func isArchive(_ path: String) -> Bool {
        trimmingSlash(path).hasSuffix(".xcarchive")
    }

    public init(path: String) throws {
        let fileManager = FileManager.default
        let root = URL(fileURLWithPath: Self.trimmingSlash(path), isDirectory: true)
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ExtractionError("no such archive: \(path)")
        }

        let dSYMs = root.appending(component: "dSYMs", directoryHint: .isDirectory)
        let names = (try? fileManager.contentsOfDirectory(atPath: dSYMs.path)) ?? []
        let dSYMPaths = names.filter { $0.hasSuffix(".dSYM") }.sorted().map { dSYMs.appending(component: $0).path }
        guard dSYMPaths.isEmpty == false else {
            throw ExtractionError(
                "\(path) has no dSYMs. Set Debug Information Format to \"DWARF with dSYM File\" "
                    + "(DEBUG_INFORMATION_FORMAT = dwarf-with-dsym) for the configuration you archive."
            )
        }

        let properties = Self.applicationProperties(in: root.appending(component: "Info.plist"))
        self.path = path
        self.dSYMPaths = dSYMPaths
        self.appVersion = properties["CFBundleShortVersionString"]
        self.buildNumber = properties["CFBundleVersion"]
    }

    /// The archive's non-empty `ApplicationProperties` strings; empty when
    /// there is no readable `Info.plist` or it describes no app.
    private static func applicationProperties(in infoPlist: URL) -> [String: String] {
        guard
            let data = try? Data(contentsOf: infoPlist),
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            let properties = plist["ApplicationProperties"] as? [String: Any]
        else { return [:] }
        return properties.compactMapValues { value in
            guard let string = value as? String, string.isEmpty == false else { return nil }
            return string
        }
    }

    private static func trimmingSlash(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}

/// What `debris-symbols` extracts: its inputs with each archive replaced by
/// the archive's dSYMs, less any `--exclude`d, and the version and build
/// number every map is uploaded under.
public struct ResolvedInputs: Equatable, Sendable {
    public var paths: [String]
    public var appVersion: String
    public var buildNumber: String
    public var archives: [XcodeArchive]
    /// The inputs `--exclude` left out.
    public var excluded: [String] = []
    /// `--exclude` names that matched no input: likely a typo, or a
    /// framework the app no longer ships.
    public var unmatchedExcludes: [String] = []

    /// The names `--exclude` matches an input by: its file name, that name
    /// without `.dSYM`, and without its product extension too. So
    /// `Kit.framework.dSYM` answers to `Kit.framework.dSYM`, `Kit.framework`
    /// and `Kit`, and a build phase's `MyApp.app.dSYM/Contents/Resources/DWARF/MyApp`
    /// to `MyApp`.
    public static func excludableNames(of path: String) -> Set<String> {
        var name = URL(fileURLWithPath: path).lastPathComponent
        var names: Set<String> = [name]
        if name.hasSuffix(".dSYM") {
            name = String(name.dropLast(".dSYM".count))
            names.insert(name)
        }
        let stem = (name as NSString).deletingPathExtension
        if stem.isEmpty == false {
            names.insert(stem)
        }
        return names
    }
}

extension CommandLineOptions {
    /// Expands archives and settles the version and build number: the flags
    /// when given, otherwise the archives', which must agree.
    public func resolvedInputs() throws -> ResolvedInputs {
        var paths: [String] = []
        var archives: [XcodeArchive] = []
        for input in inputs {
            if XcodeArchive.isArchive(input) {
                let archive = try XcodeArchive(path: input)
                archives.append(archive)
                paths += archive.dSYMPaths
            } else {
                paths.append(input)
            }
        }

        var excluded: [String] = []
        var matched: Set<String> = []
        if excludes.isEmpty == false {
            let excludeSet = Set(excludes)
            paths = paths.filter { path in
                let hits = ResolvedInputs.excludableNames(of: path).intersection(excludeSet)
                guard hits.isEmpty else {
                    excluded.append(path)
                    matched.formUnion(hits)
                    return false
                }
                return true
            }
            guard paths.isEmpty == false else {
                throw UsageError(description: "--exclude left nothing to upload")
            }
        }
        var unmatched: [String] = []
        for name in excludes where matched.contains(name) == false && unmatched.contains(name) == false {
            unmatched.append(name)
        }

        return ResolvedInputs(
            paths: paths,
            appVersion: try Self.setting(
                appVersion, from: archives, \.appVersion,
                flag: "--app-version", plistKey: "CFBundleShortVersionString"
            ),
            buildNumber: try Self.setting(
                buildNumber, from: archives, \.buildNumber,
                flag: "--build-number", plistKey: "CFBundleVersion"
            ),
            archives: archives,
            excluded: excluded,
            unmatchedExcludes: unmatched
        )
    }

    private static func setting(
        _ flagValue: String?,
        from archives: [XcodeArchive],
        _ keyPath: KeyPath<XcodeArchive, String?>,
        flag: String,
        plistKey: String
    ) throws -> String {
        if let flagValue { return flagValue }
        guard archives.isEmpty == false else {
            throw UsageError(description: "\(flag) is required unless an input is an .xcarchive")
        }
        if let bare = archives.first(where: { $0[keyPath: keyPath] == nil }) {
            throw UsageError(description:
                "\(bare.path) has no ApplicationProperties.\(plistKey) in its Info.plist "
                    + "(is it an app's archive?); pass \(flag)")
        }
        let values = Set(archives.compactMap { $0[keyPath: keyPath] })
        guard values.count == 1, let value = values.first else {
            throw UsageError(description:
                "the archives disagree on \(plistKey) (\(values.sorted().joined(separator: ", "))); "
                    + "upload them separately, or pass \(flag)")
        }
        return value
    }
}
