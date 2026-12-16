import Cocoa

/// Moves one window to another Space from the grid.
///
/// macOS 27.3 turned down the operation that did this in one call, so there are three
/// ways, quietest first: that call where it still works; assigning the whole app for a
/// moment, when this is its only window; and otherwise what you'd do by hand, holding the
/// window by its title bar while a desktop shortcut changes Space. That one shows, for about
/// half a second: the grid slides away with the old Space whatever its level.
enum Mover {
    /// Marks Flick's own key presses, so an open grid doesn't take them for yours.
    static let mark: Int64 = 0x666c_6b6d

    /// `done` is on the main thread, with whether the window is now there.
    static func move(_ item: Item, to space: UInt64, done: @escaping (Bool) -> Void) {
        if Spaces.direct {
            let sent = Priv.move(item.id, to: space)
            DispatchQueue.main.async { done(sent) }
            return
        }
        Focuser.inOrder {
            let began = now()
            let ok = assign(item, to: space) || carry(item, to: space)
            Log.write("move \(item.appName): \(ok ? "there" : "not moved") in \(String(format: "%.0f", ms(since: began)))ms")
            DispatchQueue.main.async { done(ok) }
        }
    }

    // MARK: An app's only window

    /// Moves every window an app has, so only for an app with one. Assigning to nothing
    /// straight after lets its next window open where you are.
    private static func assign(_ item: Item, to space: UInt64) -> Bool {
        guard Store.shared.snapshot.filter({ $0.pid == item.pid }).count == 1, !hasOwnAssignment(item.bundleID),
              Priv.assign(item.pid, to: space) else { return false }
        defer { _ = Priv.assign(item.pid, to: 0) }
        return wait(300) { Priv.spaces(of: item.id) == [space] }
    }

