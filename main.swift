import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct Preferences: Codable {
    var options: Options?
    var controls: Options {
        get { options ?? Options() }
        set { options = newValue }
    }
    var standard: [Edge: Action] = [.left: .brightness, .right: .volume, .top: .off, .bottom: .seek]
    var lightroom: [Edge: Action] = [.left: .zoom, .right: .stars, .top: .flags, .bottom: .photos]
    var width = 0.055
    var step = 0.065
    var enabled = true
    var useLightroom = true
    var seekAnywhere = false
}

func send(_ action: Action, _ amount: Int, to process: pid_t) {
    let up = amount > 0
    if [.mute, .play, .volume, .brightness].contains(action) {
        let code = action == .mute ? 7 : action == .play ? 16 : action == .volume ? (up ? 0 : 1) : (up ? 2 : 3)
        for _ in 0..<abs(amount) {
            for state in [0xa00, 0xb00] {
                NSEvent.otherEvent(
                    with: .systemDefined,
                    location: .zero,
                    modifierFlags: .init(rawValue: UInt(state)),
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: 0,
                    context: nil,
                    subtype: 8,
                    data1: code << 16 | state,
                    data2: -1
                )?.cgEvent?.post(tap: .cghidEventTap)
            }
        }
        return
    }
    let key: CGKeyCode
    var flags: CGEventFlags = []
    switch action {
    case .tabs: key = 48; flags = up ? .maskControl : [.maskControl, .maskShift]
    case .history: key = up ? 30 : 33; flags = .maskCommand
    case .pages: key = up ? 116 : 121
    case .stars: key = [29, 18, 19, 20, 21, 23][amount]
    case .seek, .photos: key = up ? 124 : 123
    case .zoom: key = up ? 24 : 27; flags = .maskCommand
    case .flags: key = up ? 126 : 125; flags = .maskCommand
    default: return
    }
    for _ in 0..<(action == .stars ? 1 : abs(amount)) {
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)
            event?.flags = flags
            event?.postToPid(process)
        }
    }
}

final class PointerLock {
    private var tapUntil = 0.0
    private var swallowedDown = false
    func reserveTap(_ time: Double) { tapUntil = time + 0.085 }
    private var tap: CFMachPort?
    private var until = 0.0
    func release() { until = 0 }
    func hold(_ time: Double) { until = time + 0.25 }
    func install() -> Bool {
        if let tap, CFMachPortIsValid(tap) {
            if !CGEvent.tapIsEnabled(tap: tap) { CGEvent.tapEnable(tap: tap, enable: true) }
            return CGEvent.tapIsEnabled(tap: tap)
        }
        let callback: CGEventTapCallBack = { _, type, event, info in
            let lock = Unmanaged<PointerLock>.fromOpaque(info!).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                lock.release()
                if let tap = lock.tap { CGEvent.tapEnable(tap: tap, enable: true) }
            } else if type == .leftMouseDown {
                lock.swallowedDown = ProcessInfo.processInfo.systemUptime < lock.tapUntil
                if lock.swallowedDown { return nil }
            } else if type == .leftMouseUp && lock.swallowedDown {
                lock.swallowedDown = false
                return nil
            } else if type == .mouseMoved && ProcessInfo.processInfo.systemUptime < lock.until {
                return nil
            }
            return Unmanaged.passUnretained(event)
        }
        func create(_ location: CGEventTapLocation) -> CFMachPort? {
            CGEvent.tapCreate(
                tap: location,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: (1 << CGEventType.mouseMoved.rawValue) | (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.leftMouseUp.rawValue),
                callback: callback,
                userInfo: Unmanaged.passUnretained(self).toOpaque()
            )
        }
        guard let port = create(.cghidEventTap) ?? create(.cgSessionEventTap) else { return false }
        tap = port
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        return CGEvent.tapIsEnabled(tap: port)
    }
}

func trackScript(_ bundle: String, next: Bool) -> String {
    """
    if application id "\(bundle)" is running then
        tell application id "\(bundle)"
            if player state is playing then
                \(next ? "next" : "previous") track
                return true
            end if
        end tell
    end if
    return false
    """
}

final class Controller: NSObject, ObservableObject, NSApplicationDelegate {
    private static func loadPreferences() -> Preferences {
        var loaded = UserDefaults.standard.data(forKey: "settings").flatMap { try? JSONDecoder().decode(Preferences.self, from: $0) } ?? Preferences()
        if loaded.options?.guitarExtras == nil {
            let hasGuitar = loaded.standard.values.contains(where: \.isGuitar)
                || loaded.lightroom.values.contains(where: \.isGuitar)
                || loaded.controls.mapping.doubles.values.contains(where: \.isGuitar)
                || loaded.controls.mapping.triples.values.contains(where: \.isGuitar)
            if hasGuitar {
                loaded.controls.guitarExtras = true
            }
        }
        return loaded
    }

