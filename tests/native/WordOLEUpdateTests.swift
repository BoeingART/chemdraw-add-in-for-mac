// SPDX-License-Identifier: Apache-2.0
import Cocoa

// Explicit live acceptance using disposable Word documents.
private final class WordWindowObserver {
    private let baseline: Set<UInt32>
    private let lock = NSLock()
    private var appeared = Set<UInt32>()
    private let queue = DispatchQueue(label:"word-update-window-observer")
    private let timer: DispatchSourceTimer
    private static func windows(onScreen: Bool = true) -> Set<UInt32> {
        let options: CGWindowListOption = onScreen ? [.optionOnScreenOnly,.excludeDesktopElements] : [.optionAll,.excludeDesktopElements]
        let windows = CGWindowListCopyWindowInfo(options,kCGNullWindowID) as? [[String:Any]] ?? []
        return Set(windows.compactMap { w in
            guard w[kCGWindowLayer as String] as? Int == 0,
                  (w[kCGWindowOwnerName as String] as? String)?.lowercased().contains("word") == true else { return nil }
            return (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value
        })
    }
    init() {
        // Include existing off-screen windows. A development-only transport
        // closed just before observation may still be retiring from the server.
        baseline = Self.windows(onScreen:false)
        timer = DispatchSource.makeTimerSource(queue:queue)
        timer.schedule(deadline:.now(),repeating:.milliseconds(2))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let newlyVisible = Self.windows().subtracting(self.baseline)
            self.lock.lock(); self.appeared.formUnion(newlyVisible); self.lock.unlock()
        }
        timer.resume()
    }
    func stop() -> Set<UInt32> {
        timer.cancel()
        queue.sync {}
        lock.lock(); defer { lock.unlock() }
        return appeared
    }
    deinit { timer.cancel() }
}

private final class WordUpdateAutomation: NativeAutomation {
    private var windowObserver: WordWindowObserver?
    private var scratchReferences = Set<String>()
    private(set) var visibleUpdateWindows = Set<UInt32>()

    var grantSeconds: TimeInterval = 0
    var expectedTransportWidth: Double?
    var fault: String?
    var checkBody: (() throws -> Void)?
    private var usesNativeCache: Bool { ProcessInfo.processInfo.environment["CFM_WORD_TEST_NATIVE_CACHE"] == "1" }

    override func oleTransportDirectory(_ host: String) throws -> URL {
        if usesNativeCache { return try super.oleTransportDirectory(host) }
        return root.appendingPathComponent("build/word-update-acceptance/transports")
    }

    override func office(_ action: String, _ host: String, _ arguments: [String] = []) throws -> String {
        if !usesNativeCache, host == "word", ["ole-import-stage", "ole-update-stage"].contains(action) {
            let path = arguments[action == "ole-import-stage" ? 5 : 4], started = Date()
            // Grant Word this development URL before timing its import. The
            // installed helper writes directly into Word's own cache instead.
            try command(monitor, ["--open-document-background", OfficeHost.word.bundle, path])
            let width: String?
            do {
                width = action == "ole-update-stage" ? try script("""
                tell application id "com.microsoft.Word" to return width of inline shape 1 of document (item 1 of argv)
                """, [URL(fileURLWithPath:path).lastPathComponent]) : nil
            } catch {
                _ = try? super.office("ole-transport-close", host, [path])
                throw error
            }
            _ = try super.office("ole-transport-close", host, [path])
            if let width, let expectedTransportWidth {
                let points = Double(width.replacingOccurrences(of:",",with:"."))
                try require(abs((points ?? 0) - expectedTransportWidth) <= 0.5, "Word imported the replacement DOCX at \(width) pt, expected \(expectedTransportWidth) pt")
            }
            grantSeconds += Date().timeIntervalSince(started)
        }
        if host == "word", action == "ole-update-stage" {
            scratchReferences.insert("cfm-document:"+arguments.last!)
            windowObserver = WordWindowObserver()
        }
        let result = try super.office(action, host, arguments)
        if host == "word", action == "ole-update-release", let observer = windowObserver {
            let appeared = observer.stop(); windowObserver = nil
            visibleUpdateWindows.formUnion(appeared)
            if let reference = arguments.first { scratchReferences.remove(String(reference.prefix(while:{ $0 != "|" }))) }
            print("VISIBLE WORD UPDATE WINDOWS", appeared.sorted())
        }
        if host == "word", ["ole-update-stage", "ole-update-replace", "ole-update-restore"].contains(action) {
            try checkBody?()
            if fault == action { fault = nil; NSPasteboard.general.clearContents() }
        }
        return result
    }

