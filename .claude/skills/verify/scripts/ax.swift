// Accessibility driver for the Nazar verify skill. Compiled once by
// `nazar-app.sh build` into .verify/bin/ax; call it through `nazar-app.sh ax`.
//
// Every command targets one process by PID, so it never touches the user's
// own copy of Nazar. Labels match an element's title, description, value,
// identifier, help (tooltip), or placeholder. Exact match by default; pass --contains for a substring match.
//
//   ax check [--prompt]              exit 1 unless Accessibility and Screen Recording are granted;
//                                    --prompt adds the host app to the Privacy lists
//   ax windows <pid>                 list on-screen windows: id, layer, bounds, title
//   ax dump <pid>                    print the app's AX tree (windows, menus, status item)
//   ax find <pid> <label> [--contains]
//   ax wait <pid> <label> [--contains] [--timeout S]
//   ax gone <pid> <label> [--contains] [--timeout S]   wait until nothing matches
//   ax press <pid> <label> [--contains]       AXPress, or a real click if the element has no AXPress
//   ax click <pid> <label> [--contains]       real left click at the element's center
//   ax doubleclick <pid> <label> [--contains] real double-click at the element's center
//   ax focus <pid> <label> [--contains]       give a field keyboard focus without clicking
//   ax rightclick <pid> <label> [--contains]  real right click at the element's center
//   ax statusitem <pid> [--right|--hover]   click Nazar's menu bar icon, or point at it
//   ax hover <pid> <label> [--contains]     move the pointer onto the element
//   ax scroll <pid> <label> [--contains]    point at the element and scroll down to the end
//   ax type <pid> <text>             type into the focused element
//   ax notice <pid> <text> [action] [--timeout S]   press the notification that contains the text,
//                                    or its button (Allow, Don't Allow). It can belong to any app.
//   ax key <pid> <escape|return|tab|cmd-a|cmd-r|cmd-w>
//
// click, doubleclick, rightclick, hover, and scroll take [--offset X,Y] to use a point that far from the center.
// With AX_SLOW=1 the pointer glides and typing is slow enough to follow on video.

import AppKit
import ApplicationServices

setvbuf(stdout, nil, _IOLBF, 0)

func die(_ msg: String, _ code: Int32 = 1) -> Never {
    FileHandle.standardError.write((msg + "\n").data(using: .utf8)!)
    exit(code)
}

func attr(_ el: AXUIElement, _ name: String) -> AnyObject? {
    var v: AnyObject?
    return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
}

func str(_ el: AXUIElement, _ name: String) -> String? {
    guard let v = attr(el, name) else { return nil }
    if let s = v as? String { return s.isEmpty ? nil : s }
    if let n = v as? NSNumber { return n.stringValue }
    return nil
}

func frame(_ el: AXUIElement) -> CGRect? {
    guard let p = attr(el, kAXPositionAttribute), let s = attr(el, kAXSizeAttribute) else { return nil }
    var pt = CGPoint.zero, sz = CGSize.zero
    AXValueGetValue(p as! AXValue, .cgPoint, &pt)
    AXValueGetValue(s as! AXValue, .cgSize, &sz)
    return CGRect(origin: pt, size: sz)
}

