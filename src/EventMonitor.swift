// SPDX-License-Identifier: Apache-2.0
// Managed figures and native OLE double clicks use the chemistry transaction worker.
// Clipboard access is scoped to an explicit Office paste of recognized chemical data.
import Cocoa
import ApplicationServices
let emitLock = NSLock()
let nativeOLEReplaySignature: Int64 = 0x43464d4f4c45

if CommandLine.arguments.dropFirst().first == "--discover-chemdraw" {
    let data = try JSONEncoder().encode(ChemDrawApplication.installed())
    print(String(decoding: data, as: UTF8.self))
    exit(0)
}

func runningApplication(_ target: String) -> NSRunningApplication? {
    if target.hasPrefix("/") {
        return NSWorkspace.shared.runningApplications.first { $0.bundleURL?.resolvingSymlinksInPath().path == target }
    }
    return NSRunningApplication.runningApplications(withBundleIdentifier: target).first
}


if CommandLine.arguments.dropFirst().first == "--frontmost" {
    print(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none")
    exit(0)
}
if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--is-running" {
    print(runningApplication(CommandLine.arguments[2]) == nil ? "no" : "yes")
    exit(0)
}
if [5,6].contains(CommandLine.arguments.count) && CommandLine.arguments[1] == "--native-ole-open" {
    let host = CommandLine.arguments.count == 6 ? CommandLine.arguments[5] : "powerpoint"
    guard let office = OfficeHost(rawValue:host), let app = runningApplication(office.bundle),
          NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
          let selected = selectedOfficeFigure(host),
          selected.reference == CommandLine.arguments[3], selected.tag == CommandLine.arguments[4],
          let data = Data(base64Encoded:CommandLine.arguments[2]), data.count < 16384,
          let down = CGEvent(withDataAllocator:nil,data:data as CFData), down.type == .leftMouseDown,
          down.getIntegerValueField(.mouseEventClickState) == 2,
          let up = down.copy() else { print("skipped"); exit(0) }
    down.setIntegerValueField(.eventSourceUserData,value:nativeOLEReplaySignature)
    up.setIntegerValueField(.eventSourceUserData,value:nativeOLEReplaySignature)
    down.timestamp = DispatchTime.now().uptimeNanoseconds
    up.type = .leftMouseUp; up.timestamp = down.timestamp+1_000_000
    down.post(tap:.cghidEventTap); up.post(tap:.cghidEventTap)
    RunLoop.main.run(until:Date().addingTimeInterval(0.05))
    print("replayed"); exit(0)
}
func cancelOfficeMenus(_ ax:AXUIElement) {
    guard let raw = attribute(ax,kAXMenuBarAttribute) else { return }
    var pending = [unsafeBitCast(raw,to:AXUIElement.self)], menus = [AXUIElement](), visited = 0
    while let item = pending.popLast(), visited < 5000 {
        visited += 1
        if attribute(item,kAXRoleAttribute) as? String == "AXMenu" { menus.append(item) }
        pending += attribute(item,kAXChildrenAttribute) as? [AXUIElement] ?? []
    }
    for menu in menus { _ = AXUIElementPerformAction(menu,kAXCancelAction as CFString) }
}

func activatePowerPointWindow(_ ax:AXUIElement,title:String) -> Bool {
    func trace(_ text:String) { if ProcessInfo.processInfo.environment["CFM_OLE_TRACE"] == "1" { print("window menu: "+text) } }
    guard let raw = attribute(ax,kAXMenuBarAttribute) else { return false }
    let bar = unsafeBitCast(raw,to:AXUIElement.self)
    guard let menu = (attribute(bar,kAXChildrenAttribute) as? [AXUIElement] ?? []).first(where: {
        attribute($0,kAXIdentifierAttribute) as? String == "WindowMenu_MenuItem"
    }), AXUIElementPerformAction(menu,kAXPressAction as CFString) == .success else { trace("missing menu"); return false }
    RunLoop.main.run(until:Date().addingTimeInterval(0.05))
    var pending = attribute(menu,kAXChildrenAttribute) as? [AXUIElement] ?? [], matches = [AXUIElement](), visited = 0
    while let item = pending.popLast(), visited < 1000 {
        visited += 1
        if attribute(item,kAXRoleAttribute) as? String == "AXMenuItem",
           attribute(item,kAXTitleAttribute) as? String == title,
           attribute(item,kAXIdentifierAttribute) as? String == "makeKeyAndOrderFront:" { matches.append(item) }
        pending += attribute(item,kAXChildrenAttribute) as? [AXUIElement] ?? []
    }
    guard matches.count == 1 else { trace("matches=\(matches.count) title=\(title)"); cancelOfficeMenus(ax); return false }
    trace("select \(title)")
    let selected = AXUIElementPerformAction(matches[0],kAXPressAction as CFString) == .success
    cancelOfficeMenus(ax)
    RunLoop.main.run(until:Date().addingTimeInterval(0.05))
    return selected
}

