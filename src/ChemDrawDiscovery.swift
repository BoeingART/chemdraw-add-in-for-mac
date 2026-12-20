// SPDX-License-Identifier: Apache-2.0
import Cocoa
import UniformTypeIdentifiers

struct ChemDrawApplication: Codable, Equatable {
    private static let publishers = ["cambridgesoft", "camsoft", "perkinelmer", "revvity"]
    private static let bundlePattern = #"(?i)^com\.(?:\#(publishers.joined(separator: "|")))\.chemdraw(?:\.\d+)*$"#

    let path: String
    let bundle: String
    let version: String

    static func inspect(_ url: URL) -> ChemDrawApplication? {
        guard url.pathExtension.lowercased() == "app",
              let app = Bundle(url: url), let identifier = app.bundleIdentifier,
              app.executableURL.map({ FileManager.default.isExecutableFile(atPath: $0.path) }) == true else { return nil }
        // A Windows application shared by Parallels also has an .app wrapper
        // named ChemDraw. Only the native editor's publisher identifiers qualify;
        // display names also match this add-in, launchers and preview helpers.
        guard identifier.range(of: bundlePattern, options: .regularExpression) != nil else { return nil }
        let version = app.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? app.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        return ChemDrawApplication(path: url.resolvingSymlinksInPath().path, bundle: identifier, version: version)
    }

    static func sorted(_ applications: [ChemDrawApplication]) -> [ChemDrawApplication] {
        applications.sorted {
            let order = $0.version.compare($1.version, options: [.numeric, .caseInsensitive])
            return order == .orderedSame ? $0.path < $1.path : order == .orderedDescending
        }
    }

    private static func registeredURLs() -> [URL] {
        let workspace = NSWorkspace.shared
        let knownApps = publishers.flatMap {
            workspace.urlsForApplications(withBundleIdentifier: "com.\($0).ChemDraw")
        }
        // Native CDX handlers also cover versioned bundle IDs in custom locations.
        let documentHandlers = UTType.types(tag: "cdx", tagClass: .filenameExtension, conformingTo: nil)
            .flatMap { workspace.urlsForApplications(toOpen: $0) }
        return knownApps + documentHandlers
    }

    static func installed(roots: [URL]? = nil, registeredURLs: () -> [URL] = { ChemDrawApplication.registeredURLs() }) -> [ChemDrawApplication] {
        let fm = FileManager.default
        var paths = Set(registeredURLs().map(\.path))
        for root in roots ?? [URL(fileURLWithPath: "/Applications"), fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications")] {
            guard let files = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let url as URL in files where url.pathExtension.lowercased() == "app" { paths.insert(url.path) }
        }
        var seen = Set<String>()
        return sorted(paths.compactMap { inspect(URL(fileURLWithPath: $0)) }.filter { seen.insert($0.path).inserted })
    }
}

struct ChemDrawInstallationCheck {
    private var applicationPath: String?
    private var nextRetry: TimeInterval = 0
    private var retryDelay: TimeInterval = 15

    mutating func hasInstallation(force: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime,
                                  discover: () -> [ChemDrawApplication] = { ChemDrawApplication.installed() }) -> Bool {
        if let applicationPath {
            if ChemDrawApplication.inspect(URL(fileURLWithPath: applicationPath)) != nil { return true }
        } else if !force && now < nextRetry {
            return false
        }
        applicationPath = discover().first?.path
        nextRetry = now + retryDelay
        retryDelay = applicationPath == nil ? min(60,retryDelay * 2) : 15
        return applicationPath != nil
    }
}
