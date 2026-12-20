// SPDX-License-Identifier: Apache-2.0
import Cocoa

@main struct DiscoveryTests {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        func app(_ name: String, _ version: String, _ identifier: String, in directory: URL) throws {
            let contents = directory.appendingPathComponent(name + ".app/Contents")
            try fm.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
            let info = ["CFBundleIdentifier": identifier, "CFBundleName": name, "CFBundleShortVersionString": version, "CFBundleExecutable":"editor", "CFBundlePackageType":"APPL"]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
            let executable = contents.appendingPathComponent("MacOS/editor")
            try Data("#!/bin/sh\n".utf8).write(to: executable)
            try fm.setAttributes([.posixPermissions:0o755], ofItemAtPath: executable.path)
        }
        let standard = root.appendingPathComponent("Applications")
        let custom = root.appendingPathComponent("Custom")
        try app("ChemDraw 9", "9.0", "com.cambridgesoft.ChemDraw", in: standard)
        try app("ChemDraw 22", "22.0", "com.perkinelmer.ChemDraw.22", in: standard)
        try app("ChemDraw 30", "30.2", "com.revvity.ChemDraw.30", in: custom)
        try app("Unrelated", "99", "example.Other", in: standard)
        try app("ChemDraw 99 Windows", "99.0", "com.parallels.winapp.ChemDraw.exe", in: standard)
        try app("ChemDraw VMware", "99.1", "com.vmware.proxyApp.ChemDraw", in: standard)
        try app("ChemDraw Add-in for Mac", "100", "com.chemdraw_addin.mac", in: standard)
        try app("ChemDraw Preview", "100", "com.revvity.ChemDraw.QuickLook", in: custom)
        let customApp = custom.appendingPathComponent("ChemDraw 30.app")
        let alias = custom.appendingPathComponent("ChemDraw Alias.app")
        try fm.createSymbolicLink(at: alias, withDestinationURL: customApp)
        let found = ChemDrawApplication.installed(roots: [standard]) {
            [customApp, alias, standard.appendingPathComponent("ChemDraw 22.app"),
             custom.appendingPathComponent("ChemDraw Preview.app"), custom.appendingPathComponent("Removed.app")]
        }
        precondition(found.map(\.version) == ["30.2", "22.0", "9.0"], "Numeric version ordering or discovery failed")
        precondition(found.first?.path.hasSuffix("ChemDraw 30.app") == true)
        precondition(ChemDrawApplication.installed(roots: [root.appendingPathComponent("missing")]) { [] }.isEmpty)
        precondition(ChemDrawApplication.inspect(standard.appendingPathComponent("ChemDraw 99 Windows.app")) == nil)

        var setup = ChemDrawInstallationCheck()
        var available: [ChemDrawApplication] = []
        var scans = 0
        func discover() -> [ChemDrawApplication] { scans += 1; return available }
        precondition(!setup.hasInstallation(force: false, now: 0, discover: discover))
        available = [found[0]]
        precondition(!setup.hasInstallation(force: false, now: 2, discover: discover) && scans == 1)
        precondition(setup.hasInstallation(force: false, now: 15, discover: discover) && scans == 2)
        precondition(setup.hasInstallation(force: false, now: 31, discover: discover) && scans == 2)
        precondition(setup.hasInstallation(force: true, now: 31, discover: discover) && scans == 2)
        try fm.removeItem(at: customApp)
        available = []
        precondition(!setup.hasInstallation(force: false, now: 32, discover: discover) && scans == 3)
        available = [found[1]]
        precondition(setup.hasInstallation(force: true, now: 33, discover: discover) && scans == 4)
        var absent = ChemDrawInstallationCheck()
        available = []; scans = 0
        for second in 0...120 { _ = absent.hasInstallation(force:false, now:Double(second), discover:discover) }
        precondition(scans == 4,"Absent ChemDraw must back off to one scan a minute")
        print("Passed: standard and registered ChemDraw discovery, numeric ordering, bundle validation, and setup caching")
    }
}