if CommandLine.arguments.count == 4 && ["--open-document","--open-document-background"].contains(CommandLine.arguments[1]) {
    let identifier = CommandLine.arguments[2]
    let document = URL(fileURLWithPath: CommandLine.arguments[3])
    let applicationURL: URL?
    if identifier.hasPrefix("/") {
        let url = URL(fileURLWithPath: identifier)
        applicationURL = ChemDrawApplication.inspect(url) == nil ? nil : url
    } else if let host = OfficeHost(bundle: identifier) {
        applicationURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: host.bundle)
    } else {
        applicationURL = nil
    }
    guard FileManager.default.fileExists(atPath: document.path),
          let application = applicationURL else {
        fputs(L("native.000"), stderr)
        exit(2)
    }
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = CommandLine.arguments[1] == "--open-document"
    if !configuration.activates { configuration.addsToRecentItems = false }
    var completed = false
    var failure: Error?
    NSWorkspace.shared.open([document], withApplicationAt: application, configuration: configuration) { _, error in
        failure = error
        completed = true
    }
    let deadline = Date().addingTimeInterval(40)
    while !completed && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    guard completed, failure == nil else {
        fputs("\(failure?.localizedDescription ?? L("native.launchTimeout"))\n", stderr)
        exit(2)
    }
    print("opened")
    exit(0)
}
if CommandLine.arguments.count == 4 && ["--activate-office", "--activate-window"].contains(CommandLine.arguments[1]) {
    guard let app = runningApplication(CommandLine.arguments[2]) else { exit(2) }
    let ax = AXUIElementCreateApplication(app.processIdentifier)
    if app.bundleIdentifier == "com.microsoft.Powerpoint" { cancelOfficeMenus(ax) }
    guard let windows = attribute(ax, kAXWindowsAttribute) as? [AXUIElement] else { exit(2) }
    let expected = CommandLine.arguments[3]
    var matches = windows.filter { (attribute($0, kAXTitleAttribute) as? String) == expected }
    if matches.isEmpty, app.bundleIdentifier == "com.microsoft.Powerpoint",
       ["pptx","pptm","ppt","ppsx","ppsm","pps","potx","potm","pot"].contains((expected as NSString).pathExtension.lowercased()) {
        let displayTitle = (expected as NSString).deletingPathExtension
        matches = windows.filter { attribute($0,kAXTitleAttribute) as? String == displayTitle }
    }
    guard matches.count == 1 else { exit(2) }
    let displayTitle = attribute(matches[0],kAXTitleAttribute) as? String ?? expected
    app.activate(options: [])
    RunLoop.main.run(until:Date().addingTimeInterval(0.1))
    if app.bundleIdentifier == "com.microsoft.Powerpoint" { _ = activatePowerPointWindow(ax,title:displayTitle) }
    AXUIElementSetAttributeValue(matches[0], kAXMinimizedAttribute as CFString, kCFBooleanFalse)
    AXUIElementSetAttributeValue(matches[0], kAXMainAttribute as CFString, kCFBooleanTrue)
    AXUIElementSetAttributeValue(matches[0], kAXFocusedAttribute as CFString, kCFBooleanTrue)
    guard AXUIElementPerformAction(matches[0], kAXRaiseAction as CFString) == .success else { exit(2) }
    let deadline = Date().addingTimeInterval(3)
    while Date() < deadline {
        let focused = attribute(ax,kAXFocusedWindowAttribute).map { unsafeBitCast($0,to:AXUIElement.self) }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
           (focused.flatMap({ attribute($0,kAXTitleAttribute) as? String }) == displayTitle || attribute(matches[0],kAXMainAttribute) as? Bool == true) { break }
        RunLoop.main.run(until:Date().addingTimeInterval(0.02))
    }
    print("activated")
    exit(0)
}
if CommandLine.arguments.count == 5 && CommandLine.arguments[1] == "--reveal-chemdraw" {
    func failedReveal() -> Never { fputs(L("native.revealDrawing")+"\n",stderr); exit(2) }
    func rectangle(_ value:Any?) -> CGRect? {
        guard let values = value as? [Double], values.count == 4,
              values.allSatisfy({ $0.isFinite && abs($0) < 1_000_000 }), values[2] > 0, values[3] > 0 else { return nil }
        return CGRect(x:values[0],y:values[1],width:values[2],height:values[3])
    }
    let source = URL(fileURLWithPath:CommandLine.arguments[3]).resolvingSymlinksInPath()
    guard source.lastPathComponent.hasPrefix("CFM-"),
          let app = runningApplication(CommandLine.arguments[2]),
          let metadata = try? JSONSerialization.jsonObject(with:Data(CommandLine.arguments[4].utf8)) as? [String:Any],
          let page = rectangle(metadata["page"]), let drawing = rectangle(metadata["drawing"]), page.contains(drawing),
          let magnification = metadata["magnification"] as? Double, (1...999).contains(magnification),
          let windows = attribute(AXUIElementCreateApplication(app.processIdentifier),kAXWindowsAttribute) as? [AXUIElement] else { failedReveal() }
    let matches = windows.filter { window in
        guard attribute(window,kAXTitleAttribute) as? String == source.lastPathComponent else { return false }
        if let value = attribute(window,kAXDocumentAttribute) as? String, let url = URL(string:value), url.isFileURL {
            return url.resolvingSymlinksInPath().path == source.path
        }
        return true
    }
    guard matches.count == 1 else { failedReveal() }
    var pending = [matches[0]], areas = [AXUIElement](), visited = 0
    while !pending.isEmpty && visited < 200 {
        let item = pending.removeFirst(); visited += 1
        if attribute(item,kAXRoleAttribute) as? String == kAXScrollAreaRole { areas.append(item); continue }
        pending += attribute(item,kAXChildrenAttribute) as? [AXUIElement] ?? []
    }
    guard areas.count == 1, let frame = elementFrame(areas[0]) else { failedReveal() }
    let scale = magnification/100
    let viewport = CGSize(width:frame.width/scale,height:frame.height/scale)
    let bars = (attribute(areas[0],kAXChildrenAttribute) as? [AXUIElement] ?? []).filter { attribute($0,kAXRoleAttribute) as? String == kAXScrollBarRole }
    for (vertical,minimum,length,start,extent,visible) in [
        (false,page.minX,page.width,drawing.minX,drawing.width,viewport.width),
        (true,page.minY,page.height,drawing.minY,drawing.height,viewport.height)
    ] {
        let scrollable = max(0,length-visible)
        if scrollable == 0 { continue }
        let orientation = vertical ? kAXVerticalOrientationValue:kAXHorizontalOrientationValue
        guard let bar = bars.first(where:{ attribute($0,kAXOrientationAttribute) as? String == orientation }) else { failedReveal() }
        let low = (attribute(bar,kAXMinValueAttribute) as? NSNumber)?.doubleValue ?? 0
        let high = (attribute(bar,kAXMaxValueAttribute) as? NSNumber)?.doubleValue ?? 1
        let current = (attribute(bar,kAXValueAttribute) as? NSNumber)?.doubleValue ?? low
        guard high > low else { failedReveal() }
        let origin = minimum + min(1,max(0,(current-low)/(high-low)))*scrollable
        if start >= origin && start+extent <= origin+visible { continue }
        // Large drawings start at their leading edge; small drawings are
        // centered where the paper bounds allow it. Only the view is scrolled.
        let desired = extent <= visible ? start+(extent-visible)/2:start-12
        let fraction = min(1,max(0,(desired-minimum)/scrollable))
        let target = low+fraction*(high-low)
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(bar,kAXValueAttribute as CFString,&settable) == .success, settable.boolValue,
              AXUIElementSetAttributeValue(bar,kAXValueAttribute as CFString,NSNumber(value:target)) == .success,
              let actual = (attribute(bar,kAXValueAttribute) as? NSNumber)?.doubleValue,
              abs(actual-target) <= max(0.01,(high-low)*0.01) else { failedReveal() }
    }
    print("revealed"); exit(0)
}
if CommandLine.arguments.count == 2 && CommandLine.arguments[1] == "--focused" {
    let app = NSWorkspace.shared.frontmostApplication
    let ax = app.map { AXUIElementCreateApplication($0.processIdentifier) }
    let window = (ax.flatMap { attribute($0, kAXFocusedWindowAttribute) } as! AXUIElement?) ?? (ax.flatMap { attribute($0,kAXMainWindowAttribute) } as! AXUIElement?)
    emit(["bundle": app?.bundleIdentifier ?? "none", "title": window.flatMap { attribute($0, kAXTitleAttribute) as? String } ?? "none"])
    exit(0)
}
if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--capture" {
    guard let item = chemicalClipboard() else { print("none"); exit(1) }
    do { try captureChemicalClipboard(URL(fileURLWithPath: CommandLine.arguments[2]), item); print(item.0); exit(0) }
    catch { fputs("\(error)\n", stderr); exit(2) }
}
if CommandLine.arguments.count == 5 && CommandLine.arguments[1] == "--diagnose-paste-menu",
   let app = runningApplication(CommandLine.arguments[2]),
   let x = Double(CommandLine.arguments[3]), let y = Double(CommandLine.arguments[4]) {
    let targets = inspectPasteMenus(app.processIdentifier)
    for target in targets { print(L("native.pasteRectangle",target.frame)) }
    print(targets.contains { $0.frame.contains(CGPoint(x:x,y:y)) } ? "paste" : "other")
    exit(0)
}
guard CommandLine.arguments.count == 2 else { exit(64) }
let statePath = CommandLine.arguments[1]
var tap: CFMachPort?
var interceptedClick = InterceptedMouseClick<() -> Void>()