    func closeTestScratchDocuments() {
        _ = windowObserver?.stop(); windowObserver = nil
        for reference in scratchReferences { _ = try? super.office("ole-update-release", "word", [reference]) }
    }
}

@main struct WordOLEUpdateTests {
    static func main() {
        setbuf(stdout, nil)
        do { try run() }
        catch { fputs("FAIL \(error.localizedDescription)\n", stderr); exit(1) }
    }

    static func run() throws {
        if CommandLine.arguments.dropFirst() == ["--corner-drag"] {
            try verifyCornerDrag()
            return
        }
        try require(CommandLine.arguments.count == 3, "Use <first.cdx> <second.cdx> with two different valid CDX sources")
        let sources = try CommandLine.arguments.dropFirst().map { try Data(contentsOf:URL(fileURLWithPath:$0)) }
        for source in sources { try validateSource(source) }
        try require(sources[0] != sources[1], "Choose different saved revisions")
        let root = URL(fileURLWithPath:FileManager.default.currentDirectoryPath)
        let automation = WordUpdateAutomation(root:root)
        defer { automation.closeTestScratchDocuments() }
        let bridge = NativeBridge(root:root.appendingPathComponent("build/word-update-acceptance/"+UUID().uuidString), automation:automation)
        let name = try automation.script("""
        tell application id "com.microsoft.Word"
            set d to make new document
            set content of text object of d to "Before" & return & "After" & return
            activate object d
            select (create range d start 7 end 7)
            return name of d
        end tell
        """, [])
        defer { _ = try? automation.script("tell application id \"com.microsoft.Word\" to close document \(appleQuote(name)) saving no", []) }
        let paste = bridge.work.appendingPathComponent("paste")
        try FileManager.default.createDirectory(at:paste, withIntermediateDirectories:true)
        try sources[0].write(to:paste.appendingPathComponent("source.cdx"))
        try bridge.paste("word", snapshot:paste)
        let document = try automation.office("context", "word", [UUID().uuidString.lowercased()])
        let tag = try automation.script("tell application id \"com.microsoft.Word\" to return alternative text of inline shape 1 of document \(appleQuote(name))", [])
        let id = try objectID(tag)
        _ = try automation.office("activate", "word", [document,id])
        try bridge.paste("word", snapshot:paste)
        // Small figures expose an incorrectly sized temporary import and its
        // layout jump more clearly than the default 320-point insertion size.
        _ = try automation.script("""
        tell application id "com.microsoft.Word"
            set d to document \(appleQuote(name))
            repeat with pictureIndex from 1 to count inline shapes of d
                set pic to inline shape pictureIndex of d
                set aspect to (height of pic) / (width of pic)
                set lock aspect ratio of pic to false
                set width of pic to 96
                set height of pic to 96 * aspect
                set lock aspect ratio of pic to true
            end repeat
        end tell
        """, [])
        try bridge.begin("word", tag:tag, reference:document)
        automation.expectedTransportWidth = 96
        let session = bridge.session!, path = URL(fileURLWithPath:session.path)
        defer { try? automation.closeWithoutActivation(path) }
        let body = try wordBody(automation, name:name)
        let documentCount = try automation.script("tell application id \"com.microsoft.Word\" to return count documents", [])
        var samples = [[String:Any]]()
        for i in 0..<6 {
            if i == 3 { _ = try automation.script("tell application id \"com.microsoft.Word\" to set track revisions of document \(appleQuote(name)) to true", []) }
            let source = sources[(i+1)%2]
            try source.write(to:path, options:.atomic)
            automation.grantSeconds = 0
            let started = Date()
            try bridge.save(SavedDrawingChange(id:id, path:path.path, source:source))
            let elapsed = Date().timeIntervalSince(started)
            let object = try automation.captureOLE(document, target:id, host:"word")
            try require(try CompoundFile(object).chemdrawSource() == source, "Word update changed native source")
            try require(try wordBody(automation, name:name) == body, "Word update changed text, object count or field count")
            try require(try automation.script("tell application id \"com.microsoft.Word\" to return count documents", []) == documentCount, "Hidden Word scratch document leaked")
            try require(try automation.isOpen(path), "Save closed the ChemDraw editor")
            try require(automation.visibleUpdateWindows.isEmpty, "A temporary Word staging window became visible during save")
            _ = try automation.script("""
            tell application id "com.microsoft.Word"
                set d to document \(appleQuote(name))
                repeat with pictureIndex from 1 to count inline shapes of d
                    set pic to inline shape pictureIndex of d
                    if width of pic < 95.95 or width of pic > 96.05 then error "Word update changed a figure's display width"
                    if not (lock aspect ratio of pic) then error "Word update lost the figure's aspect-ratio lock"
                end repeat
                if saved of d then error "The helper saved the Word test document"
                if (track revisions of d) is not \(i >= 3 ? "true" : "false") then error "Word update changed revision tracking"
            end tell
            """, [])
            let sample: [String:Any] = ["sample":i+1, "seconds":elapsed,
                "development_grant_seconds":automation.grantSeconds, "transaction_seconds":elapsed-automation.grantSeconds]
            samples.append(sample); print("TIMING", sample)
        }
        print("PASS six saves retained text, two small OLE figures, dimensions, revision tracking and the editor without surfacing a temporary Word window")

        // Fail both before and after the single original-range assignment.
        // Inspect the visible document between phases as well as after rollback.
        automation.checkBody = { try require(try wordBody(automation, name:name) == body, "A transient object entered the visible Word document") }
        let before = try automation.captureOLE(document, target:id, host:"word")
        let original = try CompoundFile(before), previews = try original.rootStreams().filter { $0.key.hasPrefix("\u{2}OlePres") }
        for phase in ["ole-update-stage", "ole-update-replace"] {
            automation.fault = phase
            try sources[1].write(to:path, options:.atomic)
            var failed = false
            do { try bridge.save(SavedDrawingChange(id:id, path:path.path, source:sources[1])) }
            catch { failed = true; print("EXPECTED FAILURE", phase, error.localizedDescription) }
            try require(failed, "Injected readback failure did not fail the transaction")
            let restored = try CompoundFile(automation.captureOLE(document, target:id, host:"word"))
            try require(try restored.chemdrawSource() == original.chemdrawSource(), "Readback failure lost original OLE source")
            let restoredStreams = try restored.rootStreams()
            for (name,index) in previews {
                guard let restoredIndex = restoredStreams[name] else { throw ChemOfficeError("Rollback lost original OLE preview") }
                try require(try original.read(index) == restored.read(restoredIndex), "Rollback altered original OLE preview")
            }
            try require(try Data(contentsOf:path) == sources[1] && bridge.session?.id == id && automation.isOpen(path), "Readback failure lost the pending edit")
            try require(try automation.script("tell application id \"com.microsoft.Word\" to return count documents", []) == documentCount, "Rollback leaked a hidden document")
            try require(automation.visibleUpdateWindows.isEmpty, "A temporary Word window became visible during rollback")
            print("PASS", phase, "failure retained original source, preview, body, draft and editor")
        }
        automation.checkBody = nil

        // Opening a second document with the same stable ID must invalidate a
        // cached list/index before any source is copied or updated.
        let duplicate = try automation.script("""
        tell application id "com.microsoft.Word"
            set d to make new document
            make new custom document property at d with properties {name:"ChemOfficeDocumentID", value:\(appleQuote(String(document.dropFirst("cfm-document:".count)))), document property type:string, link to content:false}
            return name of d
        end tell
        """, [])
        do {
            try require(try automation.office("document-status", "word", [document]) == "ambiguous", "A new copy reused a stale Word document hint")
            var rejected = false
            do { _ = try automation.captureOLE(document, target:id, host:"word") } catch { rejected = true }
            try require(rejected, "Ambiguous Word source was copied")
        } catch {
            _ = try? automation.script("tell application id \"com.microsoft.Word\" to close document \(appleQuote(duplicate)) saving no", [])
            throw error
        }
        _ = try automation.script("tell application id \"com.microsoft.Word\" to close document \(appleQuote(duplicate)) saving no", [])
        try require(try automation.office("document-status", "word", [document]) == "open", "Word document hint did not recover")
        print("PASS changed document list invalidated the hint and rejected an ambiguous identity")
        let report: [String:Any] = ["word_version":Bundle(path:"/Applications/Microsoft Word.app")?.infoDictionary?["CFBundleShortVersionString"] ?? "unknown",
            "chemdraw_version":try automation.application().version, "samples":samples,
            "scope":"bridge.save render, OLE source checks, original-range assignment and verification; development file-access preparation recorded separately"]
        let reportPath = bridge.work.deletingLastPathComponent().appendingPathComponent("timings.json")
        try JSONSerialization.data(withJSONObject:report, options:[.prettyPrinted,.sortedKeys]).write(to:reportPath)
        print("PASS Word OLE update acceptance; timings:", reportPath.path)
    }

