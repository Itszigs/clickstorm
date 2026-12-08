import SwiftUI
import AppKit
import ApplicationServices
import os

// MARK: - Helpers

@inline(__always) func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

func fmt(_ v: Double) -> String {
    if v <= 0 { return "0" }
    if v < 0.01 { return String(format: "%.3f", v) }
    if v < 1 { return String(format: "%.2f", v) }
    if v < 10 { return String(format: "%.1f", v) }
    if v < 1_000 { return String(format: "%.0f", v) }
    if v < 1_000_000 { return String(format: "%.1fK", v / 1_000) }
    if v < 1_000_000_000 { return String(format: "%.1fM", v / 1_000_000) }
    return String(format: "%.1fB", v / 1_000_000_000)
}

func keyName(_ code: UInt16, _ chars: String?) -> String {
    let special: [UInt16: String] = [
        49: "Space", 36: "Return", 76: "Enter", 48: "Tab", 51: "Delete", 117: "Fwd Del",
        123: "←", 124: "→", 125: "↓", 126: "↑",
        115: "Home", 119: "End", 116: "PgUp", 121: "PgDn",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
        98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12"
    ]
    if let s = special[code] { return s }
    if let ch = chars?.trimmingCharacters(in: .whitespacesAndNewlines), !ch.isEmpty {
        return ch.uppercased()
    }
    return "Key \(code)"
}

enum Input: Int, CaseIterable { case left, middle, right, key }
enum RecordTarget { case idle, mash, toggle }

struct Config {
    var intervalNs: UInt64 = 100_000_000 // 0 = as fast as possible
    var mask = 1                          // bit0 left, bit1 middle, bit2 right, bit3 key
    var keyCode: UInt16 = 49
}

// MARK: - Engine

final class Clicker: ObservableObject {
    static let magic: Int64 = 0x41435F4B // tags our own synthetic events

    @Published var cps: Double = 10 { didSet { pushConfig() } }
    @Published var maxMode = false { didSet { pushConfig() } }
    @Published var inputs: Set<Input> = [.left] { didSet { pushConfig() } }
    @Published var keyCode: UInt16 = 49 { didSet { pushConfig() } }
    @Published var keyLabel = "Space"
    @Published var toggleCode: UInt16 = 97
    @Published var toggleLabel = "F6"
    @Published var recording: RecordTarget = .idle

    @Published var running = false
    @Published var paused = false
    @Published var pausedReason = ""
    @Published var countdown = 0
    @Published var trusted = AXIsProcessTrusted()
    @Published var alwaysOnTop = true

    @Published var total = 0
    @Published var rate = 0.0
    @Published var lastMaxRate = 0.0

    private let config = OSAllocatedUnfairLock(initialState: Config())
    private let counter = OSAllocatedUnfairLock(initialState: 0)
    private let blockMouse = OSAllocatedUnfairLock(initialState: false)
    private let blockKey = OSAllocatedUnfairLock(initialState: false)

    private var worker: Thread?
    private var pendingToken = 0
    private var lastSampleTime: UInt64 = 0
    private var lastSampleCount = 0
    private var peak = 0.0
    private var firstSample = true

