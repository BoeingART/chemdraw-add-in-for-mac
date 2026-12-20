// SPDX-License-Identifier: Apache-2.0
import Cocoa
import Darwin

class NativeMonitorRuntime {
    let bridge: NativeBridge
    let worker = DispatchQueue(label:"ChemDraw Add-in for Mac editing transactions")
    let process = Process()
    var server: NativeOfficeServer?
    var signals = [DispatchSourceSignal]()
    var lockFD: Int32 = -1
    var stopped = false
    var savedChanges: NativeSavedChanges?
    var documentTimer: DispatchSourceTimer?
    var documentCheckFailure: String?
    var failureMessage: String?
    lazy var activity = NativeActivity(work:bridge.work)
    private func scheduleDocumentCheck() {
        guard let interval = bridge.lifecycleInterval else {
            documentTimer?.schedule(deadline:.distantFuture)
            return
        }
        documentTimer?.schedule(deadline:.now()+interval,leeway:.milliseconds(150))
    }
    func perform(_ event:[String:Any]) throws {
        let name = event["event"] as? String ?? ""
        let tracked = ["paste","pasteCaptureFailed","open","edit-selection","close","save"].contains(name)
        if name == "applicationExited" {
            if let session = bridge.session, let bundle = event["bundle"] as? String,
               bundle == session.chemBundle || bundle == OfficeHost.bundles[session.host] {
                documentTimer?.schedule(deadline:.now())
            }
            return
        }
        defer { if tracked { scheduleDocumentCheck() } }
        if tracked { activity.begin(name == "pasteCaptureFailed" ? "paste" : name) }
        do {
            try bridge.handle(event)
            if tracked { activity.end(editing:bridge.editingOpen,recoverable:bridge.session != nil && !bridge.editingOpen) }
        } catch {
            var failure = error
            if error is UnsupportedChemDrawOLE, name == "open", let host = event["host"] as? String, OfficeHost(rawValue:host) != nil,
               let nativeEvent = event["nativeOLEEvent"] as? String,
               let reference = event["reference"] as? String, let tag = event["tag"] as? String {
                // Leave foreign OLE activation to its Office host, only while the
                // original document and object are still selected.
                do {
                    try command(bridge.root.appendingPathComponent("build/event-monitor").path,["--native-ole-open",nativeEvent,reference,tag,host])
                    if tracked { activity.end(editing:bridge.editingOpen,recoverable:bridge.session != nil && !bridge.editingOpen) }
                    bridge.record("native_ole_passthrough",["host":host])
                    return
                } catch { failure = error }
            }
            if tracked { activity.end(editing:bridge.editingOpen,recoverable:bridge.session != nil && !bridge.editingOpen,error:failure.localizedDescription) }
            bridge.record("error",["operation":name,"message":failure.localizedDescription])
            throw failure
        }
    }
    func pasteClipboard(_ host:String) throws {
        guard let item = chemicalClipboard() else {
            try perform(["event":"pasteCaptureFailed","message":L("native.251")])
            return
        }
        let directory = bridge.work.appendingPathComponent("pastes/\(UUID().uuidString)")
        do { try captureChemicalClipboard(directory,item) }
        catch { try perform(["event":"pasteCaptureFailed","message":error.localizedDescription]); return }
        try perform(["event":"paste","host":host,"snapshot":directory.path])
    }
    func writeStatus(_ phase:HelperStatus.Phase,_ message:String? = nil) {
        try? HelperStatus(pid:getpid(),monitorPID:process.isRunning ? process.processIdentifier : nil,phase:phase,message:message).write(work:bridge.work)
    }
    init(root:URL) { bridge = NativeBridge(root:root,automation:NativeAutomation(root:root)) }
    func run() throws -> Never {
        try bridge.prepare()
        lockFD = Darwin.open(bridge.work.appendingPathComponent("monitor.lock").path,O_CREAT|O_WRONLY,0o600)
        try require(lockFD >= 0 && flock(lockFD,LOCK_EX|LOCK_NB) == 0,L("native.252"))
        writeStatus(.starting)
        try bridge.restore()
        activity.end(editing:false,recoverable:bridge.session != nil)
        let changes = NativeSavedChanges(state:bridge.state) { [weak self] change in
            self?.worker.async { [weak self] in
                do { try self?.perform(["event":"save","id":change.id,"path":change.path,"source":change.source]) }
                catch { /* perform publishes the error and releases busy feedback. */ }
            }
        }
        changes.start(); savedChanges = changes
        let documentTimer = DispatchSource.makeTimerSource(queue:worker)
        documentTimer.setEventHandler { [weak self] in
            guard let self else { return }
            defer { self.scheduleDocumentCheck() }
            do {
                if try self.bridge.reconcileDocumentLifecycle() { self.activity.end(editing:false,recoverable:false) }
                do {
                    if try self.bridge.reconcileEditorLifecycle() { self.activity.end(editing:false,recoverable:false) }
                } catch {
                    self.activity.end(editing:self.bridge.editingOpen,recoverable:self.bridge.session != nil && !self.bridge.editingOpen,error:error.localizedDescription)
                    throw error
                }
                self.documentCheckFailure = nil
            } catch {
                // A timeout or denied query is unknown availability. Retain
                // the edit and record one diagnostic without raising windows.
                let message = error.localizedDescription
                if self.documentCheckFailure != message {
                    self.bridge.record("document_lifecycle_retry",["message":message]); self.documentCheckFailure = message
                }
            }
        }
        self.documentTimer = documentTimer; scheduleDocumentCheck(); documentTimer.resume()
        let app = try bridge.automation.application()
        bridge.record("chemdraw_selected",["path":app.path,"version":app.version,"bundle":app.bundle])
        let pipe = Pipe()
        process.executableURL = bridge.root.appendingPathComponent("build/event-monitor")
        process.arguments = [bridge.state.path]; process.standardOutput = pipe
        try process.run()
        try pipe.fileHandleForWriting.close()
        let tls = bridge.work.appendingPathComponent("tls")
        if FileManager.default.fileExists(atPath:tls.appendingPathComponent("localhost.pem").path) {
            do {
                let panel = try NativeOfficeServer(root:bridge.root)
                panel.router.ready = { [weak self] in
                    guard let self else { return false }
                    return HelperStatus.read(work:self.bridge.work,expectedPID:getpid())?.phase == .ready
                }
                // Status reads must stay responsive while an Apple event waits
                // for Office/ChemDraw or a system permission prompt.
                panel.router.editing = { [weak self] in self?.activity.snapshot().editing ?? false }
                panel.router.activity = { [weak self] in self?.activity.dictionary() ?? [:] }
                panel.router.edit = { [weak self] host in
                    guard let self else { throw ChemOfficeError(L("native.253")) }
                    try self.worker.sync { try self.perform(["event":"edit-selection","host":host]) }
                }
                panel.router.paste = { [weak self] host in
                    guard let self else { throw ChemOfficeError(L("native.253")) }
                    try self.worker.sync { try self.pasteClipboard(host) }
                }
                try panel.start(); server = panel
                bridge.record("office_panel_ready",["url":"https://localhost:17524/taskpane.html"])
            } catch { bridge.record("office_panel_unavailable",["message":error.localizedDescription]) }
        }
        for signalNumber in [SIGINT,SIGTERM] {
            signal(signalNumber,SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal:signalNumber,queue:worker)
            source.setEventHandler { [weak self] in self?.stop() }; source.resume(); signals.append(source)
        }
        DispatchQueue.global().async { [self] in
            do {
                try readMonitorEvents(pipe.fileHandleForReading) { event in
                    worker.async { [self] in
                        if event["event"] as? String == "ready" { writeStatus(.ready) }
                        if event["event"] as? String == "fatal" {
                            failureMessage = event["message"] as? String ?? L("native.255")
                            writeStatus(.failed,failureMessage)
                        }
                        do { try perform(event) } catch { /* perform publishes the error to the panel and native app. */ }
                    }
                }
            } catch {
                worker.async { [self] in bridge.record("error",["message":error.localizedDescription]) }
                if process.isRunning { process.terminate() }
            }
            process.waitUntilExit()
            let status = process.terminationStatus
            worker.async { [self] in
                if failureMessage == nil {
                    failureMessage = L("native.256",status)
                    bridge.record("monitor_exited",["status":status,"reason":process.terminationReason == .uncaughtSignal ? "signal" : "exit"])
                }
                stop(status:status == 0 ? 1 : status)
            }
        }
        dispatchMain()
    }
    func stop(status:Int32 = 0) -> Never {
        if stopped { exit(0) }; stopped = true
        documentTimer?.cancel(); documentTimer = nil
        savedChanges?.stop(); server?.stop(); if process.isRunning { process.terminate(); process.waitUntilExit() }
        bridge.session?.busy = false; try? bridge.writeState(); bridge.record("stopped")
        writeStatus(status == 0 && failureMessage == nil ? .stopped : .failed,failureMessage)
        if lockFD >= 0 { Darwin.close(lockFD) }
        exit(status)
    }
}

