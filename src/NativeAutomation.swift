// SPDX-License-Identifier: Apache-2.0
import Cocoa
import Darwin

@discardableResult
func command(_ executable: String, _ arguments: [String] = [], timeout: TimeInterval = 45) throws -> Data {
    let started = Date()
    defer {
        if ProcessInfo.processInfo.environment["CFM_PERFORMANCE_TRACE"] == "1" {
            fputs(String(format:"%.3fs %@ %@\n",Date().timeIntervalSince(started),URL(fileURLWithPath:executable).lastPathComponent,arguments.first == "-e" ? (arguments.dropFirst(3).first ?? "script") : (arguments.first?.hasSuffix(".scpt") == true ? (arguments.dropFirst().first ?? "script") : (arguments.first ?? ""))),stderr)
        }
    }
    let process = Process(), output = Pipe(), errors = Pipe()
    process.executableURL = URL(fileURLWithPath:executable); process.arguments = arguments
    process.standardOutput = output; process.standardError = errors
    let errorData = NSMutableData(), group = DispatchGroup()
    try process.run()
    group.enter()
    DispatchQueue.global().async { errorData.append(errors.fileHandleForReading.readDataToEndOfFile()); group.leave() }
    let timer = DispatchSource.makeTimerSource()
    timer.schedule(deadline:.now()+timeout)
    timer.setEventHandler { if process.isRunning { process.terminate() } }
    timer.resume()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit(); timer.cancel(); group.wait()
    try require(process.terminationStatus == 0, String(data:errorData as Data,encoding:.utf8)?.trimmingCharacters(in:.whitespacesAndNewlines).nilIfEmpty ?? L("native.122",URL(fileURLWithPath:executable).lastPathComponent))
    return data
}
extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
func appleQuote(_ value: String) -> String {
    "\"" + value.replacingOccurrences(of:"\\",with:"\\\\").replacingOccurrences(of:"\"",with:"\\\"").replacingOccurrences(of:"\r",with:"\\r").replacingOccurrences(of:"\n",with:"\\n") + "\""
}
protocol ChemistryAutomation: AnyObject {
    var supportsNativeOLE: Bool { get }
    var supportsNativeOLEWrite: Bool { get }
    func captureOLE(_ document:String, target:String) throws -> Data
    func captureEditableOLE(_ document:String, target:String) throws -> Data?
    func capturePowerPointUpdate(_ document:String, target:String, slideID:Int) throws -> Data?
    func transferOLE(_ action:String, arguments:[String], object:Data, vector:Data) throws
    func verifiedOLETransfer(_ document:String,id:String,source:Data,expected:Data) throws -> [String:Any]?
    func supportsNativeOLE(in host:String) -> Bool
    func captureOLE(_ document:String,target:String,host:String) throws -> Data
    func captureEditableOLE(_ document:String,target:String,host:String) throws -> Data?
    func transferOLE(_ action:String,arguments:[String],object:Data,vector:Data,host:String) throws
    func verifiedOLETransfer(_ document:String,id:String,source:Data,expected:Data,host:String) throws -> [String:Any]?
    func application() throws -> ChemDrawApplication
    func preferredApplication() throws -> ChemDrawApplication
    func useApplication(_ application: ChemDrawApplication)
    func office(_ action:String, _ host:String, _ arguments:[String]) throws -> String
    func open(_ path:URL) throws
    func isOpen(_ path:URL) throws -> Bool
    func saveSource(_ path:URL) throws -> Data
    func saveDetachedSource(_ path:URL) throws -> Data
    func snapshot(_ path:URL, _ image:URL) throws
    func savedSnapshot(_ source:URL, _ image:URL) throws
    func renderVector(_ source:URL, _ vector:URL) throws
    func close(_ path:URL) throws
    func closeWithoutActivation(_ path:URL) throws
    func activateOffice(_ host:String, _ document:String, _ id:String) throws -> String
}
extension ChemistryAutomation {
    var supportsNativeOLE: Bool { false }
    var supportsNativeOLEWrite: Bool { false }
    func captureOLE(_ document:String, target:String) throws -> Data { throw ChemOfficeError(L("ole.unsupported")) }
    func capturePowerPointUpdate(_ document:String, target:String, slideID:Int) throws -> Data? {
        try captureEditableOLE(document,target:target,host:"powerpoint")
    }
    func captureEditableOLE(_ document:String,target:String) throws -> Data? {
        try office("ole-kind","powerpoint",[document,target]) == "ole" ? captureOLE(document,target:target) : nil
    }
    func transferOLE(_ action:String, arguments:[String], object:Data, vector:Data) throws { throw ChemOfficeError(L("ole.unsupported")) }
    func verifiedOLETransfer(_ document:String,id:String,source:Data,expected:Data) throws -> [String:Any]? { nil }
    func supportsNativeOLE(in host:String) -> Bool { supportsNativeOLE }
    func captureOLE(_ document:String,target:String,host:String) throws -> Data { try captureOLE(document,target:target) }
    func captureEditableOLE(_ document:String,target:String,host:String) throws -> Data? {
        try office("ole-kind",host,[document,target]) == "ole" ? captureOLE(document,target:target,host:host) : nil
    }
    func transferOLE(_ action:String,arguments:[String],object:Data,vector:Data,host:String) throws { try transferOLE(action,arguments:arguments,object:object,vector:vector) }
    func verifiedOLETransfer(_ document:String,id:String,source:Data,expected:Data,host:String) throws -> [String:Any]? { try verifiedOLETransfer(document,id:id,source:source,expected:expected) }
    func preferredApplication() throws -> ChemDrawApplication { try application() }
}
class NativeAutomation: ChemistryAutomation {
    var supportsNativeOLE: Bool { true }
    var supportsNativeOLEWrite: Bool { true }
    // Office's internal clipboard references are process pointers. Keep them
    // owned by Office during transfer; restore portable data after the operation.
    private var clipboardDepth = 0
    private var activatedOfficeFocus = false
    private var capturedOLEPreparation: (document:String,target:String,kind:String,fields:[String])?
    private var transferReceipt: (host:String,document:String,id:String,source:Data,fields:[String])?
    private var documentHints = [String:String]()
    private var scriptWorker: NativeAppleScriptWorker?
    private var snapshotPreview: (vector:Data,png:Data)?
    func transportPreview(_ vector:Data) throws -> Data {
        if let preview = snapshotPreview, preview.vector == vector { return preview.png }
        return try renderPNG(vector)
    }
    func withClipboard<T>(restoreFocus:Bool = false,_ body:() throws -> T) rethrows -> T {
        if clipboardDepth > 0 { return try body() }
        clipboardDepth += 1
        defer { clipboardDepth -= 1 }
        activatedOfficeFocus = false
        let board = NSPasteboard.general
        let focused = restoreFocus ? (try? JSONSerialization.jsonObject(with:command(monitor,["--focused"]))) as? [String:String] : nil
        let items = (board.pasteboardItems ?? []).map { item in
            item.types.filter { type in
                !type.rawValue.contains("-Internal-") && type.rawValue != "com.microsoft.DataObject" && !type.rawValue.hasPrefix("com.microsoft.ole.source.")
            }.compactMap { type in item.data(forType:type).map { (type,$0) } }
        }
        defer {
            board.clearContents()
            let restored = items.map { values -> NSPasteboardItem in
                let item = NSPasteboardItem(); for (type,data) in values { item.setData(data,forType:type) }; return item
            }
            board.writeObjects(restored)
            if activatedOfficeFocus, let bundle = focused?["bundle"], let title = focused?["title"], bundle != "com.microsoft.Powerpoint" {
                _ = try? command(monitor,["--activate-window",bundle,title])
            }
        }
        return try body()
    }
    func oleCommand(_ arguments:[String],_ step:String) throws {
        do {
            let output = try command(monitor,arguments)
            if ProcessInfo.processInfo.environment["CFM_OLE_TRACE"] == "1" { fputs(String(decoding:output,as:UTF8.self),stderr) }
        }
        catch { throw ChemOfficeError(L(step,error.localizedDescription)) }
    }
    func captureOLE(_ document:String, target:String) throws -> Data {
        guard let object = try captureEditableOLE(document,target:target) else { throw UnsupportedChemDrawOLE() }
        return object
    }
    func captureEditableOLE(_ document:String,target:String) throws -> Data? {
        try capturePowerPoint(document,target:target,slideHint:nil)
    }
    func capturePowerPointUpdate(_ document:String,target:String,slideID:Int) throws -> Data? {
        try capturePowerPoint(document,target:target,slideHint:slideID)
    }
    private func capturePowerPoint(_ document:String,target:String,slideHint:Int?) throws -> Data? {
        try withClipboard {
            capturedOLEPreparation = nil
            NSPasteboard.general.clearContents()
            do {
                let arguments = [document,target] + (slideHint.map { [String($0)] } ?? [])
                let fields = try office("ole-capture","powerpoint",arguments).components(separatedBy:"\t")
                if fields == ["group"] {
                    let object = try withPowerPointGroupSnapshot(document,target:target) { file,_ in
                        try ChemDrawOLE.singlePowerPointGroupObject(file)
                    }
                    capturedOLEPreparation = (document,target,"group",[])
                    return object
                }
                if fields == ["picture"] { capturedOLEPreparation = nil; return nil }
                try require(fields.count == 6,L("ole.clipboard"))
                capturedOLEPreparation = (document,target,"ole",fields)
            }
            catch let error as UnsupportedChemDrawOLE { throw error }
            catch { throw ChemOfficeError(L("ole.copyFailed",error.localizedDescription)) }
            return try clipboardOLE()
        }
    }
    private func clipboardOLE() throws -> Data {
        guard let object = NSPasteboard.general.data(forType:ChemDrawOLE.objectType) else { throw ChemOfficeError(L("ole.clipboard")) }
        guard object.range(of:Data("ChemDraw.Document.".utf8)) != nil else { throw UnsupportedChemDrawOLE() }
        _ = try CompoundFile(object).chemdrawSource(); return object
    }
    @discardableResult func focusOLEDocument(_ document:String) throws -> String {
        if try office("ole-active","powerpoint",[document]) == "yes" { return "" }
        let title = try office("ole-window","powerpoint",[document])
        activatedOfficeFocus = true
        try oleCommand(["--activate-window",OfficeHost.powerpoint.bundle,title],"ole.focusFailed")
        let deadline = Date().addingTimeInterval(3)
        repeat {
            if try office("ole-active","powerpoint",[document]) == "yes" { return title }
            Thread.sleep(forTimeInterval:0.1)
        } while Date() < deadline
        let path = try office("path","powerpoint",[document])
        if path.hasPrefix("/"), FileManager.default.fileExists(atPath:path) {
            try command(monitor,["--open-document",OfficeHost.powerpoint.bundle,path])
            if try office("ole-active","powerpoint",[document]) == "yes" { return title }
        }
        throw ChemOfficeError(L("ole.selectionInactive"))
    }
    func transferOLE(_ action:String, arguments:[String], object:Data, vector:Data) throws {
        transferReceipt = nil
        try withClipboard(restoreFocus:true) {
            let captured = capturedOLEPreparation
            capturedOLEPreparation = nil
            let matchingCapture = captured?.document == arguments[0] && captured?.target == arguments[1]
            // A native capture already resolved the exact object and its type.
            // Commit performs fresh, document-wide identity checks before any
            // deletion, so a second classification adds no write-back evidence.
            let kind = action == "ole-update" ? try (matchingCapture ? captured!.kind : office("ole-kind","powerpoint",[arguments[0],arguments[1]])) : ""
            if kind == "group" {
                try transferPowerPointGroup(arguments,object:object,vector:vector)
                return
            }
            let preparation:[String]
            if action == "ole-update", matchingCapture { preparation = captured!.fields }
            else {
                try focusOLEDocument(arguments[0])
                preparation = try office(action+"-prepare","powerpoint",arguments).components(separatedBy:"\t")
            }
            try require(preparation.count == 6,L("ole.clipboard"))
            let pending = "CFM_OLE_PENDING:"+UUID().uuidString.lowercased()
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("CFM-OLE-"+UUID().uuidString).appendingPathExtension("pptx")
            var openedTransport = false
            defer {
                if openedTransport { _ = try? office("ole-transport-close","powerpoint",[temporary.path]) }
                try? FileManager.default.removeItem(at:temporary)
            }
            do {
                try ChemDrawOLE.transport(template:root.appendingPathComponent("assets/ole-transport.pptx"),object:object,vector:vector,id:arguments[1],marker:arguments[2],preview:transportPreview(vector)).write(to:temporary,options:.atomic)
                try command(monitor,["--open-document-background",OfficeHost.powerpoint.bundle,temporary.path])
                openedTransport = true
                let destination = try office("ole-transport-copy-close","powerpoint",[temporary.path,arguments[1],arguments[0]])
                openedTransport = false
                if ProcessInfo.processInfo.environment["CFM_OLE_TRACE"] == "1" { fputs("source clipboard: \(NSPasteboard.general.types ?? [])\n",stderr) }
                if destination != "ready" { try focusOLEDocument(arguments[0]) }
                if ProcessInfo.processInfo.environment["CFM_OLE_TRACE"] == "1" { fputs("before paste: \(try office("ole-debug","powerpoint",[]))\n",stderr) }
                let result = try office("ole-paste-stage","powerpoint",arguments+preparation+[pending])
                if ProcessInfo.processInfo.environment["CFM_OLE_TRACE"] == "1" { fputs("after paste: \(try office("ole-debug","powerpoint",[]))\n",stderr) }
                try require(result == "staged",L("ole.clipboard"))
                let actual = try clipboardOLE()
                try require(try CompoundFile(actual).chemdrawSource() == CompoundFile(object).chemdrawSource(),L("ole.clipboard"))
                let fields = try office(action+"-commit","powerpoint",arguments+[pending]).components(separatedBy:"\t")
                try require(fields.count == 3 && fields[0] == arguments[2],L("ole.clipboard"))
                transferReceipt = ("powerpoint",arguments[0],arguments[1],try CompoundFile(actual).chemdrawSource(),fields)
            } catch {
                _ = try? office("ole-discard","powerpoint",[arguments[0],pending])
                throw error
            }
        }
    }
    private func withPowerPointGroupSnapshot<T>(_ document:String,target:String,_ body:(URL,[String]) throws -> T) throws -> T {
        let directory = try oleTransportDirectory("powerpoint")
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        let file = directory.appendingPathComponent("CFM-group-"+UUID().uuidString).appendingPathExtension("pptx")
        defer { try? FileManager.default.removeItem(at:file) }
        try Data(contentsOf:root.appendingPathComponent("assets/ole-transport.pptx")).write(to:file,options:.atomic)
        try command(monitor,["--open-document-background",OfficeHost.powerpoint.bundle,file.path])
        var opened = true
        defer { if opened { _ = try? office("ole-transport-close","powerpoint",[file.path]) } }
        let fields = try office("ole-group-export","powerpoint",[document,target,file.path]).components(separatedBy:"\t")
        opened = false
        try require(fields.count == 6,L("ole.clipboard"))
        return try body(file,fields)
    }
    private func transferPowerPointGroup(_ arguments:[String],object:Data,vector:Data) throws {
        let pending = "CFM_OLE_PENDING:"+UUID().uuidString.lowercased()
        let directory = try oleTransportDirectory("powerpoint")
        let transport = directory.appendingPathComponent("CFM-group-update-"+UUID().uuidString).appendingPathExtension("pptx")
        var openedTransport = false
        defer {
            if openedTransport { _ = try? office("ole-transport-close","powerpoint",[transport.path]) }
            try? FileManager.default.removeItem(at:transport)
        }
        try withPowerPointGroupSnapshot(arguments[0],target:arguments[1]) { snapshot,preparation in
            let source = try CompoundFile(object).chemdrawSource()
            try ChemDrawOLE.powerPointGroupTransport(snapshot,source:source,vector:vector,id:arguments[1],pending:pending).write(to:transport,options:.atomic)
            do {
                try command(monitor,["--open-document-background",OfficeHost.powerpoint.bundle,transport.path])
                openedTransport = true
                _ = try office("ole-transport-copy-close","powerpoint",[transport.path,pending,arguments[0]])
                openedTransport = false
                try focusOLEDocument(arguments[0])
                try require(try office("ole-group-paste-stage","powerpoint",arguments+preparation+[pending]) == "staged",L("ole.clipboard"))
                // Read the pasted copy before deleting the original group.
                // Native structure and visible artwork must both survive import.
                let dimensions = try withPowerPointGroupSnapshot(arguments[0],target:pending) { staged,_ -> [Double] in
                    try require(try CompoundFile(ChemDrawOLE.singlePowerPointGroupObject(staged)).chemdrawSource() == source,L("native.133"))
                    let figure = try readSavedFigure(staged.path,host:"powerpoint",id:arguments[1])
                    _ = try previewAgreement(figure.preview,transportPreview(vector))
                    return figure.dimensions.map { $0/12700 }
                }
                try require(dimensions.count == 2,L("native.134"))
                _ = try office("ole-update-commit","powerpoint",arguments+[pending])
                transferReceipt = ("powerpoint",arguments[0],arguments[1],source,[arguments[2],String(dimensions[0]),String(dimensions[1])])
            } catch {
                _ = try? office("ole-discard","powerpoint",[arguments[0],pending])
                throw error
            }
        }
    }
    func supportsNativeOLE(in host:String) -> Bool { supportsNativeOLE && ["powerpoint","word","excel"].contains(host) }
    func captureOLE(_ document:String,target:String,host:String) throws -> Data {
        guard let object = try captureEditableOLE(document,target:target,host:host) else { throw UnsupportedChemDrawOLE() }
        return object
    }
    func captureEditableOLE(_ document:String,target:String,host:String) throws -> Data? {
        if host == "powerpoint" { return try captureEditableOLE(document,target:target) }
        return try withClipboard {
            NSPasteboard.general.clearContents()
            let result = try office("ole-capture",host,[document,target])
            if result == "picture" { return nil }
            return try clipboardOLE()
        }
    }
    func transferOLE(_ action:String,arguments:[String],object:Data,vector:Data,host:String) throws {
        if host == "powerpoint" { try transferOLE(action,arguments:arguments,object:object,vector:vector); return }
        if host == "excel" { try transferExcelOLE(action,arguments:arguments,object:object,vector:vector); return }
        try require(host == "word",L("ole.unsupported"))
        if action == "ole-update" { try updateWordOLE(arguments,object:object,vector:vector); return }
        transferReceipt = nil
        try withClipboard {
            let pending = "CFM_OLE_PENDING:"+UUID().uuidString.lowercased()
            let anchor = "CFMA_"+UUID().uuidString.replacingOccurrences(of:"-",with:"")
            let bookmark = "CFMT_"+UUID().uuidString.replacingOccurrences(of:"-",with:"")
            let directory = try oleTransportDirectory(host)
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
            let temporary = directory.appendingPathComponent("ole-"+UUID().uuidString).appendingPathExtension("docx")
            defer { try? FileManager.default.removeItem(at:temporary) }
            do {
                let preparation = try office(action+"-prepare",host,arguments+[anchor]).components(separatedBy:"\t")
                try require(preparation.count == 3,L("ole.clipboard"))
                try ChemDrawOLE.wordTransport(object:object,vector:vector,marker:pending,bookmark:bookmark,preview:transportPreview(vector)).write(to:temporary,options:.atomic)
                try require(try office("ole-import-stage",host,arguments+[anchor,temporary.path,bookmark,pending]+preparation) == "staged",L("ole.clipboard"))
                let actual = try clipboardOLE(), source = try CompoundFile(actual).chemdrawSource()
                try require(try source == CompoundFile(object).chemdrawSource(),L("ole.clipboard"))
                let fields = try office(action+"-commit",host,arguments+[pending,anchor,preparation[2]]).components(separatedBy:"\t")
                try require(fields.count == 3 && fields[0] == arguments[2],L("ole.clipboard"))
                transferReceipt = (host,arguments[0],arguments[1],source,fields)
            } catch {
                _ = try? office("ole-discard",host,[arguments[0],pending,anchor]); throw error
            }
        }
    }
    private func updateWordOLE(_ arguments:[String],object:Data,vector:Data) throws {
        transferReceipt = nil
        try withClipboard {
            let pending = "CFM_OLE_PENDING:"+UUID().uuidString.lowercased()
            let scratchID = UUID().uuidString.lowercased()
            var scratch = "cfm-document:"+scratchID
            let bookmark = "CFMT_"+UUID().uuidString.replacingOccurrences(of:"-",with:"")
            let directory = try oleTransportDirectory("word")
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
            let transport = directory.appendingPathComponent("ole-"+UUID().uuidString).appendingPathExtension("docx")
            defer { try? FileManager.default.removeItem(at:transport) }
            let source = try CompoundFile(object).chemdrawSource()
            let target = try office("inspect","word",Array(arguments.prefix(2))).components(separatedBy:"\t")
            guard target.count == 3, let width = Double(target[1].replacingOccurrences(of:",",with:".")),
                  width.isFinite, width > 0 else { throw ChemOfficeError(L("native.134")) }
            // Word may retain the imported VML dimensions across the staged OLE paste.
            try ChemDrawOLE.wordTransport(object:object,vector:vector,marker:pending,bookmark:bookmark,preview:transportPreview(vector),width:width).write(to:transport,options:.atomic)
            var preparation = [String](), staged = false
            do {
                // Stage and size outside the user's document. The hidden Word
                // document also retains a formatted copy of the original OLE.
                preparation = try office("ole-update-stage","word",arguments+[transport.path,bookmark,pending,scratchID]).components(separatedBy:"\t")
                staged = true
                try require(preparation.count == 5,L("ole.clipboard"))
                documentHints["word:"+arguments[0]] = arguments[0]+"|"+preparation[2]+"|"+preparation[4]
                scratch += "|"+preparation[3]+"|"+preparation[4]
                try require(try CompoundFile(clipboardOLE()).chemdrawSource() == source,L("ole.clipboard"))
                let fields = try office("ole-update-replace","word",arguments+[scratch]+Array(preparation.prefix(2))+[pending]).components(separatedBy:"\t")
                try require(fields.count == 3 && fields[0] == arguments[2],L("ole.clipboard"))
                guard let pastedWidth = Double(fields[1].replacingOccurrences(of:",",with:".")),
                      abs(pastedWidth - width) <= 0.5 else { throw ChemOfficeError(L("native.134")) }
                try require(try CompoundFile(clipboardOLE()).chemdrawSource() == source,L("ole.clipboard"))
                NSPasteboard.general.clearContents()
                let hint = try office("ole-update-release","word",[scratch,arguments[0]]).components(separatedBy:"\t")
                if hint.count == 2 { documentHints["word:"+arguments[0]] = arguments[0]+"|"+hint[0]+"|"+hint[1] }
                staged = false
                transferReceipt = ("word",arguments[0],arguments[1],source,fields)
            } catch {
                let failure = error
                if staged {
                    do {
                        _ = try office("ole-update-restore","word",arguments+[scratch]+Array(preparation.prefix(2))+[pending])
                        NSPasteboard.general.clearContents()
                        _ = try office("ole-update-release","word",[scratch,arguments[0]])
                    } catch { throw ChemOfficeError(failure.localizedDescription+"\n"+error.localizedDescription) }
                }
                throw failure
            }
        }
    }
    func oleTransportDirectory(_ host:String) throws -> URL { try NativePaths.officePreviews(host) }
    private func transferExcelOLE(_ action:String,arguments:[String],object:Data,vector:Data) throws {
        transferReceipt = nil
        try withClipboard(restoreFocus:true) {
            let preparation = try office(action+"-prepare","excel",arguments).components(separatedBy:"\t")
            try require(preparation.count == 7,L("ole.clipboard"))
            let pending = "CFM_OLE_PENDING:"+UUID().uuidString.lowercased()
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("CFM-OLE-"+UUID().uuidString).appendingPathExtension("xlsx")
            var opened = false
            defer {
                if opened { _ = try? office("ole-transport-close","excel",[temporary.path]) }
                try? FileManager.default.removeItem(at:temporary)
            }
            do {
                try ChemDrawOLE.excelTransport(object:object,vector:vector,marker:pending,preview:transportPreview(vector)).write(to:temporary,options:.atomic)
                try command(monitor,["--open-document-background",OfficeHost.excel.bundle,temporary.path]); opened = true
                _ = try office("ole-transport-copy-close","excel",[temporary.path,pending]); opened = false
                try require(try CompoundFile(clipboardOLE()).chemdrawSource() == CompoundFile(object).chemdrawSource(),L("ole.clipboard"))
                try require(try office("ole-paste-stage","excel",arguments+preparation+[pending]) == "staged",L("ole.clipboard"))
                let source = try CompoundFile(clipboardOLE()).chemdrawSource()
                try require(try source == CompoundFile(object).chemdrawSource(),L("ole.clipboard"))
                let fields = try office(action+"-commit","excel",arguments+[pending,preparation[6]]).components(separatedBy:"\t")
                try require(fields.count == 3 && fields[0] == arguments[2],L("ole.clipboard"))
                transferReceipt = ("excel",arguments[0],arguments[1],source,fields)
            } catch {
                _ = try? office("ole-discard","excel",[arguments[0],pending]); throw error
            }
        }
    }
    func verifiedOLETransfer(_ document:String,id:String,source:Data,expected:Data) throws -> [String:Any]? {
        try verifiedOLETransfer(document,id:id,source:source,expected:expected,host:"powerpoint")
    }
    func verifiedOLETransfer(_ document:String,id:String,source:Data,expected:Data,host:String) throws -> [String:Any]? {
        guard let receipt = transferReceipt else { return nil }
        transferReceipt = nil
        try require(receipt.host == host && receipt.document == document && receipt.id == id && receipt.source == source,L("native.133"))
        try require(try receipt.fields[0] == figureMarker(id,source:source),L("native.133"))
        guard let width = Double(receipt.fields[1].replacingOccurrences(of:",",with:".")),
              let height = Double(receipt.fields[2].replacingOccurrences(of:",",with:".")), width > 0, height > 0,
              let image = NSBitmapImageRep(data:expected), image.pixelsWide > 0, image.pixelsHigh > 0 else { throw ChemOfficeError(L("native.134")) }
        try require(abs(height/width/(Double(image.pixelsHigh)/Double(image.pixelsWide))-1) <= 0.005,L("native.135"))
        return ["verification":"open-document","source_bytes":source.count,"source_revision_verified":true,"display_size_points":[width,height],"ole_readback":"staged-before-commit"]
    }
    let root: URL
    var selected: ChemDrawApplication?
    private var pdfWorker: WarmPDFRenderer?
    private var pdfWorkerApplication: ChemDrawApplication?
    var monitor: String { root.appendingPathComponent("build/event-monitor").path }
    init(root:URL) { self.root = root }
    func application() throws -> ChemDrawApplication {
        if let selected { return selected }
        guard let found = ChemDrawApplication.installed().first else { throw ChemOfficeError(L("native.123")) }
        selected = found; return found
    }
    func preferredApplication() throws -> ChemDrawApplication {
        if let selected, ChemDrawApplication.inspect(URL(fileURLWithPath:selected.path)) == selected { return selected }
        selected = nil; return try application()
    }
    func useApplication(_ application:ChemDrawApplication) {
        // Recheck persisted session targets as well as fresh discovery. Older
        // sessions may have pinned a Windows integration wrapper by its name.
        selected = ChemDrawApplication.inspect(URL(fileURLWithPath:application.path))
        if let selected, windowlessPDFSDK(selected) != nil { _ = try? warmPDFRenderer(selected) }
    }
    func script(_ body:String, _ arguments:[String], timeout:TimeInterval = 45) throws -> String {
        let data = try executeScript("on run argv\n"+body+"\nend run",arguments,timeout:timeout)
        return String(decoding:data,as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines)
    }
    private func executeScript(_ source:String,_ arguments:[String],timeout:TimeInterval = 45) throws -> Data {
        let localized = NativeLocalization.appleScript(source)
        let cache = NativePaths.work(root:root).appendingPathComponent("automation",isDirectory:true)
        try FileManager.default.createDirectory(at:cache,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let compiled = cache.appendingPathComponent(sha256(Data(localized.utf8))).appendingPathExtension("scpt")
        if !FileManager.default.fileExists(atPath:compiled.path) {
            let pending = cache.appendingPathComponent(UUID().uuidString).appendingPathExtension("scpt")
            defer { try? FileManager.default.removeItem(at:pending) }
            try command("/usr/bin/osacompile",["-o",pending.path,"-e",localized])
            if !FileManager.default.fileExists(atPath:compiled.path) {
                do { try FileManager.default.moveItem(at:pending,to:compiled) }
                catch { if !FileManager.default.fileExists(atPath:compiled.path) { throw error } }
            }
        }
        let executable = root.appendingPathComponent("build/chemoffice")
        // Standalone development adapters can run without a bundled helper.
        // Choose this before executing; a failed mutation is never replayed.
        if ProcessInfo.processInfo.environment["CFM_SCRIPT_BACKEND"] == "process" || !FileManager.default.isExecutableFile(atPath:executable.path) {
            return try command("/usr/bin/osascript",[compiled.path]+arguments,timeout:timeout)
        }
        if scriptWorker?.isRunning != true {
            scriptWorker = try NativeAppleScriptWorker(executable:executable)
        }
        do { return try scriptWorker!.execute(compiled,arguments:arguments,timeout:timeout) }
        catch {
            // A lost reply may follow a committed Office operation. Surface it;
            // never replay a mutation merely because its worker has exited.
            scriptWorker = nil
            throw error
        }
    }
    func office(_ action:String, _ host:String, _ arguments:[String] = []) throws -> String {
        transferReceipt = nil
        if ProcessInfo.processInfo.environment["CFM_OLE_TRACE"] == "1" { fputs("office action: \(action)\n",stderr) }
        try require(OfficeHost(rawValue:host) != nil,L("native.126"))
        if action == "selected", host == "excel", let name = selectedExcelDrawingName() { return name }
        // Query from a fresh AppKit process. The long-lived transaction worker
        // has no application event loop to keep workspace observations current.
        // A failed query is unknown availability, never permission to close an edit.
        if action == "document-status", try !isApplicationRunning(NativePaths.officeBundles[host]!) { return "closed" }
        let adapter = try String(contentsOf:root.appendingPathComponent("office/\(host)/adapter.applescript"),encoding:.utf8)
        let resolved = ["powerpoint","word"].contains(host)
            ? arguments.map { documentHints[host+":"+$0] ?? $0 } : arguments
        let data = try executeScript(adapter,[action]+resolved)
        let result = String(decoding:data,as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines)
        if action == "document-status", ["powerpoint","word"].contains(host), let document = arguments.first {
            let fields = result.split(separator:"\t",maxSplits:2,omittingEmptySubsequences:false).map(String.init)
            documentHints[host+":"+document] = fields.count == 3 && fields[0] == "open" ? document+"|"+fields[1]+"|"+fields[2] : nil
            return fields[0]
        }
        return result
    }
    func open(_ path:URL) throws {
        let app = try application()
        // Restore captured document defaults only for a newly opened editor.
        // Resuming an existing window must keep subsequent unsaved settings.
        let existing = try isOpen(path)
        let settings = try existing ? nil : ChemDrawSourceSettings(Data(contentsOf:path))
        var restore = ""
        if let settings {
            let assignments = settings.numbers.mapValues(String.init).merging(settings.fonts.mapValues(appleQuote)) { _,new in new }
            for property in assignments.keys.sorted() {
                let value = assignments[property]!
                restore += "if \(property) of d is not \(value) then set \(property) of d to \(value)\n"
                restore += "if \(property) of d is not \(value) then error \(appleQuote(L("native.drawingSettings",property)))\n"
            }
        }
        // Load the installed preview SDK while the user starts editing, rather
        // than loading and validating it again after each Command-S.
        if windowlessPDFSDK(app) != nil { _ = try? warmPDFRenderer(app) }
        try command(monitor,["--open-document",app.path,path.path])
        let view = try script("""
        with timeout of 40 seconds
        tell application \(appleQuote(app.path))
            set targetPath to item 1 of argv
            set targetFound to false
            set targetMagnification to 0
            set targetModified to true
            repeat 300 times
                repeat with d in documents
                    try
                        if POSIX path of ((file of d) as alias) is targetPath then
                            set targetFound to true
                            set targetMagnification to magnification of d
                            set targetModified to modified of d
                            exit repeat
                        end if
                    end try
                end repeat
                if targetFound then exit repeat
                delay 0.1
            end repeat
            if not targetFound then error "ChemDraw did not open the managed source"
            \(restore)
            set index of window of d to 1
            activate
            return (targetMagnification as string) & tab & (targetModified as string)
        end tell
        end timeout
        """,[path.path])
        let fields = view.components(separatedBy:"\t")
        if fields.count == 2, fields[1] == "false", let magnification = Double(fields[0]),
           let settings = try? ChemDrawSourceSettings(Data(contentsOf:path)),
           let page = settings.pageBounds, let drawing = settings.drawingBounds, page.contains(drawing) {
            func values(_ rect:CGRect) -> [Double] { [rect.minX,rect.minY,rect.width,rect.height].map(Double.init) }
            let data = try JSONSerialization.data(withJSONObject:["page":values(page),"drawing":values(drawing),"magnification":magnification])
            do { try command(monitor,["--reveal-chemdraw",app.path,path.path,String(decoding:data,as:UTF8.self)]) }
            catch { throw ChemOfficeError(L("native.revealDrawing")) }
        }
    }
    func focus(_ path:URL,application app:ChemDrawApplication) throws {
        for _ in 0..<30 {
            if (try? command(monitor,["--activate-window",app.path,path.lastPathComponent])) != nil,
               let focused = try JSONSerialization.jsonObject(with:command(monitor,["--focused"])) as? [String:String],
               focused["bundle"] == app.bundle && focused["title"] == path.lastPathComponent { return }
            Thread.sleep(forTimeInterval:0.1)
        }
        throw ChemOfficeError(L("native.127"))
    }
    func isOpen(_ path:URL) throws -> Bool {
        let app = try application()
        if try !isApplicationRunning(app.path) { return false }
        return try script("""
        tell application \(appleQuote(app.path))
            repeat with d in documents
                try
                    if POSIX path of ((file of d) as alias) is (item 1 of argv) then return "open"
                end try
            end repeat
            return "closed"
        end tell
        """,[path.path]) == "open"
    }
    func isApplicationRunning(_ identifier:String) throws -> Bool {
        let result = String(decoding:try command(monitor,["--is-running",identifier]),as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines)
        try require(result == "yes" || result == "no",L("native.122","--is-running"))
        return result == "yes"
    }
    func saveSource(_ path:URL) throws -> Data {
        let app = try application()
        try focus(path,application:app)
        _ = try script("""
        tell application \(appleQuote(app.path))
            set targetPath to item 1 of argv
            set matches to {}
            repeat with documentIndex from 1 to (count of documents)
                set candidate to document documentIndex
                try
                    if POSIX path of ((file of candidate) as alias) is targetPath then set end of matches to (documentIndex as integer)
                end try
            end repeat
            if (count matches) is not 1 then error "Expected exactly one managed ChemDraw document"
            set d to document (item 1 of matches)
            do command "chooseSelectionTool_Marquee"
            delay 0.05
            if not (modified of d) then return "unchanged"
            set sourceSaved to false
            repeat 5 times
                if POSIX path of ((file of d) as alias) is not targetPath then error "Managed drawing identity changed before save"
                save d
                if not (modified of d) then
                    set sourceSaved to true
                    exit repeat
                end if
                delay 0.05
            end repeat
            if not sourceSaved then error "ChemDraw still reports unsaved changes"
        end tell
        """,[path.path])
        let source = try Data(contentsOf:path); try validateSource(source)
        return source
    }
    func snapshot(_ path:URL, _ image:URL) throws {
        let source = try saveSource(path)
        let snapshot = image.deletingLastPathComponent().appendingPathComponent("saved-\(UUID().uuidString)").appendingPathExtension(path.pathExtension)
        try source.write(to:snapshot,options:.atomic)
        try savedSnapshot(snapshot,image)
    }
    func saveDetachedSource(_ path:URL) throws -> Data {
        _ = try script("""
        tell application \(appleQuote(try application().path))
            set targetPath to item 1 of argv
            set matches to {}
            repeat with documentIndex from 1 to (count of documents)
                set candidate to document documentIndex
                try
                    if POSIX path of ((file of candidate) as alias) is targetPath then set end of matches to (documentIndex as integer)
                end try
            end repeat
            if (count matches) is not 1 then error "Expected exactly one managed ChemDraw document"
            set d to document (item 1 of matches)
            save d
            if modified of d then error "ChemDraw still reports unsaved changes; draft kept open"
        end tell
        """,[path.path])
        let source = try Data(contentsOf:path); try validateSource(source)
        return source
    }
    func renderVector(_ source:URL, _ vector:URL) throws {
        try exportVector(source,vector,application:preferredApplication())
    }
    func savedSnapshot(_ source:URL, _ image:URL) throws {
        snapshotPreview = nil
        let vector = image.deletingPathExtension().appendingPathExtension("svg")
        try exportVector(source,vector,application:application())
        let data = try Data(contentsOf:vector), png = try renderPNG(data)
        try png.write(to:image)
        snapshotPreview = (data,png)
    }
    func exportVector(_ source:URL, _ vector:URL, application:ChemDrawApplication) throws {
        let fullPaper = try windowlessPDFRenderer(application) == nil && windowlessPDFSDK(application) == nil
        let pdf = try exportPDF(source,application:application)
        let settings = try ChemDrawSourceSettings(Data(contentsOf:source))
        if let pdf { try pdf.write(to:vector.deletingPathExtension().appendingPathExtension("pdf"),options:.atomic) }
        try (pdf.map { try pdfVectorSVG($0,columns:settings.columns,pageMargins:settings.printMargins,fullPaperPages:fullPaper) } ?? blankDrawingSVG()).write(to:vector,options:.atomic)
    }
    func windowlessPDFRenderer(_ application:ChemDrawApplication) throws -> URL? {
        guard let executable = Bundle(url:URL(fileURLWithPath:application.path))?.executableURL else { return nil }
        let binary = try Data(contentsOf:executable,options:.mappedIfSafe)
        // Probe capability rather than assuming a version number. ChemDraw 26
        // builds without this interface continue through the PDF save event.
        guard binary.range(of:Data("/renderpdf:".utf8)) != nil else { return nil }
        return executable
    }
    func exportWindowlessPDF(_ source:URL,renderer:URL) throws -> Data {
        let data = try command(renderer.path,["/renderpdf:"+source.path,"/thumbnail:0"],timeout:20)
        try require(data.starts(with:Data("%PDF-".utf8)) && data.count <= 48*1024*1024,L("native.pdfOutput"))
        try require(CGDataProvider(data:data as CFData).flatMap(CGPDFDocument.init)?.numberOfPages == 1,L("native.pdfOutput"))
        return data
    }
    func windowlessPDFSDK(_ application:ChemDrawApplication) -> URL? {
        let sdk = URL(fileURLWithPath:application.path).appendingPathComponent("Contents/PlugIns/QuickLook.appex/Contents/Frameworks/ChemDrawSDK.framework")
        // This adapter was validated against the 26.x preview component. Its
        // context entry point is not a documented third-party SDK contract.
        guard let bundle = Bundle(url:sdk),
              (bundle.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String)?.hasPrefix("26.") == true,
              bundle.executableURL.map({ FileManager.default.isExecutableFile(atPath:$0.path) }) == true else { return nil }
        return sdk
    }
    func exportSDKPDF(_ source:URL,application:ChemDrawApplication) throws -> Data {
        let worker = try warmPDFRenderer(application)
        let data:Data
        do { data = try worker.render(source) }
        catch { pdfWorker = nil; pdfWorkerApplication = nil; throw error }
        try require(data.starts(with:Data("%PDF-".utf8)) && data.count <= 48*1024*1024,L("native.pdfOutput"))
        return data
    }
    private func warmPDFRenderer(_ application:ChemDrawApplication) throws -> WarmPDFRenderer {
        if let pdfWorker, pdfWorker.isRunning, pdfWorkerApplication == application { return pdfWorker }
        let worker = try WarmPDFRenderer(executable:root.appendingPathComponent("build/chemdraw-renderer"),application:application.path,warmup:root.appendingPathComponent("assets/demo.cdxml"))
        pdfWorker = worker; pdfWorkerApplication = application
        _ = try? renderPNG(blankDrawingSVG())
        return worker
    }
    // All backends render a unique copy without saving or retargeting the live
    // edit. The save-event compatibility path returns nil for an empty drawing.
    func exportPDF(_ source:URL, application:ChemDrawApplication) throws -> Data? {
        let original = try Data(contentsOf:source)
        try validateSource(original)
        // AppleScript aliases use /private/var; Foundation's URL resolver can
        // abbreviate that back to /var. Use the physical path for comparisons.
        guard let physicalRoot = realpath(FileManager.default.temporaryDirectory.path,nil) else { throw POSIXError(.ENOENT) }
        defer { free(physicalRoot) }
        let temporary = URL(fileURLWithPath:String(cString:physicalRoot)).appendingPathComponent("CFM-preview-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:temporary,withIntermediateDirectories:true)
        let copy = temporary.appendingPathComponent(temporary.lastPathComponent).appendingPathExtension(source.pathExtension)
        let pdf = copy.deletingPathExtension().appendingPathExtension("pdf")
        try original.write(to:copy,options:.atomic)
        // Retain the isolated copy if automation fails to close it. The caller
        // still owns its captured source or immutable saved snapshot.
        var completed = false
        defer { if completed { try? FileManager.default.removeItem(at:temporary) } }
        do {
            if let renderer = try windowlessPDFRenderer(application) {
                let preview = try unpaginatedPreviewSource(original)
                try preview.write(to:copy,options:.atomic)
                let data = try exportWindowlessPDF(copy,renderer:renderer)
                try require(try Data(contentsOf:copy) == preview,L("native.141"))
                completed = true
                return data
            }
            if windowlessPDFSDK(application) != nil {
                let preview = try unpaginatedPreviewSource(original)
                try preview.write(to:copy,options:.atomic)
                let data = try exportSDKPDF(copy,application:application)
                try require(try Data(contentsOf:copy) == preview,L("native.141"))
                completed = true
                return data
            }
            let result = try script("""
            with timeout of 30 seconds
            set sourcePath to item 1 of argv
            set outputPath to item 2 of argv
            set previewName to item 3 of argv
            tell application \(appleQuote(application.path))
                open ((POSIX file sourcePath) as alias)
                try
                    set d to document previewName
                    if POSIX path of ((file of d) as alias) is not sourcePath then error "Cannot identify captured chemistry for vector export"
                    try
                        set visible of window of d to false
                    end try
                    if modified of d then error "Captured source unexpectedly has pending edits"
                    if (count objects of d) is 0 then
                        close document previewName saving no
                        return "empty"
                    end if
                    save document previewName in (POSIX file outputPath) as "PDF"
                    set exportError to ""
                on error messageText number errorNumber
                    set exportError to messageText
                    set exportNumber to errorNumber
                end try
                -- Saving as PDF can change the copy's file and name. Resolve
                -- only our two unique paths again before closing anything.
                set closedCopy to false
                repeat with documentIndex from (count documents) to 1 by -1
                    set candidate to document documentIndex
                    set candidatePath to ""
                    try
                        set candidatePath to POSIX path of ((file of candidate) as alias)
                    end try
                    if candidatePath is sourcePath or candidatePath is outputPath then
                        close document (name of candidate) saving no
                        set closedCopy to true
                    end if
                end repeat
                if exportError is not "" then error exportError number exportNumber
                if not closedCopy then error "Cannot identify captured chemistry for vector export"
            end tell
            return "exported"
            end timeout
            """,[copy.path,pdf.path,copy.lastPathComponent])
            try require(try Data(contentsOf:copy) == original,L("native.141"))
            let data = result == "empty" ? nil : try Data(contentsOf:pdf)
            completed = true
            return data
        } catch { throw ChemOfficeError(L("native.pdfExport",error.localizedDescription)) }
    }
    func close(_ path:URL) throws { try closeWithoutActivation(path) }
    func closeWithoutActivation(_ path:URL) throws {
        _ = try script("""
        tell application \(appleQuote(try application().path))
            repeat with d in documents
                try
                    if POSIX path of ((file of d) as alias) is (item 1 of argv) then
                        if modified of d then error "Drawing changed before close; kept open"
                        close d saving no
                        return "closed"
                    end if
                on error messageText number errorNumber
                    if errorNumber is not -1728 then error messageText number errorNumber
                end try
            end repeat
            error "Managed drawing is no longer open"
        end tell
        """,[path.path])
    }
    func activateOffice(_ host:String, _ document:String, _ id:String) throws -> String {
        // The adapter resolves the stable document identity even after Save As.
        _ = try office("activate",host,[document,id])
        return String(decoding:try command(monitor,["--frontmost"]),as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines)
    }
}

// SDK work stays outside the interactive editor and the transaction process.
// The worker is private to this automation instance and exits on pipe closure,
// inactivity or a bounded rendering failure.
private final class WarmPDFRenderer {
    private let process = Process(), input = Pipe(), output = Pipe()
    private let errorFile = FileManager.default.temporaryDirectory.appendingPathComponent("CFM-renderer-"+UUID().uuidString).appendingPathExtension("log")
    private var errorHandle:FileHandle?
    var isRunning:Bool { process.isRunning }
    init(executable:URL,application:String,warmup:URL) throws {
        // A renderer can reject an invalid component or exit after its idle
        // limit. Surface the pipe error while keeping the editor and draft.
        try require(fcntl(input.fileHandleForWriting.fileDescriptor,F_SETNOSIGPIPE,1) == 0,L("native.pdfOutput"))
        process.executableURL = executable
        process.arguments = ["--server",application] + (FileManager.default.fileExists(atPath:warmup.path) ? [warmup.path] : [])
        process.standardInput = input; process.standardOutput = output
        try require(FileManager.default.createFile(atPath:errorFile.path,contents:nil,attributes:[.posixPermissions:0o600]),L("native.pdfOutput"))
        let errors = try FileHandle(forWritingTo:errorFile); errorHandle = errors; process.standardError = errors
        do { try process.run() }
        catch { try? errors.close(); try? FileManager.default.removeItem(at:errorFile); throw error }
    }
    deinit {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        try? errorHandle?.close(); try? FileManager.default.removeItem(at:errorFile)
    }
    private func failure(_ underlying:Error? = nil) -> Error {
        let data = (try? Data(contentsOf:errorFile,options:.mappedIfSafe)) ?? Data()
        let message = String(decoding:data.suffix(4096),as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines)
        return ChemOfficeError(message.nilIfEmpty ?? underlying?.localizedDescription ?? L("native.pdfOutput"))
    }
    private func readExactly(_ count:Int) throws -> Data {
        var data = Data()
        while data.count < count {
            guard let part = try output.fileHandleForReading.read(upToCount:count-data.count), !part.isEmpty else {
                throw failure()
            }
            data.append(part)
        }
        return data
    }
    private func frame() throws -> Data {
        let header = try readExactly(4)
        let length = header.reduce(0) { ($0 << 8) | Int($1) }
        try require(length <= 48*1024*1024,L("native.pdfOutput"))
        return try readExactly(length)
    }
    func render(_ source:URL) throws -> Data {
        let timer = DispatchSource.makeTimerSource()
        timer.schedule(deadline:.now()+25)
        let child = process
        timer.setEventHandler { if child.isRunning { child.terminate() } }
        timer.resume(); defer { timer.cancel() }
        let request = try JSONSerialization.data(withJSONObject:source.path,options:.fragmentsAllowed)
        do { try input.fileHandleForWriting.write(contentsOf:request+Data([10])) }
        catch { throw failure(error) }
        let data = try frame()
        if data.isEmpty {
            let message = String(decoding:try frame(),as:UTF8.self)
            throw ChemOfficeError(message.nilIfEmpty ?? L("native.pdfOutput"))
        }
        return data
    }
}

// Keep OSA compilation and execution on the main thread of an isolated child.
// Repeated Office events reuse loaded scripts instead of launching osascript for
// each transaction phase. The parent bounds every request and owns the pipes.
final class NativeAppleScriptWorker {
    private let process = Process(), input = Pipe(), output = Pipe()
    var isRunning:Bool { process.isRunning }
    init(executable:URL) throws {
        try require(fcntl(input.fileHandleForWriting.fileDescriptor,F_SETNOSIGPIPE,1) == 0,L("native.122","AppleScript"))
        process.executableURL = executable; process.arguments = ["script-worker"]
        process.standardInput = input; process.standardOutput = output
        process.standardError = FileHandle.standardError
        try process.run()
    }
    deinit {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
    }
    private static func read(_ handle:FileHandle,count:Int) throws -> Data {
        var data = Data()
        while data.count < count {
            guard let part = try handle.read(upToCount:count-data.count), !part.isEmpty else { throw ChemOfficeError("AppleScript worker ended before returning its result") }
            data.append(part)
        }
        return data
    }
    private static func frame(_ handle:FileHandle) throws -> Data {
        let header = try read(handle,count:4)
        let count = header.reduce(0) { ($0 << 8) | Int($1) }
        try require(count <= 64*1024*1024,"AppleScript result exceeds the transfer limit")
        return try read(handle,count:count)
    }
    private static func write(_ data:Data,to handle:FileHandle) throws {
        var size = UInt32(data.count).bigEndian
        try handle.write(contentsOf:withUnsafeBytes(of:&size) { Data($0) }+data)
    }
    func execute(_ path:URL,arguments:[String],timeout:TimeInterval) throws -> Data {
        let timer = DispatchSource.makeTimerSource()
        timer.schedule(deadline:.now()+timeout)
        let child = process
        timer.setEventHandler { if child.isRunning { child.terminate() } }
        timer.resume(); defer { timer.cancel() }
        let request = try JSONSerialization.data(withJSONObject:["path":path.path,"arguments":arguments])
        try Self.write(request,to:input.fileHandleForWriting)
        let data = try Self.frame(output.fileHandleForReading)
        guard let result = try JSONSerialization.jsonObject(with:data) as? [String:String] else { throw ChemOfficeError("Invalid AppleScript worker response") }
        if let error = result["error"] { throw ChemOfficeError(error) }
        guard let value = result["result"] else { throw ChemOfficeError("Missing AppleScript worker result") }
        return Data(value.utf8)
    }
    private static func text(_ descriptor:NSAppleEventDescriptor) -> String {
        if descriptor.descriptorType == typeAEList {
            return (1...max(1,descriptor.numberOfItems)).compactMap { descriptor.atIndex($0).map(text) }.joined(separator:", ")
        }
        if descriptor.descriptorType == typeBoolean { return descriptor.booleanValue ? "true" : "false" }
        return descriptor.stringValue ?? descriptor.coerce(toDescriptorType:typeUnicodeText)?.stringValue ?? ""
    }
    static func serve() throws {
        var scripts = [String:NSAppleScript]()
        let reader = FileHandle.standardInput, writer = FileHandle.standardOutput
        while true {
            let request:Data
            do { request = try frame(reader) } catch { return }
            let response:[String:String] = autoreleasepool {
                do {
                    guard let message = try JSONSerialization.jsonObject(with:request) as? [String:Any],
                          let path = message["path"] as? String, let args = message["arguments"] as? [String] else { throw ChemOfficeError("Invalid AppleScript request") }
                    var error:NSDictionary?
                    let script:NSAppleScript
                    if let cached = scripts[path] { script = cached }
                    else {
                        guard let loaded = NSAppleScript(contentsOf:URL(fileURLWithPath:path),error:&error) else { throw ChemOfficeError(error?[NSAppleScript.errorMessage] as? String ?? "Cannot load AppleScript") }
                        if scripts.count >= 64 { scripts.removeAll() }
                        scripts[path] = loaded; script = loaded
                    }
                    let event = NSAppleEventDescriptor(eventClass:kCoreEventClass,eventID:kAEOpenApplication,targetDescriptor:nil,returnID:AEReturnID(kAutoGenerateReturnID),transactionID:AETransactionID(kAnyTransactionID))
                    let list = NSAppleEventDescriptor.list()
                    for (index,arg) in args.enumerated() { list.insert(NSAppleEventDescriptor(string:arg),at:index+1) }
                    event.setParam(list,forKeyword:keyDirectObject)
                    let value = script.executeAppleEvent(event,error:&error)
                    if let error { throw ChemOfficeError((error[NSAppleScript.errorMessage] as? String ?? error.description)+" (\(error[NSAppleScript.errorNumber] ?? 0))") }
                    return ["result":text(value)]
                } catch { return ["error":error.localizedDescription] }
            }
            try write(JSONSerialization.data(withJSONObject:response),to:writer)
        }
    }
}