    @Published var prefs = Controller.loadPreferences() {
        didSet {
            UserDefaults.standard.set(try? JSONEncoder().encode(prefs), forKey: "settings")
            pointer.release()
            cancelTaps(0)
            if prefs.enabled != oldValue.enabled { refreshMenu() }
        }
    }
    @Published var trusted = AXIsProcessTrusted()
    @Published var connected = false
    @Published var point: CGPoint?
    @Published var result = "Slide along an edge"
    @Published var editingLR = false
    @Published var editingCorners = false
    private var gesture = Gesture()
    private var item: NSStatusItem!
    private var window: NSWindow!
    private let pointer = PointerLock()
    @Published var lockReady = false
    @Published var playbackIssue = false
    private var skipping = false
    private var lastFrame = 0.0
    private var sequence = CornerTaps()
    private var pendingTap: DispatchWorkItem?
    private var nextPulse = 0.0
    @Published var launchError = ""

    func pulse() {
        guard prefs.controls.feedback else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= nextPulse else { return }
        let strength = prefs.controls.pulse ?? .maximum
        let count = strength == .light ? 1 : strength == .strong ? 2 : 3
        nextPulse = now + 0.045 * Double(count)
        for index in 0..<count {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(index) * 0.045) {
                guard self.prefs.controls.feedback else { return }
                NSHapticFeedbackManager.defaultPerformer.perform(strength == .light ? .alignment : index == 1 ? .generic : .levelChange, performanceTime: .now)
            }
        }
    }

    func pickApplication(completion: @escaping (AppTarget) -> Void) {
        let panel = NSOpenPanel()
        panel.title = "Choose Application"
        panel.prompt = "Choose"
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false

        let handle: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            let rawName = FileManager.default.displayName(atPath: url.path)
            let name = rawName.hasSuffix(".app") ? String(rawName.dropLast(4)) : rawName
            completion(AppTarget(path: url.path, name: name))
        }

        if let window {
            panel.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(panel.runModal())
        }
    }

    private func openApplication(_ target: AppTarget?) {
        launchError = ""
        guard let target else {
            launchError = "Choose an app for this gesture in EdgeSlide settings."
            return
        }
        guard FileManager.default.fileExists(atPath: target.path) else {
            launchError = "Could not find \(target.name)."
            return
        }
        let url = URL(fileURLWithPath: target.path)
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, error in
            if error != nil {
                DispatchQueue.main.async {
                    self.launchError = "Could not open \(target.name)."
                }
            }
        }
    }

    private func guitar(_ action: Action) {
        let tone = action == .tone
        let bundle = tone ? "com.ultimate-guitar.tonebridgemac" : "com.lukaah.tabsandchords"
        launchError = ""
        if !tone, let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first(where: { !$0.isTerminated }) {
            triggerShortcut(action, app, attempts: 40)
            return
        }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else {
            launchError = "Could not find \(tone ? "Tonebridge" : "Tabs & Chords")."; return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = tone
        NSWorkspace.shared.openApplication(at: url, configuration: config) { app, error in
            DispatchQueue.main.async {
                guard let app, error == nil else { self.launchError = "Could not launch \(url.lastPathComponent)."; return }
                if !tone { self.triggerShortcut(action, app, attempts: 40) }
            }
        }
    }

    private func triggerShortcut(_ action: Action, _ app: NSRunningApplication, attempts: Int) {
        guard prefs.enabled, trusted, !app.isTerminated else { return }
        if !app.isFinishedLaunching {
            guard attempts > 0 else { launchError = "Tabs & Chords did not finish launching."; return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { self.triggerShortcut(action, app, attempts: attempts - 1) }
            return
        }
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: action == .guitar ? 17 : 35, keyDown: down)
            event?.flags = [.maskCommand, .maskAlternate]
            event?.post(tap: .cghidEventTap)
        }
    }

    private func cancelTaps(_ count: Int32) {
        pendingTap?.cancel(); pendingTap = nil
        sequence.cancel(count)
    }

    private func cornerFrame(_ count: Int32, _ identifier: Int32, _ horizontal: Double, _ vertical: Double, _ time: Double, _ target: String, _ testing: Bool, _ app: NSRunningApplication?) -> Bool {
        let map = prefs.controls.mapping
        let showGuitar = prefs.controls.showGuitar
        if count != 0 { pendingTap?.cancel(); pendingTap = nil }
        let wasTouching = sequence.touching
        guard sequence.update(count, identifier, horizontal, vertical, time, target, map, guitar: showGuitar) else { return false }
        gesture.cancel(count)
        pointer.release()
        guard let corner = sequence.corner else { return true }
        if prefs.enabled { pointer.reserveTap(time) }
        if sequence.touching {
            if prefs.enabled && prefs.controls.lock { pointer.hold(time) }
            if !wasTouching {
                if testing { result = "\(corner.rawValue) · \(sequence.taps + 1) taps" }
                if sequence.taps > 0 { pulse() }
            }
            return true
        }
        guard sequence.taps >= 2 else { return true }
        let triple = sequence.taps == 3
        let action = map.effectiveAction(corner, triple: triple, guitar: showGuitar)
        let chosenApp = map.app(for: corner, triple: triple)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.cancelTaps(0)
            guard action != .off, testing == (NSApp.isActive && self.window.isVisible),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == app?.processIdentifier,
                  NSEvent.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return }
            if testing {
                if action == .openApp {
                    self.result = chosenApp.map { "Open \($0.name)" } ?? "Open app (not set)"
                } else {
                    self.result = action == .tracks ? "Next track" : action.rawValue
                }
                return
            }
            guard self.prefs.enabled, self.trusted, let app, !app.isTerminated else { return }
            self.execute(action, 1, app, appTarget: chosenApp)
        }
        pendingTap = work
        if triple { work.perform() } else { DispatchQueue.main.asyncAfter(deadline: .now() + map.interval, execute: work) }
        return true
    }

    private func execute(_ action: Action, _ amount: Int, _ app: NSRunningApplication, appTarget: AppTarget? = nil) {
        switch action {
        case .openApp: openApplication(appTarget)
        case .guitar, .playTab, .tone:
            guard prefs.controls.showGuitar else { return }
            guitar(action)
        case .tracks: skip(amount > 0)
        default: send(action, amount, to: app.processIdentifier)
        }
    }

    func skip(_ next: Bool) {
        guard !skipping else { return }
        let players = ["com.apple.Music", "com.spotify.client"].filter { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty }
        guard !players.isEmpty else { return }
        skipping = true
        DispatchQueue.global(qos: .userInitiated).async {
            var failed = false
            for player in players {
                let task = Process()
                let output = Pipe()
                task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                task.arguments = ["-e", trackScript(player, next: next)]
                task.standardOutput = output
                task.standardError = FileHandle.nullDevice
                do {
                    try task.run()
                    task.waitUntilExit()
                    if task.terminationStatus != 0 { failed = true; continue }
                    if String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).hasPrefix("true") { break }
                } catch { failed = true }
            }
            let issue = failed
            DispatchQueue.main.async { self.skipping = false; self.playbackIssue = issue }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        refreshMenu()
        window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(model: self)))
        window.title = "EdgeSlide"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.setContentSize(NSSize(width: 780, height: 660))
        window.minSize = NSSize(width: 720, height: 540)
        window.isReleasedWhenClosed = false
        window.center()
        connect()
        if trusted { lockReady = pointer.install() }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(wake), name: NSWorkspace.didWakeNotification, object: nil)
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            let access = AXIsProcessTrusted()
            if self.trusted != access { self.trusted = access }
            let ready = access && self.pointer.install()
            if self.lockReady != ready { self.lockReady = ready }
            if self.connected != touchRunning() { self.connected = touchRunning() }
        }
        show()
    }

    @objc func wake() { cancelTaps(0); pointer.release(); gesture = Gesture(); if !touchRunning() { connect() } }

    func connect() {
        connected = startTouch { count, identifier, horizontal, vertical in
            let time = ProcessInfo.processInfo.systemUptime
            DispatchQueue.main.async {
                controller.frame(count, identifier, Double(horizontal), Double(vertical), time)
            }
        }
    }

    @objc func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    @objc func toggle() { prefs.enabled.toggle() }

    func refreshMenu() {
        item.button?.image = NSImage(systemSymbolName: prefs.enabled ? "rectangle.inset.filled" : "pause.circle", accessibilityDescription: "EdgeSlide")
        item.button?.toolTip = "EdgeSlide"
        let menu = NSMenu()
        menu.addItem(withTitle: "EdgeSlide Settings…", action: #selector(show), keyEquivalent: ",").target = self
        menu.addItem(withTitle: prefs.enabled ? "Pause Gestures" : "Resume Gestures", action: #selector(toggle), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit EdgeSlide", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
    }

    func openAccessibilitySettings() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    func frame(_ count: Int32, _ identifier: Int32, _ horizontal: Double, _ vertical: Double, _ time: Double) {
        let testing = NSApp.isActive && window.isVisible
        if testing { point = count == 1 ? CGPoint(x: horizontal, y: vertical) : nil }
        if time - lastFrame > 0.5 { gesture = Gesture(); cancelTaps(0) }
        lastFrame = time
        guard ProcessInfo.processInfo.systemUptime - time < 0.15, NSEvent.pressedMouseButtons == 0,
              NSEvent.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
              testing || (prefs.enabled && trusted && !NSApp.isActive) else {
            cancelTaps(count); pointer.release(); gesture.cancel(count); return
        }
        let app = NSWorkspace.shared.frontmostApplication
        let bundle = app?.bundleIdentifier?.lowercased() ?? ""
        let lightroom = testing ? editingLR : prefs.useLightroom && bundle.hasPrefix("com.adobe.lightroom")
        let target = "\(app?.processIdentifier ?? 0):\(testing):\(lightroom):\(prefs.enabled):\(trusted)"
        if cornerFrame(count, identifier, horizontal, vertical, time, target, testing, app) { return }
        let controls = prefs.controls
        var actions = lightroom ? prefs.lightroom : prefs.standard
        if !controls.showGuitar {
            actions = actions.filter { !$0.value.isGuitar }
        }
        if !testing && !prefs.seekAnywhere && !["com.apple.quicktimeplayerx", "org.videolan.vlc", "com.colliderli.iina", "io.mpv"].contains(bundle) {
            actions = actions.filter { $0.value != .seek }
        }
        let priorEdge = gesture.edge
        let output = gesture.update(
            count: count,
            id: identifier,
            horizontal: horizontal,
            vertical: vertical,
            width: prefs.width,
            step: prefs.step,
            target: target,
            actions: actions,
            zones: lightroom ? controls.lightroom : controls.general,
            time: time,
            flickTime: controls.flick ? controls.flickTime : 0
        )
        if controls.lock && prefs.enabled && gesture.edge != nil { pointer.hold(time) } else { pointer.release() }
        guard let (action, amount) = output else { return }
        let triggerEdge = gesture.edge ?? priorEdge
        let chosenApp = triggerEdge.flatMap { controls.edgeApp($0, lightroom: lightroom) }
        pulse()
        if testing {
            if action == .openApp {
                result = chosenApp.map { "Open \($0.name)" } ?? "Open app (not set)"
            } else if action == .tracks {
                result = amount > 0 ? "Next track" : "Previous track"
            } else if action == .stars {
                result = "\(action.rawValue)  \(amount) ★"
            } else {
                result = "\(action.rawValue)  \(amount > 0 ? "+" : "")\(amount)"
            }
            return
        }
        guard let app, !app.isTerminated else { return }
        execute(action, amount, app, appTarget: chosenApp)
    }
}

// MARK: - Apple-Native Settings UI

enum SettingsPane: String, CaseIterable, Identifiable {
    case general = "General"
    case lightroom = "Lightroom"
    case corners = "Corners"
    case settings = "Settings"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .general: return "hand.draw"
        case .lightroom: return "camera.aperture"
        case .corners: return "hand.tap"
        case .settings: return "gearshape"
        }
    }

    var subtitle: String {
        switch self {
        case .general: return "Edge slide gestures across macOS"
        case .lightroom: return "Automatic profile for Adobe Lightroom"
        case .corners: return "Double and triple tap trackpad corners"
        case .settings: return "Feel, haptics, media, and optional integrations"
        }
    }
}

