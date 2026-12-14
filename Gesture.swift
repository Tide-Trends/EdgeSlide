import Foundation

enum Edge: String, CaseIterable, Codable {
    case left = "Left", right = "Right", top = "Top", bottom = "Bottom"
    var vertical: Bool { self == .left || self == .right }
}

struct AppTarget: Codable, Equatable {
    var path: String
    var name: String
}

enum Action: String, CaseIterable, Codable {
    case off = "Off"
    case brightness = "Brightness"
    case volume = "Volume"
    case mute = "Mute / unmute"
    case play = "Play / pause"
    case tracks = "Change track"
    case seek = "Video seek"
    case tabs = "Switch tabs"
    case history = "Back / forward"
    case pages = "Page up / down"
    case openApp = "Open app"
    case zoom = "Zoom"
    case photos = "Browse photos"
    case stars = "Star rating"
    case flags = "Flag status"
    case guitar = "Find song tabs"
    case playTab = "Play open guitar tab"
    case tone = "Open Tonebridge"

    var isGuitar: Bool {
        self == .guitar || self == .playTab || self == .tone
    }

    var isLightroomOnly: Bool {
        self == .photos || self == .stars || self == .flags
    }

    var isOneShot: Bool {
        [.play, .mute, .tracks, .openApp, .guitar, .playTab, .tone].contains(self)
    }

    static func edgeActions(lightroom: Bool, guitar: Bool) -> [Action] {
        allCases.filter { (lightroom || !$0.isLightroomOnly) && (guitar || !$0.isGuitar) }
    }

    static func cornerActions(guitar: Bool) -> [Action] {
        var list: [Action] = [.off, .openApp, .play, .mute, .tracks]
        if guitar { list.append(contentsOf: [.guitar, .playTab, .tone]) }
        return list
    }

    var hint: String {
        switch self {
        case .off: return "No action"
        case .brightness, .volume: return "Decrease / increase"
        case .mute, .play: return "Once per slide"
        case .tracks: return "Previous / next while playing"
        case .seek: return "← / → in a focused player"
        case .tabs: return "Previous / next tab"
        case .history: return "⌘ [ / ⌘ ]"
        case .pages: return "Page down / page up"
        case .openApp: return "Launch or switch to an app"
        case .zoom: return "⌘ − / ⌘ +"
        case .photos: return "Previous / next"
        case .stars: return "Position sets 0–5 stars"
        case .flags: return "⌘ ↓ / ⌘ ↑"
        case .guitar: return "Ultimate Guitar · current song"
        case .playTab: return "Open tab → Apple Music"
        case .tone: return "Launch guitar effects"
        }
    }
}

enum Direction: String, Codable, CaseIterable {
    case both = "Both", reverse = "Reversed", positive = "Up / right only", negative = "Down / left only"
}

struct Zone: Codable, Equatable {
    var start = 0.0
    var end = 1.0
    var direction = Direction.both
}

enum Pulse: String, CaseIterable, Codable {
    case light = "Light", strong = "Strong", maximum = "Max burst"
}

enum Corner: String, CaseIterable, Codable {
    case topLeft = "Top left", topRight = "Top right", bottomLeft = "Bottom left", bottomRight = "Bottom right"
    var left: Bool { self == .topLeft || self == .bottomLeft }
    var top: Bool { self == .topLeft || self == .topRight }

    var symbol: String {
        switch self {
        case .topLeft: return "arrow.up.left"
        case .topRight: return "arrow.up.right"
        case .bottomLeft: return "arrow.down.left"
        case .bottomRight: return "arrow.down.right"
        }
    }

    func contains(_ horizontal: Double, _ vertical: Double, _ size: Double) -> Bool {
        (0...size).contains(left ? horizontal : 1 - horizontal) && (0...size).contains(top ? 1 - vertical : vertical)
    }
}

struct CornerMap: Codable {
    var size = 0.075
    var interval = 0.30
    var doubles: [Corner: Action] = [.bottomLeft: .mute, .bottomRight: .play]
    var triples: [Corner: Action] = [:]
    var doubleApps: [Corner: AppTarget]?
    var tripleApps: [Corner: AppTarget]?

    func effectiveAction(_ corner: Corner, triple: Bool, guitar: Bool) -> Action {
        let action = (triple ? triples : doubles)[corner] ?? .off
        return (!guitar && action.isGuitar) ? .off : action
    }

    func enabled(_ corner: Corner, guitar: Bool = true) -> Bool {
        effectiveAction(corner, triple: false, guitar: guitar) != .off ||
        effectiveAction(corner, triple: true, guitar: guitar) != .off
    }

    func app(for corner: Corner, triple: Bool) -> AppTarget? {
        (triple ? tripleApps : doubleApps)?[corner]
    }

    mutating func setApp(_ target: AppTarget?, for corner: Corner, triple: Bool) {
        if triple {
            var map = tripleApps ?? [:]
            map[corner] = target
            tripleApps = map
        } else {
            var map = doubleApps ?? [:]
            map[corner] = target
            doubleApps = map
        }
    }
}

struct CornerTaps {
    private(set) var corner: Corner?
    private(set) var touching = false
    private(set) var taps = 0
    private var fresh = true
    private var finger: Int32 = 0
    private var context = ""
    private var began = 0.0
    private var lifted = 0.0
    private var startX = 0.0
    private var startY = 0.0

    mutating func cancel(_ count: Int32) {
        self = CornerTaps()
        fresh = count == 0
    }