    /// "Assign To" in the Dock's menu. Clearing that would undo your own choice.
    private static func hasOwnAssignment(_ bundleID: String?) -> Bool {
        guard let bundleID,
              let all = CFPreferencesCopyAppValue("app-bindings" as CFString, "com.apple.spaces" as CFString) as? [String: Any] else { return false }
        return all.keys.contains { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
    }

    // MARK: One of several windows

    private static func carry(_ item: Item, to space: UInt64) -> Bool {
        let frame = liveFrame(item)
        guard let shortcut = Shortcut(to: space), let psn = item.psn,
              let display = Spaces.displays().first(where: { $0.spaces.contains(space) && $0.spaces.contains(item.space) }) else { return false }
        let home = display.current
        let front = Store.shared.snapshot.first { $0.pid == Store.shared.frontPid && $0.space == home }
        let pointer = CGEvent(source: nil)?.location ?? .zero

        if item.space != home, !Spaces.jump(to: item.space, timeout: 600) { return false }
        Priv.front(psn: psn, window: item.id)
        if let ax = item.ax {
            AXUIElementSetMessagingTimeout(ax, 0.25)
            AXUIElementPerformAction(ax, kAXRaiseAction as CFString)
        }
        Overlay.shared.letMouseThrough(true)
        // Your own hand on the trackpad would drag the window about.
        CGAssociateMouseAndMouseCursorPosition(0)
        defer {
            if Spaces.displays().first(where: { $0.id == display.id })?.current != home { Spaces.jump(to: home, timeout: 600) }
            if let front, front.id != item.id, let psn = front.psn {
                Store.shared.committed(front.id, pid: front.pid)
                Priv.front(psn: psn, window: front.id)
            }
            CGWarpMouseCursorPosition(pointer)
            CGAssociateMouseAndMouseCursorPosition(1)
            Overlay.shared.letMouseThrough(false)
            Store.shared.spaceChanged()
        }
        guard let grip = grip(on: item, frame) else { Log.write("move: nowhere safe to hold \(item.appName)"); return false }

        mouse(.mouseMoved, grip)
        usleep(15_000)
        mouse(.leftMouseDown, grip)
        usleep(30_000)
        // A window only counts as held once it has moved, so it goes a little way and back.
        for dx in [2, 4, 6, 8, 5, 2, 0] as [CGFloat] {
            mouse(.leftMouseDragged, CGPoint(x: grip.x + dx, y: grip.y))
            usleep(8_000)
        }
        shortcut.press()
        let there = wait(1500) { Priv.spaces(of: item.id) == [space] }
        mouse(.leftMouseUp, grip)
        usleep(20_000)
        // The first points of a drag don't move a window, so it comes back a little off.
        var origin = frame.origin
        if let ax = item.ax, let value = AXValueCreate(.cgPoint, &origin) {
            AXUIElementSetAttributeValue(ax, kAXPositionAttribute as CFString, value)
        }
        return there && Priv.spaces(of: item.id) == [space]
    }

    /// The grid's own copy can be from partway through the last move.
    private static func liveFrame(_ item: Item) -> CGRect {
        let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], item.id) as? [[String: Any]])?.first
        return (info?[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } ?? item.frame
    }

    /// Somewhere on the title bar that only drags: never a button, a tab or a text field.
    private static func grip(on item: Item, _ frame: CGRect, looking: Bool = false) -> CGPoint? {
        let app = AXUIElementCreateApplication(item.pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        let began = now()
        guard looking || wait(400, { onTop(item, at: CGPoint(x: frame.midX, y: frame.midY)) }) else { return nil }
        for y in [8, 14, 22] as [CGFloat] {
            for x in [0.5, 0.6, 0.7, 0.4, 0.8, 0.3, 0.9, 0.96] as [CGFloat] {
                guard ms(since: began) < 700 else { return nil }
                let p = CGPoint(x: frame.minX + frame.width * x, y: frame.minY + y)
                var hit: AXUIElement?
                guard AXUIElementCopyElementAtPosition(app, Float(p.x), Float(p.y), &hit) == .success, let hit, onlyDrags(hit),
                      looking || onTop(item, at: p) else { continue }
                return p
            }
        }
        return nil
    }

    /// For the self test: where it would hold a window, without touching it.
    static func wouldHold(_ item: Item) -> CGPoint? { grip(on: item, item.frame, looking: true) }

    private static func onlyDrags(_ element: AXUIElement) -> Bool {
        func role(_ e: AXUIElement) -> String? {
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &value) == .success ? value as? String : nil
        }
        func parent(_ e: AXUIElement) -> AXUIElement? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(e, kAXParentAttribute as CFString, &value) == .success, let value,
                  CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return (value as! AXUIElement)
        }
        switch role(element) {
        case "AXWindow", "AXToolbar":
            return true
        case "AXStaticText":   // the title itself
            return ["AXWindow", "AXToolbar"].contains(parent(element).flatMap(role) ?? "")
        case "AXGroup":        // Chrome and Electron draw their own title bars
            return !["AXScrollArea", "AXWebArea"].contains(parent(element).flatMap(role) ?? "AXWebArea")
        default:
            return false
        }
    }

    /// Whether a press there would reach this window. The grid lets the mouse through.
    private static func onTop(_ item: Item, at p: CGPoint) -> Bool {
        DispatchQueue.main.sync {
            let height = NSScreen.screens.first?.frame.height ?? 0
            return NSWindow.windowNumber(at: NSPoint(x: p.x, y: height - p.y), belowWindowWithWindowNumber: 0) == Int(item.id)
        }
    }

    private static func mouse(_ type: CGEventType, _ p: CGPoint) {
        CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
    }

    private static func wait(_ limit: Double, _ ready: () -> Bool) -> Bool {
        let start = now()
        repeat {
            if ready() { return true }
            usleep(1000)
        } while ms(since: start) < limit
        return false
    }

    /// Mission Control's "Switch to Desktop N", with whatever keys you've given it.
    private struct Shortcut {
        let id: Int32, key: CGKeyCode, flags: CGEventFlags

        init?(to space: UInt64) {
            let desktops = Spaces.list().filter { !$0.fullScreen }
            guard let n = desktops.firstIndex(where: { $0.id == space }), n < 16,
                  let keys = Priv.symbolicHotKey(118 + Int32(n)) else { return nil }
            id = 118 + Int32(n)
            key = keys.key
            flags = keys.flags
        }

        func press() {
            let off = !Priv.isSymbolicHotKeyOn(id)
            if off { Priv.setSymbolicHotKeyOn(id, true) }
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: key, keyDown: down)
                event?.flags = flags
                event?.setIntegerValueField(.eventSourceUserData, value: Mover.mark)
                event?.post(tap: .cghidEventTap)
                usleep(12_000)
            }
            if off { Priv.setSymbolicHotKeyOn(id, false) }
        }
    }
}
