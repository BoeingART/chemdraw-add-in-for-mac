// SPDX-License-Identifier: Apache-2.0
import Cocoa

struct EditingSession: Codable {
    var host: String, document: String, id: String, path: String, originalTag: String
    var windowTitle: String, chemBundle: String, busy: Bool
    var chemApplication: ChemDrawApplication?
    var syncedSourceRevision: String? = nil
    var previewWindowTitle: String? = nil
    var powerPointSlideID: Int? = nil
}
class NativeBridge {
    let root: URL, work: URL, home: URL
    let automation: ChemistryAutomation
    var session: EditingSession?
    var editingOpen = false
    private var missingDocumentSession: String?
    // A missing document still needs a prompt second observation. While no
    // editor is active a retained draft needs only occasional reconciliation.
    var lifecycleInterval: TimeInterval? {
        guard session != nil else { return nil }
        if missingDocumentSession != nil { return 0.5 }
        return editingOpen ? 3 : 12
    }
    var state: URL { work.appendingPathComponent("monitor-state.json") }
    lazy var verify: (String,String,String,Data,Data) throws -> [String:Any] = { [unowned self] in try self.verifyOpenFigure($0,host:$1,id:$2,source:$3,expected:$4) }
    var savedFigure: (String,String,String) throws -> SavedFigure = { try readSavedFigure($0,host:$1,id:$2) }
    init(root:URL, automation:ChemistryAutomation, home:URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.root = root; self.home = home; self.work = NativePaths.work(root:root,home:home); self.automation = automation
    }
    func prepare() throws {
        try FileManager.default.createDirectory(at:work,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:work.path)
    }
    func record(_ event:String, _ details:[String:Any] = [:]) {
        var entry = details; entry["time"] = Date().timeIntervalSince1970; entry["event"] = event
        guard let data = try? JSONSerialization.data(withJSONObject:entry,options:[.sortedKeys]) else { return }
        let line = data + Data([10]); FileHandle.standardOutput.write(line)
        let log = work.appendingPathComponent("events.jsonl")
        if !FileManager.default.fileExists(atPath:log.path) { FileManager.default.createFile(atPath:log.path,contents:nil) }
        if let handle = try? FileHandle(forWritingTo:log) { defer { try? handle.close() }; _ = try? handle.seekToEnd(); try? handle.write(contentsOf:line) }
    }
    func writeState(_ value:[String:Any]? = nil) throws {
        try prepare()
        let data = try value.map { try JSONSerialization.data(withJSONObject:$0) } ?? session.map { try JSONEncoder().encode($0) } ?? Data("{}".utf8)
        try data.write(to:state,options:.atomic)
        if value == nil, let session { try data.write(to:URL(fileURLWithPath:session.path).deletingLastPathComponent().appendingPathComponent("session.json"),options:.atomic) }
    }
    func restore() throws {
        try prepare()
        if FileManager.default.fileExists(atPath:state.path) {
            let data = try Data(contentsOf:state)
            let object = try JSONSerialization.jsonObject(with:data) as? [String:Any]
            if object?["path"] != nil {
                let previous = try JSONDecoder().decode(EditingSession.self,from:data)
                if FileManager.default.fileExists(atPath:previous.path) {
                    session = previous; session?.busy = false
                    if let app = previous.chemApplication { automation.useApplication(app) }
                    let app = try automation.application()
                    session?.chemApplication = app; session?.chemBundle = app.bundle
                    record("session_resumed",["drawing_id":previous.id])
                }
            }
        }
        try writeState()
    }
    func cacheFigure(_ svg:Data) throws -> String {
        let envelope = try readCarrier(svg), decoded = try decodeSource(envelope)
        let marker = try figureMarker(decoded.id,source:decoded.source)
        let target = work.appendingPathComponent("figures/\(decoded.id)/\(sha256(decoded.source)).svg")
        try FileManager.default.createDirectory(at:target.deletingLastPathComponent(),withIntermediateDirectories:true)
        try svg.write(to:target,options:.atomic)
        return marker
    }
    func payload(_ host:String, _ document:String, _ id:String, marker:String? = nil, location:String? = nil) throws -> String {
        if automation.supportsNativeOLE(in:host) {
            if host == "powerpoint" {
                // Capture classifies and reads the same indexed object in one
                // Office request. Pictures continue through their carrier path.
                if let object = try automation.captureEditableOLE(document,target:location ?? id,host:host) {
                    return try encodeSource(CompoundFile(object).chemdrawSource(),id:id)
                }
            } else if ["ole","group"].contains(try automation.office("ole-kind",host,[document,id])) {
                return try encodeSource(CompoundFile(automation.captureOLE(document,target:id,host:host)).chemdrawSource(),id:id)
            }
        }
        let tag = try marker ?? automation.office("payload",host,[document,id])
        if tag.hasPrefix("CFM1:") || tag.hasPrefix("CFM2:") { return tag }
        try require(try objectID(tag) == id,L("native.128"))
        let revision = try figureRevision(tag)
        if let revision {
            let cached = work.appendingPathComponent("figures/\(id)/\(revision).svg")
            if FileManager.default.fileExists(atPath:cached.path) {
                let envelope = try readCarrier(Data(contentsOf:cached)), decoded = try decodeSource(envelope)
                try require(decoded.id == id && sha256(decoded.source) == revision,L("native.129"))
                return envelope
            }
        }
        let path = document.hasPrefix("/") ? document : try automation.office("path",host,[document])
        try require(path.hasPrefix("/"),L("native.130"))
        let saved = try savedFigure(path,host,id)
        if let revision { try require(sha256(saved.source) == revision,L("native.131")) }
        if (try? readCarrier(saved.preview)) != nil { _ = try cacheFigure(saved.preview) }
        return saved.tag
    }
    func verifyOpenFigure(_ document:String, host:String, id:String, source:Data, expected:Data) throws -> [String:Any] {
        if let evidence = try automation.verifiedOLETransfer(document,id:id,source:source,expected:expected,host:host) { return evidence }
        let fields = try automation.office("inspect",host,[document,id]).components(separatedBy:"\t")
        try require(fields.count == 3,L("native.132"))
        let envelope = try payload(host,document,id,marker:fields[0])
        try require(try decodeSource(envelope).source == source,L("native.133"))
        guard let width = Double(fields[1].replacingOccurrences(of:",",with:".")),
              let height = Double(fields[2].replacingOccurrences(of:",",with:".")), width > 0, height > 0,
              let bitmap = NSBitmapImageRep(data:expected), bitmap.pixelsWide > 0, bitmap.pixelsHigh > 0 else { throw ChemOfficeError(L("native.134")) }
        var aspect = Double(bitmap.pixelsHigh)/Double(bitmap.pixelsWide)
        if let revision = try figureRevision(fields[0]) {
            aspect = try svgAspect(Data(contentsOf:work.appendingPathComponent("figures/\(id)/\(revision).svg")))
        }
        try require(abs((height/width)/aspect-1) <= 0.005,L("native.135"))
        return ["verification":"open-document","source_bytes":source.count,"source_revision_verified":true,"display_size_points":[width,height]]
    }
    func officePreview(_ host:String, _ svg:Data) throws -> URL {
        let directory = try NativePaths.officePreviews(host,home:home)
        // Office caches imported images by path. Each revision needs a new URL
        // or a successful replacement can still display the previous artwork.
        let target = directory.appendingPathComponent("office-preview-\(sha256(svg)).svg")
        do {
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
            try svg.write(to:target,options:.atomic)
        } catch {
            throw ChemOfficeError(L("native.136",directory.path,error.localizedDescription))
        }
        return target
    }
    func paste(_ host:String, snapshot:URL) throws {
        defer { if let app = session?.chemApplication { automation.useApplication(app) } }
        // A paste creates an independent drawing. Keep an open edit attached to
        // its original target, and retain a closed edit before clearing it.
        if let previous = session {
            editingOpen = try automation.isOpen(URL(fileURLWithPath:previous.path))
            if !editingOpen { try archiveSession(previous) }
        }
        let document = try automation.office("context",host,[UUID().uuidString.lowercased()])
        try require(document.hasPrefix("cfm-document:") || (document.hasPrefix("/") && FileManager.default.fileExists(atPath:document)),L("native.137"))
        var pasteState = session.flatMap { try? JSONSerialization.jsonObject(with:JSONEncoder().encode($0)) as? [String:Any] } ?? [:]
        pasteState["pasteBusyBundle"] = NativePaths.officeBundles[host] ?? ""
        pasteState["busy"] = true
        try writeState(pasteState)
        defer { try? writeState() }
        let sourcePath = snapshot.appendingPathComponent("source.cdx"), capturedPath = snapshot.appendingPathComponent("carrier.svg")
        let source: Data
        if FileManager.default.fileExists(atPath:sourcePath.path) { source = try Data(contentsOf:sourcePath); try validateSource(source) }
        else { source = try decodeSource(readCarrier(Data(contentsOf:capturedPath))).source }
        let id = UUID().uuidString.lowercased(), vectorPath = snapshot.appendingPathComponent("native.svg")
        let vector: Data
        if FileManager.default.fileExists(atPath:capturedPath.path), try hasVectors(xml(Data(contentsOf:capturedPath))) { vector = try Data(contentsOf:capturedPath) }
        else {
            let path = snapshot.appendingPathComponent(source.starts(with:Data("VjCD0100".utf8)) ? "render.cdx" : "render.cdxml")
            try source.write(to:path); try automation.renderVector(path,vectorPath); vector = try Data(contentsOf:vectorPath)
        }
        try vector.write(to:vectorPath)
        let expected = try renderPNG(vector), carrier = try createCarrier(source,id:id,vector:vector)
        try expected.write(to:snapshot.appendingPathComponent("preview.png"))
        try carrier.svg.write(to:snapshot.appendingPathComponent("figure.svg"))
        let marker = try cacheFigure(carrier.svg)
        if automation.supportsNativeOLE(in:host) && automation.supportsNativeOLEWrite && source.starts(with:Data("VjCD0100".utf8)) {
            let object = try ChemDrawOLE.create(source:source,preview:expected)
            try automation.transferOLE("ole-insert",arguments:[document,id,marker,String(try svgAspect(carrier.svg))],object:object,vector:vector,host:host)
        } else {
            let preview = try officePreview(host,carrier.svg)
            _ = try automation.office("insert",host,[preview.path,marker,id,document,String(try svgAspect(carrier.svg))])
        }
        let evidence = try verify(document,host,id,source,expected)
        try JSONSerialization.data(withJSONObject:evidence,options:[.prettyPrinted,.sortedKeys]).write(to:snapshot.appendingPathComponent("verification.json"))
        record("pasted",["host":host,"document":document,"drawing_id":id,"source_sha256":sha256(source),"portable_carrier":true])
    }
    func archiveSession(_ previous:EditingSession) throws {
        let path = URL(fileURLWithPath:previous.path)
        let recovery = work.appendingPathComponent("recovery/\(previous.id)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at:recovery,withIntermediateDirectories:true)
        try FileManager.default.copyItem(at:path,to:recovery.appendingPathComponent(path.lastPathComponent))
        try JSONEncoder().encode(previous).write(to:recovery.appendingPathComponent("session.json"))
        record("closed_session_retained",["drawing_id":previous.id,"recovery":recovery.path])
        session = nil; editingOpen = false; try writeState()
    }
    func begin(_ host:String, tag selection:String, reference:String? = nil) throws {
        var tag = selection
        var reference = reference
        if host == "powerpoint", selection.hasPrefix("ChemOffice OLE Selection:"),
           selection.contains(":at:"), selection.contains("ChemOffice Drawing:") {
            let target = try reference ?? automation.office("reference",host,[])
            reference = target
            let resolved = try automation.office("ole-resolve",host,[target,selection])
            // PowerPoint can append a suffix to a pasted name. Treat a malformed
            // marker as an unclaimed OLE object and verify the embedded source.
            if resolved.hasPrefix("ChemOffice Drawing:"), (try? objectID(resolved)) != nil {
                tag = resolved
            }
        }
        let rawOLE = automation.supportsNativeOLE(in:host) && tag.hasPrefix("ChemOffice OLE Selection:")
        // Classify before assigning document/shape markers or disturbing an
        // existing draft. Foreign OLE objects keep Office's native activation.
        var originalOLE: Data?
        var capturedSource: Data?
        let document: String
        if rawOLE {
            let target = try reference ?? automation.office("reference",host,[])
            let object = try automation.captureOLE(target,target:tag,host:host)
            capturedSource = try CompoundFile(object).chemdrawSource(); originalOLE = object
            document = try automation.office("context",host,[UUID().uuidString.lowercased(),target])
        } else { document = try automation.office("context",host,[UUID().uuidString.lowercased()]+(reference.map { [$0] } ?? [])) }
        let requestedID = rawOLE ? UUID().uuidString.lowercased() : try objectID(tag)
        _ = try reconcileDocumentLifecycle(confirmImmediately:true)
        if let previous = session {
            let path = URL(fileURLWithPath:previous.path)
            if previous.host == host && previous.document == document && previous.id == requestedID {
                if let app = previous.chemApplication { automation.useApplication(app) }
                try automation.open(path); editingOpen = true; record("edit_resumed",["host":host,"drawing_id":requestedID,"document":document]); return
            }
            if try automation.isOpen(path) {
                try automation.open(path); throw ChemOfficeError(L("native.138"))
            }
            try archiveSession(previous)
        }
        let envelope: String
        if rawOLE {
            let source = capturedSource!
            envelope = try encodeSource(source,id:requestedID)
            _ = try automation.office("ole-claim",host,[document,tag,figureMarker(requestedID,source:source)])
        } else {
            envelope = tag.hasPrefix("CFM1:") || tag.hasPrefix("CFM2:") ? tag : try payload(host,document,requestedID,location:tag == selection ? nil : selection)
        }
        let decoded = try decodeSource(envelope)
        try require(decoded.id == requestedID,L("native.139"))
        let app = try automation.preferredApplication()
        let directory = work.appendingPathComponent("sessions/"+decoded.id)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        let ext = decoded.source.starts(with:Data("VjCD0100".utf8)) ? "cdx" : "cdxml"
        let path = directory.appendingPathComponent("CFM-\(decoded.id).\(ext)")
        try decoded.source.write(to:path)
        try decoded.source.write(to:directory.appendingPathComponent("original."+ext))
        if let originalOLE { try originalOLE.write(to:directory.appendingPathComponent("original.ole")) }
        session = EditingSession(host:host,document:document,id:decoded.id,path:path.path,originalTag:envelope,windowTitle:path.lastPathComponent,chemBundle:app.bundle,busy:false,chemApplication:app)
        if host == "powerpoint", selection.hasPrefix("ChemOffice OLE Selection:") {
            let parts = selection.split(separator:":",maxSplits:4)
            if parts.count == 5 && parts[2] == "at" { session?.powerPointSlideID = Int(parts[1]) }
        }
        session?.syncedSourceRevision = sha256(decoded.source)
        try writeState()
        try automation.open(path)
        editingOpen = true
        record("opened",["host":host,"document":document,"drawing_id":decoded.id,"entry":rawOLE ? "native-ole" : "managed","source_bytes":decoded.source.count,"chem_version":app.version,"chem_path":app.path])
    }
    func finish(_ gesture:String) throws {
        while try synchronize(gesture,closing:true,savedSource:nil) { /* Flush a newer native save made during export. */ }
    }
    @discardableResult func reconcileDocumentLifecycle(confirmImmediately:Bool = false) throws -> Bool {
        guard var current = session, !current.busy else { missingDocumentSession = nil; return false }
        let key = current.host + ":" + current.document + ":" + current.id + ":" + current.path
        let status: String
        do { status = try automation.office("document-status",current.host,[current.document]) }
        catch { missingDocumentSession = nil; throw error }
        guard status == "closed" else {
            missingDocumentSession = nil
            try require(["open","ambiguous"].contains(status),L("native.140"))
            return false
        }
        // Two periodic observations avoid closing for a transient enumeration
        // change. An explicit save/close can act on the current closed result.
        guard confirmImmediately || missingDocumentSession == key else { missingDocumentSession = key; return false }
        missingDocumentSession = nil
        current.busy = true; session = current; try writeState()
        do {
            if let app = current.chemApplication { automation.useApplication(app) }
            let path = URL(fileURLWithPath:current.path)
            if try automation.isOpen(path) {
                _ = try automation.saveDetachedSource(path)
                try automation.closeWithoutActivation(path)
            }
            editingOpen = false
            current.busy = false; current.previewWindowTitle = nil
            try archiveSession(current)
            record("office_document_closed",["host":current.host,"document":current.document,"drawing_id":current.id])
            return true
        } catch {
            current.busy = false; current.previewWindowTitle = nil; session = current
            try writeState(); throw error
        }
    }
    func save(_ change:SavedDrawingChange) throws {
        guard let current = session, current.id == change.id, current.path == change.path else { return }
        if let app = current.chemApplication { automation.useApplication(app) }
        if try !automation.isOpen(URL(fileURLWithPath:current.path)) {
            // Native menu/AX closes can finish before the saved-file debounce.
            // Read the final file, rather than an older queued save snapshot.
            if editingOpen { try finish("document-save-close") }
            return
        }
        try validateSource(change.source)
        if current.syncedSourceRevision == sha256(change.source) { return }
        try synchronize("document-save",closing:false,savedSource:change.source)
        _ = try reconcileEditorLifecycle()
    }
    @discardableResult func reconcileEditorLifecycle() throws -> Bool {
        // Restored/retained drafts are not live edits and stay available for
        // explicit reopening. Only finish an editor observed open this run.
        guard let current = session, editingOpen, !current.busy else { return false }
        if let app = current.chemApplication { automation.useApplication(app) }
        guard try !automation.isOpen(URL(fileURLWithPath:current.path)) else { return false }
        try finish("document-closed")
        return true
    }
    private func closeSavedEditor(_ path:URL,source:Data) throws -> Bool {
        if try automation.isOpen(path) { try automation.close(path); return true }
        // A native save and close may have completed during this export.
        return try Data(contentsOf:path) == source
    }
    @discardableResult private func synchronize(_ gesture:String,closing:Bool,savedSource:Data?) throws -> Bool {
        if try reconcileDocumentLifecycle(confirmImmediately:true) { return false }
        guard var current = session else { return false }
        if current.syncedSourceRevision == nil { current.syncedSourceRevision = try sha256(decodeSource(current.originalTag).source) }
        current.busy = true; session = current; try writeState()
        let path = URL(fileURLWithPath:current.path), directory = path.deletingLastPathComponent()
        let image = directory.appendingPathComponent("preview-\(UUID().uuidString).png")
        do {
            if let app = current.chemApplication { automation.useApplication(app) }
            let source: Data
            if let savedSource { source = savedSource }
            else if try automation.isOpen(path) { source = try automation.saveSource(path) }
            else { source = try Data(contentsOf:path) }
            try validateSource(source)
            if automation.supportsNativeOLE(in:current.host), !automation.supportsNativeOLEWrite,
               try automation.office("ole-kind",current.host,[current.document,current.id]) == "ole",
               current.syncedSourceRevision != sha256(source) {
                throw ChemOfficeError(L("ole.writeDisabled"))
            }
            if closing && current.syncedSourceRevision == sha256(source) {
                if try !closeSavedEditor(path,source:source) {
                    current.busy = false; session = current; try writeState()
                    return true
                }
                editingOpen = false
                _ = try automation.activateOffice(current.host,current.document,current.id)
                session = nil; try writeState()
                record("closed_synced",["host":current.host,"drawing_id":current.id,"gesture":gesture])
                return false
            }
            let snapshot = directory.appendingPathComponent("saved-\(UUID().uuidString)").appendingPathExtension(path.pathExtension)
            try source.write(to:snapshot,options:.atomic)
            try automation.savedSnapshot(snapshot,image)
            try require(try Data(contentsOf:snapshot) == source,L("native.141"))
            let expected = try Data(contentsOf:image)
            try require(expected.starts(with:[137,80,78,71,13,10,26,10]),L("native.142"))
            let newTag = try encodeSource(source,id:current.id)
            let nativeOLE = automation.supportsNativeOLE(in:current.host) && automation.supportsNativeOLEWrite && source.starts(with:Data("VjCD0100".utf8))
            let original: Data?
            if nativeOLE, current.host == "powerpoint", let slideID = current.powerPointSlideID {
                original = try automation.capturePowerPointUpdate(current.document,target:current.id,slideID:slideID)
            } else {
                original = nativeOLE ? try automation.captureEditableOLE(current.document,target:current.id,host:current.host) : nil
            }
            let oldTag = try original.map { try encodeSource(CompoundFile($0).chemdrawSource(),id:current.id) }
                ?? payload(current.host,current.document,current.id)
            try require(oldTag == current.originalTag || oldTag == newTag,L("native.143"))
            let vector = try Data(contentsOf:image.deletingPathExtension().appendingPathExtension("svg"))
            let carrier = try createCarrier(source,id:current.id,vector:vector)
            try carrier.svg.write(to:directory.appendingPathComponent("figure-\(UUID().uuidString).svg"))
            let marker = try cacheFigure(carrier.svg)
            if nativeOLE {
                let object = try ChemDrawOLE.create(source:source,preview:expected,original:original)
                try automation.transferOLE("ole-update",arguments:[current.document,current.id,marker,String(try svgAspect(carrier.svg))],object:object,vector:vector,host:current.host)
            } else {
                let preview = try officePreview(current.host,carrier.svg)
                _ = try automation.office("update",current.host,[current.document,current.id,preview.path,marker,String(try svgAspect(carrier.svg))])
            }
            current.originalTag = newTag; session = current; try writeState()
            let evidence = try verify(current.document,current.host,current.id,source,expected)
            try JSONSerialization.data(withJSONObject:evidence,options:[.prettyPrinted,.sortedKeys]).write(to:directory.appendingPathComponent("verification.json"))
            try source.write(to:directory.appendingPathComponent(source.starts(with:Data("VjCD0100".utf8)) ? "committed.cdx" : "committed.cdxml"))
            current.syncedSourceRevision = sha256(source)
            if closing {
                if try !closeSavedEditor(path,source:source) {
                    current.busy = false; session = current; try writeState()
                    return true
                }
                editingOpen = false
                let front = try automation.activateOffice(current.host,current.document,current.id)
                record("committed",["host":current.host,"drawing_id":current.id,"gesture":gesture,"source_sha256":sha256(source),"bytes":source.count,"frontmost_app":front])
                session = nil
            } else {
                current.busy = false; session = current; editingOpen = true
                record("saved",["host":current.host,"drawing_id":current.id,"source_sha256":sha256(source),"bytes":source.count])
            }
            try writeState()
        } catch {
            current.busy = false; current.previewWindowTitle = nil; session = current; try writeState()
            // Office may close while the saved snapshot is being rendered or
            // written back. Complete the detached close instead of retrying an
            // update against the vanished document.
            if (try? reconcileDocumentLifecycle(confirmImmediately:true)) == true { return false }
            throw error
        }
        return false
    }
    func handle(_ event:[String:Any]) throws {
        switch event["event"] as? String {
        case "open": try begin(event["host"] as? String ?? "",tag:event["tag"] as? String ?? "",reference:event["reference"] as? String)
        case "edit-selection":
            let host = event["host"] as? String ?? ""
            let reference = host == "powerpoint" ? try automation.office("reference",host,[]) : nil
            let tag = try automation.office(host == "powerpoint" ? "selected-location" : "selected",host,reference.map { [$0] } ?? [])
            try require(!tag.isEmpty,L("native.145"))
            try begin(host,tag:tag,reference:reference)
        case "paste": try paste(event["host"] as? String ?? "",snapshot:URL(fileURLWithPath:event["snapshot"] as? String ?? ""))
        case "close":
            if let id = event["id"] as? String, id != session?.id { return }
            if let path = event["path"] as? String, path != session?.path { return }
            try finish(event["gesture"] as? String ?? "unknown")
        case "save":
            if let id = event["id"] as? String, let path = event["path"] as? String, let source = event["source"] as? Data {
                try save(SavedDrawingChange(id:id,path:path,source:source))
            }
        case "pasteCaptureFailed": throw ChemOfficeError(event["message"] as? String ?? L("native.146"))
        default:
            var details = event; details.removeValue(forKey:"event"); record(event["event"] as? String ?? "unknown",details)
        }
    }
    func createDemo(_ host:String) throws {
        try prepare()
        let source = try Data(contentsOf:root.appendingPathComponent("assets/demo.cdxml")), id = UUID().uuidString.lowercased()
        let path = work.appendingPathComponent("CFM-demo-\(id).cdxml"), image = path.deletingPathExtension().appendingPathExtension("png")
        try source.write(to:path); try automation.open(path); try automation.snapshot(path,image); try automation.close(path)
        let carrier = try createCarrier(source,id:id,vector:Data(contentsOf:image.deletingPathExtension().appendingPathExtension("svg")))
        let output = work.appendingPathComponent("ChemOffice-\(host)-\(id.prefix(8)).\(OfficeHost(rawValue:host)?.documentExtension ?? "docx")")
        _ = try automation.office("demo",host,[officePreview(host,carrier.svg).path,carrier.tag,output.path,id,String(try svgAspect(carrier.svg))])
        _ = try verify(output.path,host,id,source,Data(contentsOf:image))
        record("demo_created",["host":host,"path":output.path,"drawing_id":id])
    }
}