func emit(_ object: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject:object) else { return }
    emitLock.lock(); defer { emitLock.unlock() }
    FileHandle.standardOutput.write(data + Data([10]))
}

// NativeBridge replaces the state atomically. Avoid decoding a potentially
// large embedded drawing for every keystroke in every foreground application.
private var cachedState: (inode:UInt64, modified:timespec, value:[String:Any])?
func state() -> [String: Any] {
    var info = stat()
    guard stat(statePath,&info) == 0 else { cachedState = nil; return [:] }
    if let cachedState, cachedState.inode == info.st_ino,
       cachedState.modified.tv_sec == info.st_mtimespec.tv_sec,
       cachedState.modified.tv_nsec == info.st_mtimespec.tv_nsec { return cachedState.value }
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: statePath)),
          let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
    cachedState = (info.st_ino,info.st_mtimespec,value)
    return value
}

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
}

func managedWindow(_ app: NSRunningApplication, _ expected: String) -> AXUIElement? {
    let ax = AXUIElementCreateApplication(app.processIdentifier)
    guard let windowValue = attribute(ax, kAXFocusedWindowAttribute),
          CFGetTypeID(windowValue) == AXUIElementGetTypeID() else { return nil }
    let window = unsafeBitCast(windowValue, to: AXUIElement.self)
    guard let title = attribute(window, kAXTitleAttribute) as? String,
          title == expected else { return nil }
    return window
}