struct SidebarEffectView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

struct AppPickerControl: View {
    let target: AppTarget?
    let onChoose: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if let target {
                Image(nsImage: NSWorkspace.shared.icon(forFile: target.path))
                    .resizable()
                    .frame(width: 16, height: 16)
                Text(target.name)
                    .font(.callout)
                    .lineLimit(1)
            } else {
                Image(systemName: "app.dashed")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Text("No app selected")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button(target == nil ? "Choose App…" : "Change…", action: onChoose)
                .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

struct StatusBanner: View {
    let symbol: String
    let message: String
    var buttonTitle: String?
    var action: (() -> Void)?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(.orange)
            Text(message)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if let buttonTitle, let action {
                Button(buttonTitle, action: action)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.orange.opacity(0.28), lineWidth: 1))
    }
}

struct TrackpadPreview: View {
    @ObservedObject var model: Controller
    let mode: SettingsPane
    @Binding var selectedEdge: Edge

    private var isLightroom: Bool { mode == .lightroom }
    private var showGuitar: Bool { model.prefs.controls.showGuitar }

    private func edgeAction(_ edge: Edge) -> Action {
        let raw = (isLightroom ? model.prefs.lightroom : model.prefs.standard)[edge] ?? .off
        return (!showGuitar && raw.isGuitar) ? .off : raw
    }