    // Interactive path for Word's corner handles and ChemDraw's native save.
    // Run zsh scripts/test-word-ole-update.sh --corner-drag in a terminal.
    private static func verifyCornerDrag() throws {
        let root = URL(fileURLWithPath:FileManager.default.currentDirectoryPath)
        let automation = WordUpdateAutomation(root:root)
        defer { automation.closeTestScratchDocuments() }
        let id = UUID().uuidString.lowercased()
        let bridge = NativeBridge(root:root.appendingPathComponent("build/word-update-acceptance/"+id),automation:automation)
        try bridge.prepare()
        let fixture = root.appendingPathComponent("tests/fixtures/clipboard-ethanol.cdx")
        let source = try Data(contentsOf:fixture), marker = try figureMarker(id,source:source)
        let preview = bridge.work.appendingPathComponent("original.png")
        try automation.savedSnapshot(fixture,preview)
        let vector = try Data(contentsOf:preview.deletingPathExtension().appendingPathExtension("svg"))
        let object = try ChemDrawOLE.create(source:source,preview:Data(contentsOf:preview))
        let file = bridge.work.appendingPathComponent("Corner-drag-"+id+".docx")
        try ChemDrawOLE.wordTransport(object:object,vector:vector,marker:marker).write(to:file)
        try command(automation.monitor,["--open-document",OfficeHost.word.bundle,file.path])
        defer { _ = try? automation.office("ole-transport-close","word",[file.path]) }
        _ = try automation.office("activate","word",[file.path,id])
        func displayWidth() throws -> Double {
            let fields = try automation.office("inspect","word",[file.path,id]).components(separatedBy:"\t")
            guard fields.count == 3, let width = Double(fields[1].replacingOccurrences(of:",",with:".")), width > 0 else {
                throw ChemOfficeError("Word did not return the displayed width")
            }
            return width
        }
        let initial = try displayWidth()
        print("Drag a corner of the selected test OLE inward in Word, release it, then press Return here.")
        _ = readLine()
        let resized = try displayWidth()
        try require(resized < initial - 1,"The test OLE was not shrunk in Word")
        automation.expectedTransportWidth = resized
        try bridge.begin("word",tag:marker,reference:file.path)
        guard let session = bridge.session else { throw ChemOfficeError("Missing ChemDraw test session") }
        let path = URL(fileURLWithPath:session.path)
        defer { try? automation.closeWithoutActivation(path) }
        let delivered = DispatchSemaphore(value:0)
        var saved: SavedDrawingChange?
        let watcher = NativeSavedChanges(state:bridge.state) { change in
            guard saved == nil else { return }
            saved = change
            delivered.signal()
        }
        watcher.start()
        print("Word resized from \(initial) to \(resized) pt. Edit the test drawing in ChemDraw and press Command-S.")
        let result = delivered.wait(timeout:.now()+180)
        watcher.stop()
        try require(result == .success,"Timed out waiting for a native ChemDraw save")
        guard let saved, saved.source != source else { throw ChemOfficeError("The edit did not change the source") }
        try bridge.save(saved)
        let final = try displayWidth()
        try require(abs(final - resized) <= 0.5,"Updated Word OLE measured \(final) pt, expected \(resized) pt")
        try require(try CompoundFile(automation.captureOLE(session.document,target:id,host:"word")).chemdrawSource() == saved.source,"Word did not receive the edited CDX")
        print("PASS corner drag and native ChemDraw save: Word width \(resized) -> \(final) pt")
    }

    private static func wordBody(_ automation: NativeAutomation, name: String) throws -> String {
        try automation.script("""
        tell application id "com.microsoft.Word"
            set d to document \(appleQuote(name))
            if (count inline shapes of d) is not 2 then error "Expected exactly two Word OLE objects"
            repeat with pictureIndex from 1 to (count inline shapes of d)
                set pic to inline shape pictureIndex of d
                if inline shape type of pic is not inline shape embedded oleobject then error "Word flattened an OLE to a picture"
            end repeat
            return ((count inline shapes of d) as string) & tab & ((count fields of d) as string) & tab & content of text object of d
        end tell
        """, [])
    }
}