func matchesSessionApplication(_ app: NSRunningApplication, _ current: [String: Any]) -> Bool {
    guard app.bundleIdentifier == current["chemBundle"] as? String else { return false }
    if let application = current["chemApplication"] as? [String: Any], let path = application["path"] as? String {
        return app.bundleURL?.resolvingSymlinksInPath().path == path
    }
    return true // Sessions retained by the previous release contain only a bundle ID.
}

func closeButtonContains(_ window: AXUIElement, _ point: CGPoint) -> Bool {
    guard let raw = attribute(window, kAXCloseButtonAttribute),
          CFGetTypeID(raw) == AXUIElementGetTypeID() else { return false }
    let button = unsafeBitCast(raw, to: AXUIElement.self)
    guard let positionValue = attribute(button, kAXPositionAttribute),
          let sizeValue = attribute(button, kAXSizeAttribute) else { return false }
    var origin = CGPoint.zero
    var size = CGSize.zero
    let position = unsafeBitCast(positionValue, to: AXValue.self)
    let dimensions = unsafeBitCast(sizeValue, to: AXValue.self)
    guard AXValueGetValue(position, .cgPoint, &origin), AXValueGetValue(dimensions, .cgSize, &size) else { return false }
    if ProcessInfo.processInfo.environment["CFM_DIAGNOSTICS"] == "1" {
        emit(["event": "close_hit_test", "point": [point.x, point.y],
              "button": [origin.x, origin.y, size.width, size.height]])
    }
    return CGRect(origin: origin, size: size).contains(point)
}

func serviceCloseWindow(_ point: CGPoint, _ expected: String) -> AXUIElement? {
    let current = state()
    if let front = NSWorkspace.shared.frontmostApplication,
       matchesSessionApplication(front, current),
       let window = managedWindow(front, expected), closeButtonContains(window, point) { return window }
    var hit: AXUIElement?
    guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
          let hit else { return nil }
    let role = attribute(hit, kAXRoleAttribute) as? String ?? ""
    let subrole = attribute(hit, kAXSubroleAttribute) as? String ?? ""
    var title = ""
    var window: AXUIElement?
    if let value = attribute(hit, kAXWindowAttribute), CFGetTypeID(value) == AXUIElementGetTypeID() {
        window = unsafeBitCast(value, to: AXUIElement.self)
        title = attribute(window!, kAXTitleAttribute) as? String ?? ""
    }
    if ProcessInfo.processInfo.environment["CFM_DIAGNOSTICS"] == "1" {
        emit(["event": "service_close_hit", "role": role, "subrole": subrole, "windowTitle": title])
    }
    guard subrole == kAXCloseButtonSubrole as String, title == expected else { return nil }
    return window
}