    init() {
        NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            _ = self?.handleKey(event, local: false)
        }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            (self?.handleKey(event, local: true) ?? false) ? nil : event
        }
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.sample() }
        RunLoop.main.add(t, forMode: .common)
        pushConfig()
    }

    // MARK: Derived

    var displayRate: Double {
        if running { return rate }
        if maxMode { return lastMaxRate }
        return min(max(cps, 1), 100_000)
    }

    // MARK: Config

    func toggleInput(_ input: Input) {
        if inputs.contains(input) {
            if inputs.count > 1 { inputs.remove(input) }
        } else {
            inputs.insert(input)
        }
    }

    private func pushConfig() {
        var c = Config()
        let r = min(max(cps, 1), 100_000)
        c.intervalNs = maxMode ? 0 : UInt64(1_000_000_000.0 / r)
        c.mask = inputs.reduce(0) { $0 | (1 << $1.rawValue) }
        c.keyCode = keyCode
        config.withLock { $0 = c }
    }

    // MARK: Hotkeys

    private func handleKey(_ event: NSEvent, local: Bool) -> Bool {
        if let cg = event.cgEvent,
           cg.getIntegerValueField(.eventSourceUserData) == Clicker.magic { return false }

        if local && recording != .idle {
            if event.keyCode != 53 { // Esc cancels recording
                let name = keyName(event.keyCode, event.charactersIgnoringModifiers)
                if recording == .mash {
                    keyCode = event.keyCode
                    keyLabel = name
                } else {
                    toggleCode = event.keyCode
                    toggleLabel = name
                }
            }
            recording = .idle
            return true
        }
        if event.isARepeat { return false }
        if event.keyCode == 53 { // Esc = emergency stop
            if running || countdown > 0 { stop(); return true }
            return false
        }
        if event.keyCode == toggleCode {
            toggle()
            return true
        }
        return false
    }

    // MARK: Control

    @discardableResult
    func ensureTrusted() -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        trusted = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        return trusted
    }

    func toggle() { (running || countdown > 0) ? stop() : start() }

    func startWithDelay(_ seconds: Int) {
        guard ensureTrusted() else { return }
        pendingToken += 1
        countdown = seconds
        tick(pendingToken)
    }

    private func tick(_ token: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self = self, self.pendingToken == token, self.countdown > 0 else { return }
            self.countdown -= 1
            if self.countdown == 0 { self.start() } else { self.tick(token) }
        }
    }

    func start() {
        guard ensureTrusted() else { return }
        pendingToken += 1
        countdown = 0
        counter.withLock { $0 = 0 }
        total = 0
        rate = 0
        peak = 0
        firstSample = true
        lastSampleCount = 0
        lastSampleTime = now()
        running = true

        let t = Thread { [weak self] in self?.workerLoop() }
        t.name = "AutoClicker.worker"
        t.qualityOfService = .userInteractive
        worker = t
        t.start()
    }

    func stop() {
        pendingToken += 1
        countdown = 0
        worker?.cancel()
        worker = nil
        if running && maxMode && peak > 0 { lastMaxRate = peak }
        running = false
        paused = false
        rate = 0
        total = counter.withLock { $0 }
    }

    // MARK: Sampling (main thread, 4x per second)

    private func sample() {
        trusted = AXIsProcessTrusted()
        guard let app = NSApp else { return }

        let frame = app.windows.first(where: { $0.isVisible })?.frame ?? .zero
        let overWindow = frame.contains(NSEvent.mouseLocation)
        let appActive = app.isActive
        blockMouse.withLock { $0 = overWindow }
        blockKey.withLock { $0 = appActive }

        guard running else { return }

        let needsMouse = inputs.contains(.left) || inputs.contains(.middle) || inputs.contains(.right)
        let needsKey = inputs.contains(.key)
        let mouseBlocked = needsMouse && overWindow
        let keyBlocked = needsKey && appActive
        paused = mouseBlocked || keyBlocked
        pausedReason = mouseBlocked ? "Paused: cursor is over this window"
                                    : (keyBlocked ? "Paused: switch to your target app" : "")

        let n = counter.withLock { $0 }
        let t = now()
        let dt = Double(t &- lastSampleTime) / 1_000_000_000
        if dt > 0 {
            let inst = Double(n - lastSampleCount) / dt
            rate = firstSample ? inst : rate * 0.5 + inst * 0.5
            firstSample = false
            peak = max(peak, rate)
        }
        lastSampleTime = t
        lastSampleCount = n
        total = n
    }

    // MARK: Worker (background thread)

    private func workerLoop() {
        let src = CGEventSource(stateID: .hidSystemState)
        var loc = CGEvent(source: nil)?.location ?? .zero

        func tag(_ e: CGEvent) {
            e.setIntegerValueField(.eventSourceUserData, value: Clicker.magic)
        }
        func makeMouse(_ downType: CGEventType, _ upType: CGEventType, _ button: CGMouseButton) -> (CGEvent, CGEvent)? {
            guard let d = CGEvent(mouseEventSource: src, mouseType: downType, mouseCursorPosition: loc, mouseButton: button),
                  let u = CGEvent(mouseEventSource: src, mouseType: upType, mouseCursorPosition: loc, mouseButton: button)
            else { return nil }
            for e in [d, u] {
                tag(e)
                e.setIntegerValueField(.mouseEventClickState, value: 1)
            }
            return (d, u)
        }
        func makeKey(_ code: UInt16) -> (CGEvent, CGEvent)? {
            guard let d = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(code), keyDown: true),
                  let u = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(code), keyDown: false)
            else { return nil }
            tag(d)
            tag(u)
            return (d, u)
        }

        var pairs: [(CGEvent, CGEvent)?] = [
            makeMouse(.leftMouseDown, .leftMouseUp, .left),
            makeMouse(.otherMouseDown, .otherMouseUp, .center),
            makeMouse(.rightMouseDown, .rightMouseUp, .right),
            nil
        ]
        var builtKey: UInt16?
        var turn = 0
        var lastLoc = now()
        var next = now()

        while !Thread.current.isCancelled {
            let cfg = config.withLock { $0 }
            let t0 = now()

            if t0 &- lastLoc > 4_000_000 {
                loc = CGEvent(source: nil)?.location ?? loc
                lastLoc = t0
            }
            if cfg.mask & 8 != 0 && builtKey != cfg.keyCode {
                pairs[3] = makeKey(cfg.keyCode)
                builtKey = cfg.keyCode
            }

            let noMouse = blockMouse.withLock { $0 }
            let noKey = blockKey.withLock { $0 }

            // Round-robin over the selected inputs, skipping any that are currently blocked
            var kind = -1
            for i in 0..<4 {
                let k = (turn + i) & 3
                if cfg.mask & (1 << k) == 0 { continue }
                if (k == 3 ? noKey : noMouse) { continue }
                kind = k
                break
            }
            guard kind >= 0, let p = pairs[kind] else {
                usleep(2_000)
                next = now()
                continue
            }
            turn = kind + 1

            if kind != 3 {
                p.0.location = loc
                p.1.location = loc
            }
            p.0.post(tap: .cghidEventTap)
            p.1.post(tap: .cghidEventTap)
            counter.withLock { $0 += 1 }

            // Pacing (interval 0 = no waiting at all)
            if cfg.intervalNs > 0 {
                next &+= cfg.intervalNs
                let t = now()
                if next > t {
                    let remain = next - t
                    if remain > 400_000 { usleep(UInt32((remain - 200_000) / 1_000)) }
                    while now() < next { }
                } else if t - next > 100_000_000 {
                    next = t
                }
            }
        }
    }
}