func children(_ el: AXUIElement) -> [AXUIElement] {
    var out = (attr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    // The status item lives in the extras menu bar, which is not a child.
    if let extras = attr(el, "AXExtrasMenuBar"), !out.contains(where: { CFEqual($0, extras) }) {
        out.append(extras as! AXUIElement)
    }
    return out
}

func labels(_ el: AXUIElement) -> [String] {
    [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXIdentifierAttribute, kAXHelpAttribute, kAXPlaceholderValueAttribute]
        .compactMap { str(el, $0) }
        // A switch in a grouped form has no title of its own; a text beside it is its label.
        + (attr(el, kAXTitleUIElementAttribute).map { labels($0 as! AXUIElement) } ?? [])
}

func walk(_ root: AXUIElement, depth: Int = 0, _ visit: (AXUIElement, Int) -> Bool) {
    // visit returns false to stop the walk.
    var stop = false
    func go(_ el: AXUIElement, _ d: Int) {
        if stop || d > 60 { return }
        if !visit(el, d) { stop = true; return }
        for c in children(el) { go(c, d + 1) }
    }
    go(root, depth)
}

func app(_ pidArg: String) -> AXUIElement {
    guard let pid = pid_t(pidArg), NSRunningApplication(processIdentifier: pid) != nil else {
        die("no running process with pid \(pidArg)")
    }
    return AXUIElementCreateApplication(pid)
}

func actions(_ el: AXUIElement) -> [String] {
    var names: CFArray?
    AXUIElementCopyActionNames(el, &names)
    return (names as? [String]) ?? []
}

func canPress(_ el: AXUIElement) -> Bool { actions(el).contains(kAXPressAction) }

func find(_ pidArg: String, _ label: String, contains: Bool, pressable: Bool = false) -> AXUIElement? {
    var hit: AXUIElement?
    walk(app(pidArg)) { el, _ in
        let ls = labels(el)
        // Items of a closed menu have no size. The hidden main menu has its own "Settings…".
        if str(el, kAXRoleAttribute) == kAXMenuItemRole, frame(el)?.isEmpty != false { return true }
        if ls.contains(where: { contains ? $0.localizedCaseInsensitiveContains(label) : $0 == label }),
           !pressable || canPress(el) {
            hit = el
            return false
        }
        return true
    }
    return hit
}

func describe(_ el: AXUIElement) -> String {
    let role = str(el, kAXRoleAttribute) ?? "?"
    let ls = labels(el).map { "\"\($0.replacingOccurrences(of: "\n", with: " "))\"" }.joined(separator: " ")
    let f = frame(el).map { " @\(Int($0.midX)),\(Int($0.midY)) \(Int($0.width))x\(Int($0.height))" } ?? ""
    let en = (attr(el, kAXEnabledAttribute) as? Bool) == false ? " [disabled]" : ""
    return "\(role) \(ls)\(f)\(en)"
}

let slow = ProcessInfo.processInfo.environment["AX_SLOW"] == "1"

func movePointer(to end: CGPoint) {
    func post(_ p: CGPoint) {
        CGEvent(mouseEventSource: CGEventSource(stateID: .hidSystemState), mouseType: .mouseMoved,
                mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
    }
    if slow, let start = CGEvent(source: nil)?.location {
        for i in 1..<40 {
            let t = Double(i) / 40, k = t * t * (3 - 2 * t)
            post(CGPoint(x: start.x + (end.x - start.x) * k, y: start.y + (end.y - start.y) * k))
            usleep(15_000)
        }
    }
    post(end)
}

/// When the last click was released, in seconds since 1970.
var clickedAt = 0.0

func mouse(_ point: CGPoint, right: Bool, clicks: Int = 1) {
    let down: CGEventType = right ? .rightMouseDown : .leftMouseDown
    let up: CGEventType = right ? .rightMouseUp : .leftMouseUp
    let button: CGMouseButton = right ? .right : .left
    let source = CGEventSource(stateID: .hidSystemState)
    func post(_ type: CGEventType, click: Int) {
        let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button)
        e?.flags = []
        e?.setIntegerValueField(.mouseEventClickState, value: Int64(click))
        e?.post(tap: .cghidEventTap)
    }
    movePointer(to: point)
    usleep(slow ? 350_000 : 200_000)
    for click in 1...clicks {
        if click > 1 { usleep(120_000) }
        post(down, click: click)
        usleep(50_000)
        clickedAt = Date().timeIntervalSince1970
        post(up, click: click)
    }
}

func pidAt(_ point: CGPoint) -> Int? {
    var el: AXUIElement?, pid: pid_t = 0
    guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &el) == .success,
          let el, AXUIElementGetPid(el, &pid) == .success else { return nil }
    return Int(pid)
}

// The pid owning the frontmost on-screen window under a point (global, top-left origin).
func ownerAt(_ point: CGPoint) -> (pid: Int, name: String, bounds: CGRect)? {
    let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
    for w in list {  // front to back
        // The Dock keeps a transparent, click-through window over the whole screen.
        if w[kCGWindowOwnerName as String] as? String == "Dock" { continue }
        // On some Macs the pointer is a window too.
        if w[kCGWindowLayer as String] as? Int == Int(CGWindowLevelForKey(.cursorWindow)) { continue }
        guard (w[kCGWindowAlpha as String] as? Double ?? 1) > 0,
              let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
        let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
        if r.contains(point) {
            let pid = w[kCGWindowOwnerPID as String] as? Int ?? 0, name = w[kCGWindowOwnerName as String] as? String ?? "?"
            // Notification Center's window is larger than the notifications in it, and clicks go through the rest.
            if name == "Notification Center", let hit = pidAt(point), hit != pid { continue }
            return (pid, name, r)
        }
    }
    return nil
}