private func scriptLiteral(_ value:String) -> String {
    "\""+value.replacingOccurrences(of:"\\",with:"\\\\").replacingOccurrences(of:"\"",with:"\\\"").replacingOccurrences(of:"\r",with:"\\r").replacingOccurrences(of:"\n",with:"\\n")+"\""
}
func selectedOfficeFigure(_ host: String) -> (tag:String,reference:String?)? {
    let excelName = host == "excel" ? selectedExcelDrawingName() : nil
    let source: String
    if host == "word" {
        source = """
        tell application id "com.microsoft.Word"
            if (count inline shapes of selection) is not 1 then return ""
            set pic to inline shape 1 of selection
            set tagText to alternative text of pic
            if inline shape type of pic is inline shape embedded oleobject then
                set uniqueMarker to false
                set markerLength to (length of "ChemOffice Drawing:") + 36
                if tagText starts with "ChemOffice Drawing:" and (length of tagText) >= markerLength then
                    -- Compare the drawing UUID, even when revision suffixes differ.
                    set markerPrefix to text 1 thru markerLength of tagText
                    set markerCount to 0
                    repeat with otherTag in (get alternative text of every inline shape of active document)
                        if otherTag is markerPrefix or otherTag starts with markerPrefix & ":" then set markerCount to markerCount + 1
                    end repeat
                    set uniqueMarker to markerCount is 1
                end if
                if not uniqueMarker then set tagText to "ChemOffice OLE Selection:" & (start of content of text object of pic as string)
            end if
            set referenceText to name of active document
            try
                set referenceText to POSIX path of ((full name of active document) as alias)
            end try
            return {tagText, referenceText}
        end tell
        """
    } else if host == "excel" {
        let selected = excelName.map { "set selectedName to "+scriptLiteral($0) } ?? "set selectedName to name of (get selection)"
        source = """
        tell application id "com.microsoft.Excel"
            try
                \(selected)
                set pic to shape selectedName of active sheet
                set tagText to selectedName
                if shape type of pic is shape type embedded OLE control and tagText does not start with "ChemOffice Drawing:" then
                    set tagText to "ChemOffice OLE Selection:" & (name of active sheet) & ":" & selectedName
                end if
                set referenceText to full name of active workbook
                if referenceText does not start with "/" then set referenceText to name of active workbook
                return {tagText, referenceText}
            on error
                return ""
            end try
        end tell
        """
    } else {
        source = """
        tell application id "com.microsoft.Powerpoint"
            try
                set selectedShapes to shape range of selection of active window
                if (count shapes of selectedShapes) is not 1 then return ""
                set pic to shape 1 of selectedShapes
                set tagText to name of pic
                set isGroup to shape type of pic is shape type group
                set p to active presentation
                if isGroup or shape type of pic is shape type embedded OLE control then
                    -- Preserve the clicked instance. Scanning every slide here can
                    -- time out the event tap, and a later paste can change uniqueness.
                    set locationTag to "ChemOffice OLE Selection:" & (slide ID of slide of view of active window as string) & ":at:" & (z order position of pic as string) & ":"
                    if isGroup then set locationTag to locationTag & "group:"
                    set tagText to locationTag & tagText
                end if
                return {tagText, full name of p}
            on error
                return ""
            end try
        end tell
        """
    }
    var error: NSDictionary?
    guard let script = NSAppleScript(source: source) else { return nil }
    let result = script.executeAndReturnError(&error)
    let reference = result.atIndex(2)?.stringValue
    guard let value = result.atIndex(1)?.stringValue,
          (value.hasPrefix("ChemOffice Drawing:") ||
           value.hasPrefix("ChemOffice OLE Selection:") ||
           (host == "word" ? (value.hasPrefix("CFM1:") || value.hasPrefix("CFM2:")) : value.hasPrefix("CFM1_"))) else { return nil }
    return (value,reference)
}

struct PasteMenuTarget {
    let frame: CGRect
    let menu: AXUIElement
}
let pasteMenuQueue = DispatchQueue(label:"ChemDraw Add-in for Mac menu inspection")
let pasteMenuLock = NSLock()
var pasteMenuTargets = [PasteMenuTarget]()
var pasteMenuPID: pid_t = 0
var pasteMenuGeneration = 0
var pasteMenuChecked = Date.distantPast
var pasteMenuObserver: AXObserver?
func invalidatePasteMenu() {
    pasteMenuLock.lock(); defer { pasteMenuLock.unlock() }
    pasteMenuGeneration += 1; pasteMenuTargets = []
}
func observeMenuClose(_ pid:pid_t,_ menu:AXUIElement) {
    var observer: AXObserver?
    guard AXObserverCreate(pid,{ _,_,_,_ in invalidatePasteMenu() },&observer) == .success, let observer,
          AXObserverAddNotification(observer,menu,kAXMenuClosedNotification as CFString,nil) == .success else { return }
    pasteMenuLock.lock(); defer { pasteMenuLock.unlock() }
    if let old = pasteMenuObserver { CFRunLoopRemoveSource(CFRunLoopGetMain(),AXObserverGetRunLoopSource(old),.commonModes) }
    pasteMenuObserver = observer
    CFRunLoopAddSource(CFRunLoopGetMain(),AXObserverGetRunLoopSource(observer),.commonModes)
}