// MARK: - Window helper

struct WindowAccessor: NSViewRepresentable {
    var alwaysOnTop: Bool

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.isMovableByWindowBackground = true
            window.titlebarAppearsTransparent = true
            window.level = alwaysOnTop ? .floating : .normal
            window.standardWindowButton(.zoomButton)?.isEnabled = false
        }
    }
}

// MARK: - UI

let cpsFormatter: NumberFormatter = {
    let f = NumberFormatter()
    f.numberStyle = .decimal
    f.minimum = 1
    f.maximum = 100_000
    f.maximumFractionDigits = 0
    return f
}()

struct ContentView: View {
    @EnvironmentObject var c: Clicker

    var body: some View {
        VStack(spacing: 0) {
            topBar.padding(.bottom, 18)
            hero
            Divider().padding(.vertical, 20)
            section("Input") {
                HStack(spacing: 8) {
                    chip(.left, "Left")
                    chip(.middle, "Middle")
                    chip(.right, "Right")
                    chip(.key, "Key")
                }
                HStack {
                    Text("Key to mash").font(.caption).foregroundColor(.secondary)
                    Spacer()
                    keyCap(c.recording == .mash ? "Press a key…" : c.keyLabel, target: .mash)
                }
                .opacity(c.inputs.contains(.key) ? 1 : 0.35)
            }
            section("Speed") {
                HStack(spacing: 2) {
                    segment("Custom", isMax: false)
                    segment("MAX", isMax: true)
                }
                .padding(2)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))

                Group {
                    if c.maxMode {
                        Text("As fast as your Mac and the target app allow. This can make apps lag. Press Esc to stop at any time.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        HStack(spacing: 12) {
                            Slider(value: logSpeed, in: 0...3)
                            TextField("", value: $c.cps, formatter: cpsFormatter)
                                .textFieldStyle(.roundedBorder)
                                .multilineTextAlignment(.trailing)
                                .frame(width: 64)
                            Text("/ sec").font(.caption).foregroundColor(.secondary)
                        }
                    }
                }
                .frame(minHeight: 44, alignment: .topLeading)
            }
            if !c.trusted { permissionNote }
            startButton
            footer
        }
        .padding(.horizontal, 24)
        .padding(.top, 34)
        .padding(.bottom, 20)
        .frame(width: 380)
        .background(Color(nsColor: .windowBackgroundColor))
        .background(WindowAccessor(alwaysOnTop: c.alwaysOnTop))
    }

    // MARK: Top + hero

    private var topBar: some View {
        HStack {
            Text("AutoClicker").font(.system(size: 15, weight: .semibold))
            Spacer()
            Button(action: { c.alwaysOnTop.toggle() }) {
                Image(systemName: c.alwaysOnTop ? "pin.fill" : "pin")
                    .foregroundColor(c.alwaysOnTop ? .accentColor : .secondary)
            }
            .buttonStyle(.plain)
            .help("Keep window on top")
        }
    }

    private var hero: some View {
        VStack(spacing: 16) {
            VStack(spacing: 2) {
                Text(fmt(c.displayRate))
                    .font(.system(size: 64, weight: .light, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                Text(rateCaption).font(.caption).foregroundColor(.secondary)
            }
            HStack(spacing: 0) {
                stat("per ms", c.displayRate / 1_000)
                stat("per min", c.displayRate * 60)
                stat("per hour", c.displayRate * 3_600)
            }
            HStack(spacing: 6) {
                Circle().fill(dotColor).frame(width: 6, height: 6)
                Text(statusText).font(.caption).foregroundColor(.secondary)
            }
        }
    }

    private func stat(_ label: String, _ value: Double) -> some View {
        VStack(spacing: 2) {
            Text(fmt(value))
                .font(.system(size: 18, weight: .medium, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(label).font(.caption2).foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private var rateCaption: String {
        if c.running { return "clicks per second · live" }
        if c.maxMode { return c.lastMaxRate > 0 ? "clicks per second · last max" : "press start to measure your max" }
        return "clicks per second · target"
    }

    private var statusText: String {
        if c.countdown > 0 { return "Starting in \(c.countdown)…" }
        if c.running && c.paused { return c.pausedReason }
        if c.running { return "Running · \(c.total.formatted()) total" }
        if c.total > 0 { return "Stopped · \(c.total.formatted()) total" }
        return "Ready"
    }

    private var dotColor: Color {
        if c.running { return c.paused ? .orange : .green }
        if c.countdown > 0 { return .orange }
        return Color.secondary.opacity(0.5)
    }

    // MARK: Sections

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .tracking(1)
                .foregroundColor(.secondary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 20)
    }

    private func chip(_ input: Input, _ title: String) -> some View {
        let on = c.inputs.contains(input)
        return Button(action: { c.toggleInput(input) }) {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 8)
                    .fill(on ? Color.accentColor : Color.primary.opacity(0.06)))
                .foregroundColor(on ? .white : .primary)
        }
        .buttonStyle(.plain)
    }

    private func segment(_ title: String, isMax: Bool) -> some View {
        let on = c.maxMode == isMax
        return Button(action: { c.maxMode = isMax }) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 6)
                    .fill(on ? Color.primary.opacity(0.14) : Color.clear))
                .foregroundColor(on ? .primary : .secondary)
        }
        .buttonStyle(.plain)
    }

    private func keyCap(_ text: String, target: RecordTarget) -> some View {
        let rec = c.recording == target
        return Button(action: { c.recording = rec ? .idle : target }) {
            Text(text)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6)
                    .fill(rec ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.08)))
                .overlay(RoundedRectangle(cornerRadius: 6)
                    .stroke(rec ? Color.accentColor : Color.clear))
        }
        .buttonStyle(.plain)
        .foregroundColor(.primary)
    }

    private var logSpeed: Binding<Double> {
        Binding(
            get: { log10(min(max(c.cps, 1), 1000)) },
            set: { c.cps = pow(10, $0).rounded() }
        )
    }

    // MARK: Bottom

    private var permissionNote: some View {
        HStack {
            Text("Allow Accessibility so clicking can work.")
                .font(.caption)
                .foregroundColor(.orange)
            Spacer()
            Button(action: {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                    NSWorkspace.shared.open(url)
                }
            }) {
                Text("Open Settings").font(.caption).underline()
            }
            .buttonStyle(.plain)
            .foregroundColor(.accentColor)
        }
        .padding(.bottom, 10)
    }

    private var startButton: some View {
        let active = c.running || c.countdown > 0
        return Button(action: {
            if active { c.stop() } else { c.startWithDelay(3) }
        }) {
            HStack(spacing: 8) {
                Text(c.countdown > 0 ? "Cancel (\(c.countdown))" : (c.running ? "Stop" : "Start"))
                    .font(.system(size: 15, weight: .semibold))
                Text(c.toggleLabel)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.22)))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(RoundedRectangle(cornerRadius: 10).fill(active ? Color.red : Color.accentColor))
            .foregroundColor(.white)
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.defaultAction)
    }

    private var footer: some View {
        HStack {
            Text("Esc stops instantly").font(.caption2).foregroundColor(.secondary)
            Spacer()
            Text("Start / stop key").font(.caption2).foregroundColor(.secondary)
            keyCap(c.recording == .toggle ? "Press a key…" : c.toggleLabel, target: .toggle)
        }
        .padding(.top, 14)
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct AutoClickerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var clicker = Clicker()

    var body: some Scene {
        WindowGroup {
            ContentView().environmentObject(clicker)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .commands { CommandGroup(replacing: .newItem) {} }
    }
}
