import Cocoa

/// Which screen a window is on, for showing each screen its own windows. Core Graphics
/// throughout, so the key thread can ask: window frames and display bounds share its
/// coordinates, top left origin.
enum Displays {
    struct Screen {
        let id: CGDirectDisplayID
        let bounds: CGRect
    }

    /// The screens with their own picture. A mirror shows another screen's, so it isn't one.
    static func screens() -> [Screen] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count))
            .filter { CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }
            .map { Screen(id: $0, bounds: CGDisplayBounds($0)) }
    }

    /// The screen the switcher opens on: the one with the pointer, or the main one.
    static func target(among screens: [Screen], mainDisplay: Bool) -> CGDirectDisplayID? {
        if mainDisplay { return screens.first { CGDisplayIsMain($0.id) != 0 }?.id ?? screens.first?.id }
        let point = CGEvent(source: nil)?.location ?? .zero
        return screens.first { $0.bounds.contains(point) }?.id ?? screens.first?.id
    }

    /// The screen holding most of the window, or the nearest if it's on none of them.
    static func owner(of frame: CGRect, among screens: [Screen]) -> CGDirectDisplayID? {
        var best: (id: CGDirectDisplayID, area: CGFloat)?
        for s in screens {
            let overlap = frame.intersection(s.bounds)
            let area = overlap.isNull ? 0 : overlap.width * overlap.height
            if area > (best?.area ?? 0) { best = (s.id, area) }
        }
        if let best { return best.id }
        let centre = CGPoint(x: frame.midX, y: frame.midY)
        return screens.min { distance($0.bounds, centre) < distance($1.bounds, centre) }?.id
    }

    private static func distance(_ r: CGRect, _ p: CGPoint) -> CGFloat {
        hypot(max(r.minX - p.x, 0, p.x - r.maxX), max(r.minY - p.y, 0, p.y - r.maxY))
    }

    /// The identifier macOS gives this screen's Spaces, when screens have separate Spaces.
    static func spacesIdentifier(_ id: CGDirectDisplayID) -> String? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String?
    }

    /// The screen to keep to, or nil when there's only one or the setting is off.
    static func only() -> (id: CGDirectDisplayID, screens: [Screen])? {
        let prefs = Prefs.current
        guard prefs.thisDisplayOnly else { return nil }
        let all = screens()
        guard all.count > 1, let id = target(among: all, mainDisplay: prefs.mainDisplay) else { return nil }
        return (id, all)
    }
}
