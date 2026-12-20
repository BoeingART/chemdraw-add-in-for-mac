// SPDX-License-Identifier: Apache-2.0
import Foundation

// Measure the saved-file observer alone. PowerPointLookupLiveTests covers
// the separate end-to-end delay through Office readback.
@main struct SavedChangesPerformance {
    static func main() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at:folder,withIntermediateDirectories:true)
        defer { try? fm.removeItem(at:folder) }
        let file = folder.appendingPathComponent("drawing.cdx")
        let state = folder.appendingPathComponent("monitor-state.json")
        let source = Data("VjCD0100".utf8) + Data(repeating:0,count:1048576 - 8)
        try source.write(to:file)
        try JSONSerialization.data(withJSONObject:["id":"sample","path":file.path,"syncedSourceRevision":sha256(source)]).write(to:state)
        let delivered = DispatchSemaphore(value:0)
        let observer = NativeSavedChanges(state:state) { _ in delivered.signal() }
        observer.start()
        defer { observer.stop() }
        Thread.sleep(forTimeInterval:0.5)
        let cpu = clock()
        Thread.sleep(forTimeInterval:12)
        print("CPU seconds over 12 idle seconds",Double(clock() - cpu) / Double(CLOCKS_PER_SEC))
        var samples = [Double]()
        // Stagger writes so a polling baseline sees multiple timer phases.
        for i in 1...9 {
            Thread.sleep(forTimeInterval:Double(i) * 0.01)
            let start = ProcessInfo.processInfo.systemUptime
            try (source + Data([UInt8(i)])).write(to:file,options:i.isMultiple(of:2) ? [] : .atomic)
            try require(delivered.wait(timeout:.now()+3) == .success,"Missing native save")
            samples.append(1000 * (ProcessInfo.processInfo.systemUptime - start))
        }
        print("Save detection milliseconds",samples,"median",samples.sorted()[samples.count / 2])
    }
}