// A real click. Brings the element's window to the front the way a person would,
// then refuses to click if any other app's window still covers the point:
// a blind click there would land in the user's own apps.
// The menu bar (and the status items in it) is drawn by these, not by the app.
let menuBarOwners: Set<String> = ["Window Server", "Control Center", "SystemUIServer"]

func clickCenter(_ el: AXUIElement, pid: pid_t, right: Bool, clicks: Int = 1, raise: Bool = true, menuBar: Bool = false, offset: CGPoint = .zero) {
    guard let f = frame(el) else { die("element has no frame: \(describe(el))") }
    let point = CGPoint(x: f.midX + offset.x, y: f.midY + offset.y)
    if raise {
        NSRunningApplication(processIdentifier: pid)?.activate(options: [])
        if let win = attr(el, kAXWindowAttribute) {
            AXUIElementPerformAction(win as! AXUIElement, kAXRaiseAction as CFString)
        }
    }
    // The window under the point must be the element's own window, not just any
    // window of the app: the dashboard panel floats over Settings.
    let target = attr(el, kAXWindowAttribute).flatMap { frame($0 as! AXUIElement) }
    func ours(_ o: (pid: Int, name: String, bounds: CGRect)?) -> Bool {
        guard let o else { return false }
        if menuBar { return o.pid == Int(pid) || menuBarOwners.contains(o.name) }
        guard o.pid == Int(pid) else { return false }
        guard let t = target else { return true }
        return abs(o.bounds.minX - t.minX) < 3 && abs(o.bounds.minY - t.minY) < 3
            && abs(o.bounds.width - t.width) < 3 && abs(o.bounds.height - t.height) < 3
    }
    var owner = ownerAt(point)
    // A notification that slides away covers the point for a few seconds.
    for _ in 0..<50 where !ours(owner) {
        usleep(100_000)
        owner = ownerAt(point)
    }
    guard ours(owner) else {
        let what = owner.map { $0.pid == Int(pid) ? "another window of this app at \($0.bounds)" : "\($0.name) (pid \($0.pid)) at \($0.bounds)" } ?? "nothing"
        die("refusing to click \(describe(el)): the point is covered by \(what)")
    }
    mouse(point, right: right, clicks: clicks)
}

/// `--offset X,Y` for click, doubleclick, rightclick, hover, and scroll: points right of and below the center.
func offset(_ args: [String]) -> CGPoint {
    guard let i = args.firstIndex(of: "--offset") else { return .zero }
    let parts = i + 1 < args.count ? args[i + 1].split(separator: ",").compactMap { Double($0) } : []
    guard parts.count == 2 else { die("--offset takes X,Y in points") }
    return CGPoint(x: parts[0], y: parts[1])
}

func requireElement(_ args: [String], preferPressable: Bool = false) -> AXUIElement {
    guard args.count >= 4 else { die("usage: ax \(args[1]) <pid> <label> [--contains]") }
    let contains = args.contains("--contains")
    // AX reads of this app sometimes come back partial; look again for 2 s before failing.
    for attempt in 0..<8 {
        // A control and the text beside it can share a label. Take the text only if three reads show no control.
        if let el = find(args[2], args[3], contains: contains, pressable: preferPressable && attempt < 3) { return el }
        usleep(250_000)
    }
    die("not found: \(args[3])")
}

// Keystrokes go to whatever app is in front. Refuse unless it is ours, so a
// failed click before this never types into the user's own apps.
func requireFrontmost(_ pidArg: String) {
    let front = NSWorkspace.shared.frontmostApplication
    guard let pid = pid_t(pidArg), front?.processIdentifier == pid else {
        die("refusing to send keys: the frontmost app is \(front?.localizedName ?? "unknown") (pid \(front?.processIdentifier ?? 0)), not pid \(pidArg)")
    }
}

func key(_ code: CGKeyCode, command: Bool = false) {
    func post(_ code: CGKeyCode, down: Bool, flags: CGEventFlags) {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
        e?.flags = flags
        e?.post(tap: .cghidEventTap)
        usleep(20_000)
    }
    let flags: CGEventFlags = command ? .maskCommand : []
    // Press and release Command itself. With only the flag set, macOS keeps
    // Command down, and every later click and keystroke becomes a Command one.
    if command { post(55, down: true, flags: flags) }
    post(code, down: true, flags: flags)
    post(code, down: false, flags: flags)
    if command { post(55, down: false, flags: []) }
}