@main struct ChemOfficeMain {
    static func main() {
        setbuf(stdout,nil)
        let root = URL(fileURLWithPath:CommandLine.arguments[0]).standardizedFileURL.deletingLastPathComponent().deletingLastPathComponent()
        // Foundation consumes these standard launch preferences; exclude their
        // pairs when routing app actions (also used for bilingual UI checks).
        var args = [String](), index = 1
        while index < CommandLine.arguments.count {
            if ["-AppleLanguages","-AppleLocale"].contains(CommandLine.arguments[index]) { index += 2 }
            else { args.append(CommandLine.arguments[index]); index += 1 }
        }
        do {
            switch args.first {
            case "script-worker": try NativeAppleScriptWorker.serve()
            case "ole-extract":
                try require(args.count == 3,L("ole.usage"))
                let source = try ChemDrawOLE.powerPointSource(URL(fileURLWithPath:args[1]))
                try source.write(to:URL(fileURLWithPath:args[2]),options:.withoutOverwriting)
                print(L("ole.exported",args[2]))
            case "ole-export", "ole-new":
                try exportOLE(root:root,arguments:args)
            case "apply-update":
                try require(args.count == 2,L("update.contents"))
                try NativeAppUpdate.apply(URL(fileURLWithPath:args[1]))
            case "run": try NativeMonitorRuntime(root:root).run()
            case "demo":
                try require(args.count == 2 && OfficeHost(rawValue:args[1]) != nil,L("native.257"))
                try NativeBridge(root:root,automation:NativeAutomation(root:root)).createDemo(args[1])
            case "install": if try !NativeInstaller(root:root).install() { exit(2) }
            case "check": NativeInstaller(root:root).check()
            case "discover": print(String(decoding:try JSONEncoder().encode(ChemDrawApplication.installed()),as:UTF8.self))
            default: throw ChemOfficeError(L("native.258"))
            }
        } catch {
            if args.first == "run" {
                try? HelperStatus(pid:getpid(),monitorPID:nil,phase:.failed,message:error.localizedDescription).write(work:NativePaths.work(root:root))
            }
            FileHandle.standardError.write(Data(("ChemDraw Add-in for Mac: "+error.localizedDescription+"\n").utf8)); exit(1)
        }
    }
    static func exportOLE(root:URL,arguments args:[String]) throws {
        let create = args[0] == "ole-new"
        try require(args.count == (create ? 3 : 4),L("ole.usage"))
        let sourceURL = URL(fileURLWithPath:args[create ? 1 : 2]), output = URL(fileURLWithPath:args[create ? 2 : 3])
        try require(!FileManager.default.fileExists(atPath:output.path),L("ole.newOutput"))
        let source = try Data(contentsOf:sourceURL); try validateSource(source)
        try require(source.starts(with:Data("VjCD0100".utf8)),L("ole.cdx"))
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("CFM-OLE-Export-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:temporary,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        defer { try? FileManager.default.removeItem(at:temporary) }
        let snapshot = temporary.appendingPathComponent("source.cdx"), vector = temporary.appendingPathComponent("preview.svg")
        try source.write(to:snapshot,options:.atomic)
        try NativeAutomation(root:root).renderVector(snapshot,vector)
        let svg = try Data(contentsOf:vector), png = try renderPNG(svg), id = UUID().uuidString.lowercased()
        let data:Data
        if create {
            data = try ChemDrawOLE.transport(template:root.appendingPathComponent("assets/ole-transport.pptx"),object:ChemDrawOLE.create(source:source,preview:png),vector:svg,id:id,marker:figureMarker(id,source:source))
        } else { data = try ChemDrawOLE.replacePowerPointFigure(URL(fileURLWithPath:args[1]),source:source,vector:svg,id:id) }
        let staged = temporary.appendingPathComponent("verified.pptx")
        try data.write(to:staged,options:.atomic)
        _ = try verifySavedFigure(staged.path,host:"powerpoint",id:id,source:source,expected:png)
        try data.write(to:output,options:.withoutOverwriting)
        print(L("ole.exported",output.path))
    }
}
