// SPDX-License-Identifier: Apache-2.0
import Foundation

struct SavedDrawingChange {
    let id: String
    let path: String
    let source: Data
}

// Wait for two identical observations of a complete save, including atomic
// file replacement. Retry a failed revision only after another explicit save.
struct SavedChangeDetector {
    private var sessionKey: String?
    private var candidate: String?
    private var attempted: String?
    var needsConfirmation: Bool { candidate != nil && candidate != attempted }
    mutating func observe(_ state:[String:Any], source:Data?, generation:String) -> SavedDrawingChange? {
        guard let id = state["id"] as? String, let path = state["path"] as? String else {
            sessionKey = nil; candidate = nil; attempted = nil; return nil
        }
        let key = id + ":" + path
        if sessionKey != key { sessionKey = key; candidate = nil; attempted = nil }
        guard state["busy"] as? Bool != true, let source, (try? validateSource(source)) != nil else { candidate = nil; return nil }
        let revision = sha256(source)
        let committed = state["syncedSourceRevision"] as? String
            ?? (state["originalTag"] as? String).flatMap { try? decodeSource($0).source }.map(sha256)
        guard revision != committed else { candidate = nil; return nil }
        let ticket = key + ":" + revision + ":" + generation
        guard candidate == ticket else { candidate = ticket; return nil }
        guard attempted != ticket else { return nil }
        attempted = ticket
        return SavedDrawingChange(id:id,path:path,source:source)
    }
}

// An atomic save replaces the inode. Watch the directory for replacements
// and the drawing itself for in-place writes, including saves from the menu.
private struct FileStamp: Equatable {
    let inode: UInt64
    let size: Int64
    let seconds: Int
    let nanos: Int
    init?(_ path:String) {
        var info = stat()
        guard stat(path,&info) == 0 else { return nil }
        inode = info.st_ino; size = info.st_size
        seconds = info.st_mtimespec.tv_sec; nanos = info.st_mtimespec.tv_nsec
    }
    var generation:String { "\(inode):\(size):\(seconds):\(nanos)" }
}

final class NativeSavedChanges {
    let state: URL
    let onChange: (SavedDrawingChange) -> Void
    private let queue = DispatchQueue(label:"ChemDraw saved drawing observer")
    private var timer: DispatchSourceTimer?
    private var watches = [String:DispatchSourceFileSystemObject]()
    private var pending: DispatchWorkItem?
    private var stateStamp, drawingStamp: FileStamp?
    private var current = [String:Any]()
    private var detector = SavedChangeDetector()
    private let readSource: (URL) throws -> Data
    init(state:URL, readSource:@escaping (URL) throws -> Data = { try Data(contentsOf:$0) },
         onChange:@escaping (SavedDrawingChange)->Void) {
        self.state = state; self.readSource = readSource; self.onChange = onChange
    }
    func start() {
        queue.sync {
            guard timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue:queue)
            // Metadata only. Recover missed notifications and unavailable watches.
            timer.schedule(deadline:.now()+5,repeating:5,leeway:.milliseconds(500))
            timer.setEventHandler { [weak self] in self?.refresh() }
            self.timer = timer; timer.resume()
            refresh()
        }
    }
    func stop() {
        queue.sync {
            timer?.cancel(); timer = nil
            pending?.cancel(); pending = nil
            watches.values.forEach { $0.cancel() }; watches.removeAll()
            stateStamp = nil; drawingStamp = nil; current = [:]; detector = SavedChangeDetector()
        }
    }
    private func watch(_ path:String) {
        guard watches[path] == nil else { return }
        let fd = open(path,O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor:fd,eventMask:[.write,.rename,.delete,.revoke],queue:queue)
        source.setCancelHandler { close(fd) }
        source.setEventHandler { [weak self] in self?.refresh() }
        watches[path] = source
        source.resume()
    }
    private func refresh() {
        guard timer != nil else { return }
        let directory = state.deletingLastPathComponent().path
        watch(directory)
        let stamp = FileStamp(state.path)
        let changed = stamp != stateStamp
        if changed {
            pending?.cancel(); pending = nil
            if let stamp {
                guard let data = try? Data(contentsOf:state),
                      let value = try? JSONSerialization.jsonObject(with:data) as? [String:Any],
                      FileStamp(state.path) == stamp else { return }
                current = value
            } else { current = [:] }
            stateStamp = stamp
        }
        let path = current["path"] as? String
        let folder = path.map { URL(fileURLWithPath:$0).deletingLastPathComponent().path }
        for key in watches.keys where key != directory && key != path && key != folder {
            watches.removeValue(forKey:key)?.cancel()
        }
        guard let path, let folder else {
            drawingStamp = nil; _ = detector.observe(current,source:nil,generation:""); return
        }
        watch(folder)
        let drawing = FileStamp(path)
        if drawing?.inode != drawingStamp?.inode { watches.removeValue(forKey:path)?.cancel() }
        watch(path)
        guard changed || drawing != drawingStamp else { return }
        drawingStamp = drawing
        _ = detector.observe(current,source:nil,generation:"")
        pending?.cancel(); pending = nil
        guard current["busy"] as? Bool != true, let drawing else { return }
        sample(path,drawing)
    }
    private func sample(_ path:String,_ stamp:FileStamp) {
        guard timer != nil, FileStamp(state.path) == stateStamp, FileStamp(path) == stamp,
              let source = try? readSource(URL(fileURLWithPath:path)),
              FileStamp(path) == stamp, FileStamp(state.path) == stateStamp else {
            // A writer may still own the file. Retry via the next event or fallback.
            drawingStamp = nil
            return
        }
        if let change = detector.observe(current,source:source,generation:stamp.generation) { onChange(change) }
        if detector.needsConfirmation {
            let check = DispatchWorkItem { [weak self] in self?.sample(path,stamp) }
            pending = check
            queue.asyncAfter(deadline:.now()+0.1,execute:check)
        }
    }
}