func elementFrame(_ element:AXUIElement) -> CGRect? {
    guard let position = attribute(element,kAXPositionAttribute), let size = attribute(element,kAXSizeAttribute),
          CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
    var origin = CGPoint.zero, dimensions = CGSize.zero
    guard AXValueGetValue(unsafeBitCast(position,to:AXValue.self),.cgPoint,&origin),
          AXValueGetValue(unsafeBitCast(size,to:AXValue.self),.cgSize,&dimensions), dimensions.width > 0, dimensions.height > 0 else { return nil }
    return CGRect(origin:origin,size:dimensions)
}
func inspectPasteMenus(_ pid:pid_t) -> [PasteMenuTarget] {
    let app = AXUIElementCreateApplication(pid)
    var roots = attribute(app,kAXWindowsAttribute) as? [AXUIElement] ?? []
    if let focused = attribute(app,kAXFocusedWindowAttribute), CFGetTypeID(focused) == AXUIElementGetTypeID() {
        roots.insert(unsafeBitCast(focused,to:AXUIElement.self),at:0)
    }
    var pending = roots.map { ($0,0) }, index = 0, menuCount = 0
    while index < pending.count && index < 450 {
        let (element,depth) = pending[index]; index += 1
        let role = attribute(element,kAXRoleAttribute) as? String ?? ""
        if role == kAXMenuRole as String {
            menuCount += 1
            let items = attribute(element,kAXChildrenAttribute) as? [AXUIElement] ?? []
            let targets = items.compactMap { item -> PasteMenuTarget? in
                guard attribute(item,kAXEnabledAttribute) as? Bool != false,
                      isOfficePasteMenuItem(role:attribute(item,kAXRoleAttribute) as? String ?? "",
                        title:attribute(item,kAXTitleAttribute) as? String ?? "",
                        command:attribute(item,kAXMenuItemCmdCharAttribute) as? String,
                        modifiers:(attribute(item,kAXMenuItemCmdModifiersAttribute) as? NSNumber)?.intValue),
                      let frame = elementFrame(item) else { return nil }
                return PasteMenuTarget(frame:frame,menu:element)
            }
            if !targets.isEmpty { return targets }
            continue
        }
        // Bound the background walk; document text is not a menu container.
        if depth >= 12 || role == "AXTextArea" || role == "AXStaticText" { continue }
        for child in attribute(element,kAXChildrenAttribute) as? [AXUIElement] ?? [] { pending.append((child,depth+1)) }
    }
    if ProcessInfo.processInfo.environment["CFM_DIAGNOSTICS"] == "1" { emit(["event":"paste_menu_scan","windows":roots.count,"elements":index,"menus":menuCount]) }
    return []
}
func inspectPasteMenuSoon(_ pid:pid_t) {
    pasteMenuLock.lock(); pasteMenuGeneration += 1; let generation = pasteMenuGeneration
    pasteMenuTargets = []; pasteMenuPID = pid; pasteMenuChecked = Date(); pasteMenuLock.unlock()
    pasteMenuQueue.asyncAfter(deadline:.now()+0.06) {
        let targets = inspectPasteMenus(pid)
        if let target = targets.first { observeMenuClose(pid,target.menu) }
        pasteMenuLock.lock(); defer { pasteMenuLock.unlock() }
        guard pasteMenuGeneration == generation else { return }
        pasteMenuTargets = targets; pasteMenuChecked = Date()
    }
}
func directPasteMenu(at point:CGPoint,pid:pid_t) -> PasteMenuTarget? {
    pasteMenuLock.lock(); let recent = pasteMenuPID == pid && Date().timeIntervalSince(pasteMenuChecked) < 10; pasteMenuLock.unlock()
    guard recent else { return nil }
    var hit: AXUIElement?
    guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(),Float(point.x),Float(point.y),&hit) == .success else { return nil }
    for _ in 0..<2 {
        guard let item = hit else { return nil }
        var owner: pid_t = 0
        guard AXUIElementGetPid(item,&owner) == .success, owner == pid else { return nil }
        AXUIElementSetMessagingTimeout(item,0.04)
        let keys = [kAXRoleAttribute,kAXTitleAttribute,kAXMenuItemCmdCharAttribute,kAXMenuItemCmdModifiersAttribute,kAXEnabledAttribute,kAXParentAttribute,kAXPositionAttribute,kAXSizeAttribute]
        var raw: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(item,keys as CFArray,[],&raw) == .success,
              let values = raw as? [Any], values.count == keys.count else { return nil }
        let parent = values[5] as CFTypeRef
        guard CFGetTypeID(parent) == AXUIElementGetTypeID() else { return nil }
        if values[0] as? String == kAXMenuItemRole as String {
            guard isOfficePasteMenuItem(role:kAXMenuItemRole as String,title:values[1] as? String ?? "",
                command:values[2] as? String,modifiers:(values[3] as? NSNumber)?.intValue), values[4] as? Bool != false,
                CFGetTypeID(values[6] as CFTypeRef) == AXValueGetTypeID(), CFGetTypeID(values[7] as CFTypeRef) == AXValueGetTypeID() else { return nil }
            var origin = CGPoint.zero, size = CGSize.zero
            guard AXValueGetValue(unsafeBitCast(values[6] as CFTypeRef,to:AXValue.self),.cgPoint,&origin),
                  AXValueGetValue(unsafeBitCast(values[7] as CFTypeRef,to:AXValue.self),.cgSize,&size) else { return nil }
            return PasteMenuTarget(frame:CGRect(origin:origin,size:size),menu:unsafeBitCast(parent,to:AXUIElement.self))
        }
        hit = unsafeBitCast(parent,to:AXUIElement.self)
    }
    return nil
}
func cachedPasteMenu(at point:CGPoint,pid:pid_t) -> PasteMenuTarget? {
    pasteMenuLock.lock(); defer { pasteMenuLock.unlock() }
    guard pasteMenuPID == pid, Date().timeIntervalSince(pasteMenuChecked) < 10 else { return nil }
    let target = pasteMenuTargets.first { $0.frame.contains(point) }
    if target != nil { pasteMenuTargets = [] }
    return target
}