let args = CommandLine.arguments
guard args.count >= 2 else { die("usage: see the header of ax.swift") }

switch args[1] {
case "check":
    // --prompt asks macOS to list the host app in System Settings > Privacy & Security,
    // so a person only has to switch it on. It never grants anything itself.
    let prompt = args.contains("--prompt")
    let ax = prompt
        ? AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        : AXIsProcessTrusted()
    let screen = CGPreflightScreenCaptureAccess() || (prompt && CGRequestScreenCaptureAccess())
    print("accessibility=\(ax ? "granted" : "MISSING") screen_recording=\(screen ? "granted" : "MISSING")")
    exit(ax && screen ? 0 : 1)

case "windows":
    guard args.count >= 3, let pid = Int(args[2]) else { die("usage: ax windows <pid>") }
    let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
    for w in list where (w[kCGWindowOwnerPID as String] as? Int) == pid {
        let id = w[kCGWindowNumber as String] as? Int ?? 0
        let layer = w[kCGWindowLayer as String] as? Int ?? 0
        let b = w[kCGWindowBounds as String] as? [String: CGFloat] ?? [:]
        let title = w[kCGWindowName as String] as? String ?? ""
        print("\(id)\tlayer=\(layer)\t\(Int(b["X"] ?? 0)),\(Int(b["Y"] ?? 0)) \(Int(b["Width"] ?? 0))x\(Int(b["Height"] ?? 0))\t\(title)")
    }

case "dump":
    guard args.count >= 3 else { die("usage: ax dump <pid>") }
    walk(app(args[2])) { el, d in
        print(String(repeating: "  ", count: d) + describe(el))
        return true
    }

case "find":
    print(describe(requireElement(args)))

case "wait", "gone":
    guard args.count >= 4 else { die("usage: ax \(args[1]) <pid> <label> [--contains] [--timeout S]") }
    let wantGone = args[1] == "gone"
    let timeout = args.firstIndex(of: "--timeout").flatMap { Double(args[$0 + 1]) } ?? 10
    let deadline = Date().addingTimeInterval(timeout)
    // One read can come back partial, so "gone" needs three misses in a row,
    // each from a read that returned the app's children.
    // A read of the open catalog takes over 3 s, so the deadline does not cut
    // the count short.
    var misses = 0, last = ""
    while Date() < deadline || misses > 0 {
        let el = find(args[2], args[3], contains: args.contains("--contains"))
        if wantGone {
            let readable = !children(app(args[2])).isEmpty
            misses = el == nil && readable ? misses + 1 : 0
            if misses == 3 { print("gone \(args[3])"); exit(0) }
            last = el.map(describe) ?? (readable ? "no match" : "the app returned no elements")
        }
        if !wantGone, let el { print(describe(el)); exit(0) }
        usleep(250_000)
    }
    die("timed out after \(Int(timeout))s waiting for \(wantGone ? "no " : "")\(args[3])\(wantGone ? "; last read: \(last)" : "")")

case "press":
    let el = requireElement(args, preferPressable: true)
    if canPress(el) {
        let r = AXUIElementPerformAction(el, kAXPressAction as CFString)
        // A press that closes its own window can report an error for the element that is now gone.
        // Accept that only if the app still answers and no longer shows the label.
        if r != .success {
            var gone = false
            for _ in 0..<8 where !gone {  // a sheet takes a moment to close
                usleep(250_000)
                gone = str(el, kAXRoleAttribute) == nil && !children(app(args[2])).isEmpty
                    && find(args[2], args[3], contains: args.contains("--contains"), pressable: true) == nil
            }
            if !gone { die("AXPress failed (\(r.rawValue)) on \(args[3])") }
        }
    } else {
        clickCenter(el, pid: pid_t(args[2])!, right: false)
    }
    print("pressed \(str(el, kAXRoleAttribute) == nil ? args[3] + " (now gone)" : describe(el))")

case "focus":
    // Keyboard focus without a click, for a field covered by the floating panel.
    let el = requireElement(args)
    NSRunningApplication(processIdentifier: pid_t(args[2])!)?.activate(options: [])
    if let win = attr(el, kAXWindowAttribute) {
        AXUIElementSetAttributeValue(win as! AXUIElement, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(win as! AXUIElement, kAXRaiseAction as CFString)
    }
    let r = AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    if r != .success { die("could not focus (\(r.rawValue)) \(describe(el))") }
    usleep(200_000)
    print("focused \(describe(el))")

case "click", "doubleclick", "rightclick":
    let el = requireElement(args)
    clickCenter(el, pid: pid_t(args[2])!, right: args[1] == "rightclick", clicks: args[1] == "doubleclick" ? 2 : 1, offset: offset(args))
    print("\(args[1]) \(describe(el)) at \(clickedAt)")

case "hover", "scroll":
    let el = requireElement(args)
    guard let f = frame(el) else { die("element has no frame: \(describe(el))") }
    let by = offset(args)
    movePointer(to: CGPoint(x: f.midX + by.x, y: f.midY + by.y))
    if args[1] == "scroll" {
        for _ in 0..<30 {
            CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -2, wheel2: 0, wheel3: 0)?.post(tap: .cghidEventTap)
            usleep(20_000)
        }
    }
    print("\(args[1]) \(describe(el))")

case "statusitem":
    guard args.count >= 3 else { die("usage: ax statusitem <pid> [--right|--hover]") }
    // AXExtrasMenuBar comes and goes from one read to the next; retry for 5 s.
    var found: AXUIElement?
    for _ in 0..<20 {
        if let extras = attr(app(args[2]), "AXExtrasMenuBar"),
           let first = children(extras as! AXUIElement).first { found = first; break }
        usleep(250_000)
    }
    guard let item = found else {
        die("no menu bar item for pid \(args[2]) after 5s; is the app running and the icon visible?")
    }
    // A real click, not AXPress: the app routes left/right through NSApp.currentEvent.
    // No raise: activating the app first would change what the click does.
    if args.contains("--hover") {
        guard let f = frame(item) else { die("the menu bar item has no frame") }
        movePointer(to: CGPoint(x: f.midX, y: f.midY))
    } else {
        clickCenter(item, pid: pid_t(args[2])!, right: args.contains("--right"), raise: false, menuBar: true)
    }
    print("statusitem \(describe(item))")

case "type":
    guard args.count >= 4 else { die("usage: ax type <pid> <text>") }
    requireFrontmost(args[2])
    for ch in args[3].utf16 {
        var c = ch
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
            e?.flags = []
            e?.keyboardSetUnicodeString(stringLength: 1, unicodeString: &c)
            e?.post(tap: .cghidEventTap)
        }
        usleep(slow ? 130_000 : 15_000)
    }
    print("typed \(args[3].count) chars")