    mutating func update(_ count: Int32, _ id: Int32, _ horizontal: Double, _ vertical: Double,
                         _ time: Double, _ target: String, _ map: CornerMap, guitar: Bool = true) -> Bool {
        if count == 0 {
            fresh = true
            guard touching else { return false }
            guard target == context, time - began <= 0.22 else { cancel(0); return true }
            touching = false
            taps += 1
            lifted = time
            return true
        }
        guard count == 1 else { cancel(count); return false }
        if fresh {
            guard let hit = Corner.allCases.first(where: { map.enabled($0, guitar: guitar) && $0.contains(horizontal, vertical, map.size) }) else {
                cancel(count); return false
            }
            if corner != hit || context != target || time - lifted > map.interval { taps = 0 }
            fresh = false; touching = true; finger = id; corner = hit; context = target
            began = time; startX = horizontal; startY = vertical
        }
        guard touching else { return false }
        if id != finger || target != context || time - began > 0.22 || hypot(horizontal - startX, vertical - startY) > 0.035 {
            cancel(count)
        }
        return true
    }
}

struct Options: Codable {
    var corners: CornerMap?
    var pulse: Pulse?
    var guitarExtras: Bool?
    var generalApps: [Edge: AppTarget]?
    var lightroomApps: [Edge: AppTarget]?
    var mapping: CornerMap {
        get { corners ?? CornerMap() }
        set { corners = newValue }
    }
    var showGuitar: Bool {
        get { guitarExtras ?? false }
        set { guitarExtras = newValue }
    }
    var general: [Edge: Zone] = [:]
    var lightroom: [Edge: Zone] = [:]
    var lock = true
    var flick = true
    var feedback = true
    var flickTime = 0.24

    func edgeApp(_ edge: Edge, lightroom: Bool) -> AppTarget? {
        (lightroom ? lightroomApps : generalApps)?[edge]
    }

    mutating func setEdgeApp(_ target: AppTarget?, _ edge: Edge, lightroom: Bool) {
        if lightroom {
            var map = lightroomApps ?? [:]
            map[edge] = target
            lightroomApps = map
        } else {
            var map = generalApps ?? [:]
            map[edge] = target
            generalApps = map
        }
    }
}

struct Gesture {
    private(set) var edge: Edge?
    private var anchor = 0.0
    private var origin = 0.0
    private var previous = 0.0
    private var began = 0.0
    private var pending = false
    private var zone = Zone()
    private var action = Action.off
    private var active = false
    private var fresh = true
    private var finger: Int32 = 0
    private var context = ""
    private var lastRating: Int?

    mutating func cancel(_ count: Int32) {
        self = Gesture()
        fresh = count == 0
    }

    mutating func update(count: Int32, id: Int32, horizontal: Double, vertical: Double,
                         width: Double, step: Double, target: String, actions: [Edge: Action],
                         zones: [Edge: Zone], time: Double, flickTime: Double) -> (Action, Int)? {
        if count == 0 {
            defer { self = Gesture() }
            guard pending, edge != nil, target == context else { return nil }
            let distance = previous - origin
            let elapsed = time - began
            if elapsed <= flickTime && abs(distance) >= 0.115 && abs(distance) >= elapsed * 0.75 {
                return directed(.tracks, distance > 0 ? 1 : -1)
            }
            return slide(previous, step)
        }
        guard count == 1, (0...1).contains(horizontal), (0...1).contains(vertical) else {
            fresh = false; edge = nil; return nil
        }
        let distances: [Edge: Double] = [.left: horizontal, .right: 1 - horizontal, .top: 1 - vertical, .bottom: vertical]
        if fresh {
            fresh = false
            let candidates = Edge.allCases.filter { distances[$0]! <= width }
            guard candidates.count == 1 else { return nil }
            let candidate = candidates[0]
            zone = zones[candidate] ?? Zone()
            origin = candidate.vertical ? vertical : horizontal
            guard (zone.start...zone.end).contains(origin) else { return nil }
            pending = candidate == .bottom && flickTime > 0
            action = actions[candidate] ?? .off
            guard pending || action != .off else { return nil }
            edge = candidate; finger = id; context = target
            anchor = origin; previous = origin; began = time
            return nil
        }
        guard let edge, finger == id, context == target, distances[edge]! <= width + 0.025 else { self.edge = nil; return nil }
        let position = edge.vertical ? vertical : horizontal
        guard (zone.start...zone.end).contains(position) else { self.edge = nil; return nil }
        previous = position
        if pending && time - began <= flickTime { return nil }
        pending = false
        if action == .off { self.edge = nil; return nil }
        return slide(position, step)
    }

    private func directed(_ action: Action, _ amount: Int) -> (Action, Int)? {
        if zone.direction == .positive && amount < 0 || zone.direction == .negative && amount > 0 { return nil }
        return (action, zone.direction == .reverse ? -amount : amount)
    }

    private mutating func slide(_ position: Double, _ step: Double) -> (Action, Int)? {
        guard action != .off else { return nil }
        let delta = position - anchor
        let stride = min(action == .flags ? max(step, 0.14) : step, (zone.end - zone.start) * 0.45)
        if !active && abs(delta) < stride { return nil }
        if action.isOneShot {
            guard !active, let result = directed(action, delta > 0 ? 1 : -1) else { return nil }
            active = true
            return result
        }
        active = true
        if action == .stars {
            guard directed(action, delta > 0 ? 1 : -1) != nil else { return nil }
            let relative = (position - zone.start) / (zone.end - zone.start)
            let rating = min(5, Int(relative * 6))
            guard rating != lastRating else { return nil }
            if let lastRating, abs(relative - Double(max(lastRating, rating)) / 6) < 0.016 { return nil }
            lastRating = rating
            anchor = position
            return (action, zone.direction == .reverse ? 5 - rating : rating)
        }
        let steps = Int(delta / stride)
        guard steps != 0 else { return nil }
        anchor += Double(steps) * stride
        return directed(action, min(3, max(-3, steps)))
    }
}