func capturePaste(_ item:(String,Data,Int),host:String,menuPID:pid_t? = nil,menu:AXUIElement? = nil) {
    let directory = URL(fileURLWithPath:statePath).deletingLastPathComponent().appendingPathComponent("pastes/\(UUID().uuidString)")
    let result:[String:Any]
    do {
        try captureChemicalClipboard(directory,item)
        result = ["event":"paste","host":host,"snapshot":directory.path,"gesture":menuPID == nil ? "command-v" : "menu-paste"]
    } catch { result = ["event":"pasteCaptureFailed","host":host,"message":error.localizedDescription] }
    if let menuPID {
        // Dismiss the native menu before sending Office an insertion Apple event.
        // Suppress its click pair so it cannot also paste an ordinary picture.
        pasteMenuQueue.async {
            let cancelled = menu.map { AXUIElementPerformAction($0,kAXCancelAction as CFString) == .success } ?? false
            if !cancelled { for down in [true,false] { CGEvent(keyboardEventSource:nil,virtualKey:53,keyDown:down)?.postToPid(menuPID) } }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.1) { emit(result) }
        }
    } else { emit(result) }
}

let callback: CGEventTapCallBack = { _, type, event, _ in
    if event.getIntegerValueField(.eventSourceUserData) == nativeOLEReplaySignature { return Unmanaged.passUnretained(event) }
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        interceptedClick.reset()
        if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
        emit(["event": "tapResumed"])
        return Unmanaged.passUnretained(event)
    }
    // A missing release, a disabled tap or an app switch must not leave a flag
    // that steals the release of the next ordinary ChemDraw canvas click.
    if type == .leftMouseDown { interceptedClick.reset() }
    if type == .keyDown {
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        if key == 53 { interceptedClick.reset() }
        invalidatePasteMenu()
        // Only Command-V and Command-W need a target or session lookup.
        guard (key == 9 || key == 13), event.flags.contains(.maskCommand) else {
            return Unmanaged.passUnretained(event)
        }
    }
    let targetPID = pid_t(event.getIntegerValueField(.eventTargetUnixProcessID))
    let recipient = targetPID > 0 ? NSRunningApplication(processIdentifier: targetPID) : nil
    let target = recipient ?? NSWorkspace.shared.frontmostApplication
    if type == .leftMouseUp {
        let release = interceptedClick.release(targetPID:target?.processIdentifier ?? targetPID,
                                               eventNumber:event.getIntegerValueField(.mouseEventNumber))
        if let action = release.action { DispatchQueue.main.async(execute:action) }
        return release.suppress ? nil : Unmanaged.passUnretained(event)
    }
    guard let front = target,
          let bundle = front.bundleIdentifier else { return Unmanaged.passUnretained(event) }
    if type == .leftMouseDown && ProcessInfo.processInfo.environment["CFM_DIAGNOSTICS"] == "1" {
        emit(["event":"paste_pointer","bundle":bundle,"front":NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "",
              "chemical":chemicalClipboard() != nil])
    }

    let current = state()
    if passOfficeTransactionInput(current,bundle:bundle) { return Unmanaged.passUnretained(event) }
    if type == .leftMouseDown || type == .rightMouseDown,
       OfficeHost(bundle:bundle) != nil, chemicalClipboard() != nil {
        if type == .leftMouseDown, let menu = cachedPasteMenu(at:event.location,pid:front.processIdentifier) ?? directPasteMenu(at:event.location,pid:front.processIdentifier), let item = chemicalClipboard() {
            let host = OfficeHost(bundle:bundle)!.rawValue, pid = front.processIdentifier
            interceptedClick.intercept(targetPID:pid,eventNumber:event.getIntegerValueField(.mouseEventNumber)) {
                capturePaste(item,host:host,menuPID:pid,menu:menu.menu)
            }
            return nil
        }
        if type == .leftMouseDown { invalidatePasteMenu() }
        if type == .rightMouseDown || (type == .leftMouseDown && (event.flags.contains(.maskControl) || event.location.y < 32)) {
            inspectPasteMenuSoon(front.processIdentifier)
        }
    }
    if type == .keyDown && event.getIntegerValueField(.keyboardEventKeycode) == 9,
       event.flags.contains(.maskCommand), !event.flags.contains(.maskShift),
       !event.flags.contains(.maskAlternate), !event.flags.contains(.maskControl),
       OfficeHost(bundle:bundle) != nil,
       let item = chemicalClipboard() {
        capturePaste(item,host:OfficeHost(bundle:bundle)!.rawValue)
        return nil
    }

    if type == .leftMouseDown && event.getIntegerValueField(.mouseEventClickState) == 2,
       OfficeHost(bundle:bundle) != nil {
        let host = OfficeHost(bundle:bundle)!.rawValue
        if let selected = selectedOfficeFigure(host) {
            var request: [String:Any] = ["event":"open","host":host,"tag":selected.tag]
            if let reference = selected.reference { request["reference"] = reference }
            if selected.tag.hasPrefix("ChemOffice OLE Selection:") {
                guard event.flags.intersection([.maskCommand,.maskControl,.maskAlternate,.maskShift]).isEmpty,
                      let data = event.data else { return Unmanaged.passUnretained(event) }
                request["nativeOLEEvent"] = (data as Data).base64EncodedString()
            }
            let captured = request
            interceptedClick.intercept(targetPID:front.processIdentifier,eventNumber:event.getIntegerValueField(.mouseEventNumber)) {
                emit(captured)
            }
            return nil
        }
    }

    if type == .leftMouseDown && current["windowTitle"] != nil && ProcessInfo.processInfo.environment["CFM_DIAGNOSTICS"] == "1" {
        emit(["event": "pointer_target", "recipient": bundle,
              "front": NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none",
              "point": [event.location.x, event.location.y]])
    }
    let closeKey = type == .keyDown && event.getIntegerValueField(.keyboardEventKeycode) == 13
        && event.flags.contains(.maskCommand) && !event.flags.contains(.maskShift)
        && !event.flags.contains(.maskAlternate) && !event.flags.contains(.maskControl)
    // Typing and native saves need no synchronous accessibility round trip.
    guard closeKey || type == .leftMouseDown,
          let title = current["windowTitle"] as? String else { return Unmanaged.passUnretained(event) }
    let candidateWindow: AXUIElement?
    if matchesSessionApplication(front, current) {
        candidateWindow = managedWindow(front, title)
    } else if bundle == "com.apple.appkit.xpc.ThemeWidgetControlViewService" && type == .leftMouseDown {
        // Newer macOS versions host traffic-light controls in a separate AppKit process.
        candidateWindow = serviceCloseWindow(event.location, title)
    } else {
        candidateWindow = nil
    }
    guard let window = candidateWindow else { return Unmanaged.passUnretained(event) }
    // Preview export uses an independent saved file. Keep native typing and
    // dialogs responsive, and queue a close behind any in-flight save.
    let closeClick = type == .leftMouseDown && closeButtonContains(window, event.location)
    if closeKey || closeClick {
        let request: [String:Any] = ["event": "close", "gesture": closeKey ? "command-w" : "red-button",
                                   "id":current["id"] as? String ?? "","path":current["path"] as? String ?? ""]
        if closeClick {
            interceptedClick.intercept(targetPID:front.processIdentifier,eventNumber:event.getIntegerValueField(.mouseEventNumber)) { emit(request) }
        } else if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
            emit(request)
        }
        return nil
    }
    return Unmanaged.passUnretained(event)
}