case "key":
    guard args.count >= 4 else { die("usage: ax key <pid> <name>") }
    requireFrontmost(args[2])
    switch args[3] {
    case "escape": key(53)
    case "return": key(36)
    case "tab": key(48)
    case "cmd-a": key(0, command: true)
    case "cmd-r": key(15, command: true)
    case "cmd-w": key(13, command: true)
    default: die("unknown key \(args[3])")
    }
    print("key \(args[3])")

case "notice":
    guard args.count >= 4 else { die("usage: ax notice <pid> <text> [action] [--timeout S]") }
    let button = args.count > 4 && !args[4].hasPrefix("--") ? args[4] : nil
    let timeout = args.firstIndex(of: "--timeout").flatMap { Double(args[$0 + 1]) } ?? 10
    let deadline = Date().addingTimeInterval(timeout)
    repeat {
        for center in NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.notificationcenterui") {
            var hit: (el: AXUIElement, text: String, action: String)?
            walk(AXUIElementCreateApplication(center.processIdentifier)) { el, _ in
                guard str(el, kAXSubroleAttribute)?.hasPrefix("AXNotificationCenter") == true else { return true }
                var words: [String] = []
                walk(el) { part, _ in words += labels(part); return true }
                // A button of a notification is a named action of the notification itself.
                let action = button.map { b in actions(el).first { $0.contains("Name:\(b)\n") } } ?? kAXPressAction
                guard let action, words.contains(where: { $0.localizedCaseInsensitiveContains(args[3]) }) else { return true }
                hit = (el, words.joined(separator: " | "), action)
                return false
            }
            guard let hit else { continue }
            let r = AXUIElementPerformAction(hit.el, hit.action as CFString)
            if r != .success { die("the notification did not take the press (\(r.rawValue)): \(hit.text)") }
            print("pressed \(button ?? "notification"): \(hit.text)")
            exit(0)
        }
        usleep(250_000)
    } while Date() < deadline
    die("no notification contains \(args[3])\(button.map { " and has a button \($0)" } ?? "")")

default:
    die("unknown command \(args[1])")
}