    private func edgeZone(_ edge: Edge) -> Zone {
        (isLightroom ? model.prefs.controls.lightroom : model.prefs.controls.general)[edge] ?? Zone()
    }

    private func edgeStrip(_ edge: Edge, in size: CGSize) -> some View {
        let range = edgeZone(edge)
        let middle = (range.start + range.end) / 2
        let length = max(0.08, range.end - range.start)
        let pxThickness = max(8, min(size.width, size.height) * max(model.prefs.width, 0.045))
        let inset: CGFloat = 5
        let active = edgeAction(edge) != .off || (edge == .bottom && model.prefs.controls.flick)
        let isSelected = mode != .corners && selectedEdge == edge
        let x = edge.vertical
            ? (edge == .left ? inset + pxThickness / 2 : size.width - inset - pxThickness / 2)
            : middle * size.width
        let y = edge.vertical
            ? (1 - middle) * size.height
            : (edge == .top ? inset + pxThickness / 2 : size.height - inset - pxThickness / 2)
        let stripWidth = edge.vertical ? pxThickness : max(10, size.width * length - (inset * 2 + pxThickness))
        let stripHeight = edge.vertical ? max(10, size.height * length - (inset * 2 + pxThickness)) : pxThickness

        let fill: Color = {
            if mode == .corners {
                return active ? Color.primary.opacity(0.08) : Color.primary.opacity(0.03)
            }
            if !active {
                return isSelected ? Color.secondary.opacity(0.28) : Color.primary.opacity(0.06)
            }
            return isSelected ? Color.accentColor : Color.accentColor.opacity(0.30)
        }()

        return RoundedRectangle(cornerRadius: pxThickness / 2.6, style: .continuous)
            .fill(fill)
            .frame(width: stripWidth, height: stripHeight)
            .position(x: x, y: y)
            .contentShape(Rectangle().inset(by: -6))
            .onTapGesture {
                if mode != .corners {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        selectedEdge = edge
                    }
                }
            }
    }

    private func cornerBadge(_ corner: Corner, in size: CGSize) -> some View {
        let map = model.prefs.controls.mapping
        let active = map.enabled(corner, guitar: showGuitar)
        let side = max(14, min(size.width, size.height) * map.size * 1.15)
        let inset: CGFloat = 5
        let x = corner.left ? inset + side / 2 : size.width - inset - side / 2
        let y = corner.top ? inset + side / 2 : size.height - inset - side / 2
        let fill: Color = {
            if mode == .corners {
                return active ? Color.accentColor.opacity(0.88) : Color.primary.opacity(0.07)
            }
            return active ? Color.orange.opacity(0.60) : .clear
        }()

        return RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(fill)
            .frame(width: side, height: side)
            .position(x: x, y: y)
    }

    var body: some View {
        VStack(spacing: 10) {
            GeometryReader { geometry in
                let size = geometry.size
                ZStack {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color.primary.opacity(0.03), Color.primary.opacity(0.065)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                    ForEach(Edge.allCases, id: \.self) { edge in
                        edgeStrip(edge, in: size)
                    }
                    ForEach(Corner.allCases, id: \.self) { corner in
                        cornerBadge(corner, in: size)
                    }
                    VStack(spacing: 5) {
                        Text("LIVE TRACKPAD")
                            .font(.system(size: 10, weight: .semibold))
                            .tracking(1.1)
                            .foregroundStyle(.tertiary)
                        Text(model.result)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                    }
                    if let point = model.point {
                        Circle()
                            .fill(Color.accentColor)
                            .overlay(Circle().stroke(Color.white, lineWidth: 2))
                            .shadow(color: Color.accentColor.opacity(0.45), radius: 5)
                            .frame(width: 14, height: 14)
                            .position(x: point.x * size.width, y: (1 - point.y) * size.height)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(Color.primary.opacity(0.14), lineWidth: 1)
                )
            }
            .frame(width: 312, height: 196)

            Text(mode == .corners
                 ? "Tap a highlighted corner to test here without running actions. Hold Shift to bypass."
                 : "Click an edge to adjust its zone, or slide to preview safely. Hold Shift to bypass.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
    }
}

struct SettingsView: View {
    @ObservedObject var model: Controller
    @State private var pane: SettingsPane = .general
    @State private var selectedEdge: Edge = .right

    private var showGuitar: Bool { model.prefs.controls.showGuitar }

    private func edgeActionBinding(_ edge: Edge, lightroom: Bool) -> Binding<Action> {
        Binding(
            get: {
                let raw = (lightroom ? model.prefs.lightroom : model.prefs.standard)[edge] ?? .off
                return (!showGuitar && raw.isGuitar) ? .off : raw
            },
            set: { value in
                if lightroom { model.prefs.lightroom[edge] = value }
                else { model.prefs.standard[edge] = value }
            }
        )
    }

    private func zoneBinding(_ edge: Edge, lightroom: Bool) -> Binding<Zone> {
        Binding(
            get: { (lightroom ? model.prefs.controls.lightroom : model.prefs.controls.general)[edge] ?? Zone() },
            set: { value in
                if lightroom { model.prefs.controls.lightroom[edge] = value }
                else { model.prefs.controls.general[edge] = value }
            }
        )
    }

    private func cornerActionBinding(_ corner: Corner, triple: Bool) -> Binding<Action> {
        Binding(
            get: { model.prefs.controls.mapping.effectiveAction(corner, triple: triple, guitar: showGuitar) },
            set: { action in
                if triple { model.prefs.controls.mapping.triples[corner] = action }
                else { model.prefs.controls.mapping.doubles[corner] = action }
            }
        )
    }

    private func selectPane(_ next: SettingsPane) {
        pane = next
        model.editingLR = next == .lightroom
        model.editingCorners = next == .corners
        model.result = next == .corners ? "Tap a highlighted corner" : "Slide along an edge"
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 204)
                .background(SidebarEffectView())
            Divider()
            detailPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .windowBackgroundColor))
        }
        .ignoresSafeArea(.container, edges: .top)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.accentColor.gradient)
                        .frame(width: 28, height: 28)
                    Image(systemName: "rectangle.inset.filled")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("EdgeSlide")
                        .font(.headline)
                    Text(model.prefs.enabled ? "Active" : "Paused")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 42)
            .padding(.bottom, 18)

            VStack(spacing: 3) {
                ForEach(SettingsPane.allCases) { item in
                    let selected = pane == item
                    Button {
                        selectPane(item)
                    } label: {
                        HStack(spacing: 9) {
                            Image(systemName: item.symbol)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                                .frame(width: 18)
                            Text(item.rawValue)
                                .font(.system(size: 13, weight: selected ? .semibold : .regular))
                                .foregroundStyle(selected ? Color.primary : Color.primary.opacity(0.85))
                            Spacer()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(selected ? Color.accentColor.opacity(0.15) : Color.clear)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)

            Spacer()

            Divider()
                .padding(.horizontal, 14)

            VStack(alignment: .leading, spacing: 10) {
                Toggle(isOn: $model.prefs.enabled) {
                    Text("Enable Gestures")
                        .font(.callout)
                }
                .toggleStyle(.switch)
                .controlSize(.small)

                Button {
                    selectPane(.settings)
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(model.connected && model.trusted ? Color.green : Color.orange)
                            .frame(width: 7, height: 7)
                        Text(!model.connected ? "Trackpad unavailable" : !model.trusted ? "Accessibility required" : "Ready")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                }
                .buttonStyle(.plain)
            }
            .padding(14)
        }
    }

    private var detailPane: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(pane.rawValue)
                        .font(.title2.weight(.semibold))
                    Text(pane.subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 24)
            .padding(.top, 22)
            .padding(.bottom, 14)

            Divider()

            if hasAlerts {
                alertsStack
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
            }

            Form {
                switch pane {
                case .general:
                    edgeProfileContent(lightroom: false)
                case .lightroom:
                    edgeProfileContent(lightroom: true)
                case .corners:
                    cornersContent
                case .settings:
                    settingsContent
                }
            }
            .formStyle(.grouped)
        }
    }

    private var hasAlerts: Bool {
        !model.connected || !model.trusted || (model.trusted && model.prefs.controls.lock && !model.lockReady) || model.playbackIssue || !model.launchError.isEmpty
    }

    @ViewBuilder
    private var alertsStack: some View {
        if hasAlerts {
            VStack(spacing: 8) {
                if !model.connected {
                    StatusBanner(symbol: "trackpad", message: "Built-in trackpad listener is unavailable.", buttonTitle: "Retry") {
                        model.connect()
                    }
                }
                if !model.trusted {
                    StatusBanner(symbol: "hand.raised.fill", message: "Allow Accessibility permission so EdgeSlide can lock the cursor and trigger actions.", buttonTitle: "Open Settings…") {
                        model.openAccessibilitySettings()
                    }
                }
                if model.trusted && model.prefs.controls.lock && !model.lockReady {
                    StatusBanner(symbol: "cursorarrow.motionlines", message: "Pointer filter is inactive. Confirm Accessibility is enabled, then reopen EdgeSlide.")
                }
                if model.playbackIssue {
                    StatusBanner(symbol: "music.note", message: "Check Music or Spotify access under Privacy & Security → Automation.")
                }
                if !model.launchError.isEmpty {
                    StatusBanner(symbol: "exclamationmark.triangle.fill", message: model.launchError)
                }
            }
        }
    }

    // MARK: - General & Lightroom Panes

    @ViewBuilder
    private func edgeProfileContent(lightroom: Bool) -> some View {
        if lightroom {
            Section {
                Toggle("Switch automatically when Lightroom is frontmost", isOn: $model.prefs.useLightroom)
            }
        }

        Section {
            TrackpadPreview(model: model, mode: lightroom ? .lightroom : .general, selectedEdge: $selectedEdge)
        }

        Section("Edge Actions") {
            let options = Action.edgeActions(lightroom: lightroom, guitar: showGuitar)
            ForEach(Edge.allCases, id: \.self) { edge in
                let actionBinding = edgeActionBinding(edge, lightroom: lightroom)
                let currentAction = actionBinding.wrappedValue
                let appTarget = model.prefs.controls.edgeApp(edge, lightroom: lightroom)
                let isSelected = selectedEdge == edge

                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center, spacing: 12) {
                        Button {
                            withAnimation(.easeInOut(duration: 0.15)) { selectedEdge = edge }
                        } label: {
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(isSelected ? Color.accentColor : Color.clear)
                                    .frame(width: 6, height: 6)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(edge.rawValue)
                                        .font(.body.weight(isSelected ? .semibold : .regular))
                                        .foregroundStyle(.primary)
                                    Text(currentAction == .openApp ? (appTarget.map { "Opens \($0.name)" } ?? "Select an application") : currentAction.hint)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Spacer()

                        Picker(edge.rawValue, selection: actionBinding) {
                            ForEach(options, id: \.self) { action in
                                Text(action.rawValue).tag(action)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 185)
                    }

                    if currentAction == .openApp {
                        AppPickerControl(target: appTarget) {
                            model.pickApplication { chosen in
                                model.prefs.controls.setEdgeApp(chosen, edge, lightroom: lightroom)
                            }
                        }
                        .padding(.leading, 14)
                    }
                }
                .padding(.vertical, 2)
            }
        }

        Section {
            let current = zoneBinding(selectedEdge, lightroom: lightroom)
            let range = current.wrappedValue

            HStack {
                Picker("Edge", selection: $selectedEdge) {
                    ForEach(Edge.allCases, id: \.self) { edge in
                        Text(edge.rawValue).tag(edge)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)

                Button("Reset") {
                    current.wrappedValue = Zone()
                }
                .disabled(range == Zone())
            }

            HStack(spacing: 12) {
                Text("Start")
                    .frame(width: 44, alignment: .leading)
                Slider(value: Binding(
                    get: { range.start },
                    set: { current.start.wrappedValue = min($0, current.wrappedValue.end - 0.15) }
                ), in: 0...1, step: 0.05)
                Text(range.start, format: .percent.precision(.fractionLength(0)))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 42, alignment: .trailing)
            }

            HStack(spacing: 12) {
                Text("End")
                    .frame(width: 44, alignment: .leading)
                Slider(value: Binding(
                    get: { range.end },
                    set: { current.end.wrappedValue = max($0, current.wrappedValue.start + 0.15) }
                ), in: 0...1, step: 0.05)
                Text(range.end, format: .percent.precision(.fractionLength(0)))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 42, alignment: .trailing)
            }

            HStack(spacing: 8) {
                Text(selectedEdge.vertical ? "0% bottom · 100% top" : "0% left · 100% right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Full") {
                    current.wrappedValue = Zone(start: 0, end: 1, direction: range.direction)
                }
                .controlSize(.small)
                Button(selectedEdge.vertical ? "Upper Half" : "Right Half") {
                    current.wrappedValue = Zone(start: 0.5, end: 1, direction: range.direction)
                }
                .controlSize(.small)
                Button(selectedEdge.vertical ? "Lower Half" : "Left Half") {
                    current.wrappedValue = Zone(start: 0, end: 0.5, direction: range.direction)
                }
                .controlSize(.small)
            }

            Picker("Direction", selection: current.direction) {
                ForEach(Direction.allCases, id: \.self) { direction in
                    Text(direction.rawValue).tag(direction)
                }
            }
        } header: {
            Text("Detection Zone · \(selectedEdge.rawValue) Edge")
        }
    }

    // MARK: - Corners Pane

    @ViewBuilder
    private var cornersContent: some View {
        Section {
            TrackpadPreview(model: model, mode: .corners, selectedEdge: $selectedEdge)
        }

        Section("Corner Actions") {
            let options = Action.cornerActions(guitar: showGuitar)
            ForEach(Corner.allCases, id: \.self) { corner in
                let doubleBinding = cornerActionBinding(corner, triple: false)
                let tripleBinding = cornerActionBinding(corner, triple: true)
                let doubleApp = model.prefs.controls.mapping.app(for: corner, triple: false)
                let tripleApp = model.prefs.controls.mapping.app(for: corner, triple: true)
                let isActive = model.prefs.controls.mapping.enabled(corner, guitar: showGuitar)

                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: corner.symbol)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                            .frame(width: 20, height: 20)
                            .background((isActive ? Color.accentColor : Color.secondary).opacity(0.12), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        Text(corner.rawValue)
                            .font(.body.weight(.medium))
                        Spacer()
                        Text(isActive ? "Active" : "Off")
                            .font(.caption)
                            .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Double tap")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Picker("\(corner.rawValue) double tap", selection: doubleBinding) {
                                ForEach(options, id: \.self) { action in
                                    Text(action == .tracks ? "Next track" : action.rawValue).tag(action)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 195)
                        }
                        if doubleBinding.wrappedValue == .openApp {
                            AppPickerControl(target: doubleApp) {
                                model.pickApplication { chosen in
                                    model.prefs.controls.mapping.setApp(chosen, for: corner, triple: false)
                                }
                            }
                        }

                        HStack {
                            Text("Triple tap")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Picker("\(corner.rawValue) triple tap", selection: tripleBinding) {
                                ForEach(options, id: \.self) { action in
                                    Text(action == .tracks ? "Next track" : action.rawValue).tag(action)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 195)
                        }
                        if tripleBinding.wrappedValue == .openApp {
                            AppPickerControl(target: tripleApp) {
                                model.pickApplication { chosen in
                                    model.prefs.controls.mapping.setApp(chosen, for: corner, triple: true)
                                }
                            }
                        }
                    }
                    .padding(.leading, 28)
                }
                .padding(.vertical, 4)
            }
        }

        Section {
            HStack(spacing: 12) {
                Text("Corner size")
                Slider(value: $model.prefs.controls.mapping.size, in: 0.035...0.14, step: 0.005)
                Text(String(format: "%.1f%%", model.prefs.controls.mapping.size * 100))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 48, alignment: .trailing)
            }
            HStack(spacing: 12) {
                Text("Tap window")
                Slider(value: $model.prefs.controls.mapping.interval, in: 0.18...0.42, step: 0.01)
                Text("\(Int((model.prefs.controls.mapping.interval * 1000).rounded())) ms")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 56, alignment: .trailing)
            }
        } header: {
            Text("Sensitivity")
        } footer: {
            Text("Lightly tap the same corner with one finger, lifting between taps. Active corners take priority over edge slides in both profiles. Set both taps to Off to free a corner.")
        }
    }

    // MARK: - Settings Pane

    @ViewBuilder
    private var settingsContent: some View {
        Section("Trackpad Feel") {
            HStack(spacing: 12) {
                Text("Edge width")
                    .frame(width: 108, alignment: .leading)
                Slider(value: $model.prefs.width, in: 0.02...0.10, step: 0.005)
                Text(String(format: "%.1f%%", model.prefs.width * 100))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 48, alignment: .trailing)
            }
            HStack(spacing: 12) {
                Text("Travel per step")
                    .frame(width: 108, alignment: .leading)
                Slider(value: $model.prefs.step, in: 0.03...0.16, step: 0.005)
                Text(String(format: "%.1f%%", model.prefs.step * 100))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 48, alignment: .trailing)
            }
            Toggle(isOn: $model.prefs.controls.lock) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Lock cursor while using edges")
                    Text("Suppresses pointer movement during edge slides and corner taps.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }

        Section("Haptic Feedback") {
            Toggle("Enable haptic feedback", isOn: $model.prefs.controls.feedback)
            HStack(spacing: 12) {
                Text("Strength")
                Spacer()
                Picker("Strength", selection: Binding(
                    get: { model.prefs.controls.pulse ?? .maximum },
                    set: { model.prefs.controls.pulse = $0 }
                )) {
                    ForEach(Pulse.allCases, id: \.self) { strength in
                        Text(strength.rawValue).tag(strength)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 220)
                .disabled(!model.prefs.controls.feedback)

                Button("Test") { model.pulse() }
                    .disabled(!model.prefs.controls.feedback)
            }
        }

        Section("Media & Video") {
            Toggle(isOn: $model.prefs.controls.flick) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Bottom music flicks")
                    Text("Quickly flick right for next or left for previous in Music or Spotify while playing. Slow slides still run the bottom edge action.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if model.prefs.controls.flick {
                HStack(spacing: 12) {
                    Text("Flick window")
                        .frame(width: 108, alignment: .leading)
                    Slider(value: $model.prefs.controls.flickTime, in: 0.15...0.40, step: 0.01)
                    Text("\(Int((model.prefs.controls.flickTime * 1000).rounded())) ms")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 56, alignment: .trailing)
                }
            }
            Toggle(isOn: $model.prefs.seekAnywhere) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Allow video seeking in all apps")
                    Text("Sends ← / → arrow keys in browsers and web players, not just QuickTime, IINA, VLC, and mpv.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }

        Section("Optional Integrations") {
            Toggle(isOn: $model.prefs.controls.showGuitar.animation(.easeInOut(duration: 0.2))) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Guitar & Tabs integrations")
                    Text("Adds optional Ultimate Guitar, Tabs & Chords, and Tonebridge actions to edge and corner menus.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if showGuitar {
                VStack(alignment: .leading, spacing: 10) {
                    guitarFeatureRow(
                        symbol: "music.note.list",
                        title: "Find song tabs",
                        detail: "Triggers Tabs & Chords (⌥⌘T) to open Ultimate Guitar search results for the currently playing song in Apple Music or Spotify."
                    )
                    Divider()
                    guitarFeatureRow(
                        symbol: "play.circle",
                        title: "Play open guitar tab",
                        detail: "Triggers Tabs & Chords (⌥⌘P) to detect the song from your open Ultimate Guitar browser tab and play it in Apple Music."
                    )
                    Divider()
                    guitarFeatureRow(
                        symbol: "guitars",
                        title: "Open Tonebridge",
                        detail: "Launches or switches to Ultimate Guitar Tonebridge for guitar tone effects."
                    )
                }
                .padding(.vertical, 4)
            }
        }

        Section("System Status") {
            statusRow(
                title: "Built-in Trackpad",
                ok: model.connected,
                okLabel: "Connected",
                badLabel: "Unavailable",
                buttonTitle: model.connected ? nil : "Retry",
                action: { model.connect() }
            )
            statusRow(
                title: "Accessibility Permission",
                ok: model.trusted,
                okLabel: "Allowed",
                badLabel: "Required",
                buttonTitle: model.trusted ? nil : "Open Settings…",
                action: { model.openAccessibilitySettings() }
            )
            statusRow(
                title: "Cursor Lock Filter",
                ok: !model.prefs.controls.lock || model.lockReady,
                okLabel: model.prefs.controls.lock ? "Active" : "Disabled",
                badLabel: "Inactive",
                buttonTitle: nil,
                action: {}
            )
        }
    }

    private func guitarFeatureRow(symbol: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 24, height: 24)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout.weight(.medium))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func statusRow(title: String, ok: Bool, okLabel: String, badLabel: String, buttonTitle: String?, action: @escaping () -> Void) -> some View {
        HStack {
            Text(title)
            Spacer()
            HStack(spacing: 6) {
                Circle()
                    .fill(ok ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)
                Text(ok ? okLabel : badLabel)
                    .foregroundStyle(.secondary)
            }
            if let buttonTitle {
                Button(buttonTitle, action: action)
                    .controlSize(.small)
                    .padding(.leading, 8)
            }
        }
    }
}

let controller = Controller()
let application = NSApplication.shared
application.delegate = controller
application.setActivationPolicy(.accessory)
application.run()