guard AXIsProcessTrusted() else {
    emit(["event": "fatal", "message": L("native.005")])
    exit(2)
}
let mask = (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.leftMouseUp.rawValue) | (1 << CGEventType.rightMouseDown.rawValue) | (1 << CGEventType.keyDown.rawValue)
tap = CGEvent.tapCreate(tap: .cgAnnotatedSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                        eventsOfInterest: CGEventMask(mask), callback: callback, userInfo: nil)
guard let tap else {
    emit(["event": "fatal", "message": L("native.006")])
    exit(3)
}
let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
CGEvent.tapEnable(tap: tap, enable: true)
emit(["event": "ready"])
let parentPID = getppid()
_ = NSApplication.shared
NSApp.setActivationPolicy(.accessory)
let focusObserver = NSWorkspace.shared.notificationCenter.addObserver(forName:NSWorkspace.didDeactivateApplicationNotification,object:nil,queue:.main) { _ in invalidatePasteMenu() }
let exitObserver = NSWorkspace.shared.notificationCenter.addObserver(forName:NSWorkspace.didTerminateApplicationNotification,object:nil,queue:.main) { note in
    guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
          let bundle = app.bundleIdentifier,
          OfficeHost(bundle:bundle) != nil || bundle == state()["chemBundle"] as? String else { return }
    emit(["event":"applicationExited","bundle":bundle])
}
NativeMonitorLoop().run(parentIsAlive:{ getppid() == parentPID && kill(parentPID,0) == 0 },cleanup:{})
