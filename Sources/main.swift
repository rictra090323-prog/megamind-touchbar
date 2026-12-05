import AppKit
import CoreImage
import Darwin
import ImageIO
import ObjectiveC.runtime
import os

struct WindowLimit: Decodable {
    let usedPercent: Double
    let windowDurationMins: Int?
    let resetsAt: Double?
    var remaining: Int { Int((100 - min(100, max(0, usedPercent))).rounded()) }
    var name: String {
        switch windowDurationMins { case 300: "5 h"; case 10080: "Vecka"; case let n?: "\(n) min"; default: "Period" }
    }
}
struct Bucket: Decodable { let primary: WindowLimit?; let secondary: WindowLimit? }
struct AccountLimits: Decodable {
    let rateLimits: Bucket?
    let rateLimitsByLimitId: [String: Bucket]?
    var windows: [WindowLimit] {
        let b = rateLimitsByLimitId?["codex"] ?? rateLimits
        return [b?.primary, b?.secondary].compactMap { $0 }
    }
}
struct RPCReply: Decodable { let id: Int?; let result: AccountLimits? }
enum FetchError: Error { case unavailable }

func fetchLimits() throws -> [WindowLimit] {
    let fm = FileManager.default
    let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex") ?? URL(fileURLWithPath: "/Applications/ChatGPT.app")
    let paths = [
        app.appendingPathComponent("Contents/Resources/codex-cli/bin/codex").path,
        "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
        "/opt/homebrew/bin/codex", "/usr/local/bin/codex"
    ]
    guard let path = paths.first(where: { fm.isExecutableFile(atPath: $0) }) else { throw FetchError.unavailable }
    let child = Process(), input = Pipe(), output = Pipe()
    child.executableURL = URL(fileURLWithPath: path)
    child.arguments = ["app-server", "--listen", "stdio://"]
    child.currentDirectoryURL = fm.homeDirectoryForCurrentUser
    child.standardInput = input
    child.standardOutput = output
    child.standardError = FileHandle.nullDevice
    try child.run()
    defer {
        try? input.fileHandleForWriting.close()
        if child.isRunning { child.terminate() }
        try? output.fileHandleForReading.close()
    }
    let messages = """
    {"id":1,"method":"initialize","params":{"clientInfo":{"name":"megamind_touchbar","version":"1.0.0"}}}
    {"method":"initialized"}
    {"id":2,"method":"account/rateLimits/read"}

    """
    try input.fileHandleForWriting.write(contentsOf: Data(messages.utf8))
    let deadline = ProcessInfo.processInfo.systemUptime + 10
    let fd = output.fileHandleForReading.fileDescriptor
    var buffer = Data()
    while ProcessInfo.processInfo.systemUptime < deadline && buffer.count < 262144 {
        let ms = max(0, Int32((deadline - ProcessInfo.processInfo.systemUptime) * 1000))
        var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        if poll(&event, 1, ms) <= 0 { break }
        var bytes = [UInt8](repeating: 0, count: 8192)
        let count = read(fd, &bytes, bytes.count)
        if count <= 0 { break }
        buffer.append(contentsOf: bytes.prefix(count))
        while let newline = buffer.firstIndex(of: 10) {
            let line = Data(buffer[..<newline])
            buffer.removeSubrange(...newline)
            if let reply = try? JSONDecoder().decode(RPCReply.self, from: line), reply.id == 2 {
                guard let windows = reply.result?.windows, !windows.isEmpty else { throw FetchError.unavailable }
                return windows
            }
        }
    }
    throw FetchError.unavailable
}

let accent = NSColor(srgbRed: 0.37, green: 0.83, blue: 1.0, alpha: 1)
let violet = NSColor(srgbRed: 0.67, green: 0.57, blue: 1.0, alpha: 1)

private let cutout = CGRect(x: 38, y: 0, width: 116, height: 200)
private let touchSpriteHeight: CGFloat = 30
private let rawFrames: [CGImage?] = {
    let resources = Bundle.main.executableURL?.deletingLastPathComponent()
        .appendingPathComponent("Resources/NullSignal", isDirectory: true)
    return (0...6).map { frame in
        guard let url = resources?.appendingPathComponent("null-\(frame).png"),
              let file = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(file, 0, nil) else { return nil }
        return image.cropping(to: cutout)
    }
}()
private let robotFrames: [NSImage?] = {
    let context = CIContext(options: [.useSoftwareRenderer: true])
    return rawFrames.map { frame in
        guard let cropped = frame else { return nil }
        let lit = CIImage(cgImage: cropped).applyingFilter("CIGammaAdjust", parameters: ["inputPower": 0.71])
        let result = context.createCGImage(lit, from: lit.extent) ?? cropped
        return NSImage(cgImage: result, size: cutout.size)
    }
}()

func sprite(_ frame: Int, height: CGFloat) -> NSImage {
    let source = robotFrames[frame % robotFrames.count] ?? robotFrames[0]
    let size = NSSize(width: ceil(height * cutout.width / cutout.height), height: height)
    return NSImage(size: size, flipped: false) { rect in
        let art = source ?? NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: "Null Signal")
        art?.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true,
                  hints: [.interpolation: NSImageInterpolation.none])
        return true
    }
}

private let chatAppID = "com.openai.codex"

private let log = Logger(subsystem: "se.richardtran.megamindbar", category: "TouchBar")

/// Only the presentation hooks are private. The contents are ordinary AppKit views.
private enum SystemTouchBar {
    static let modern = NSSelectorFromString("presentSystemModalTouchBar:placement:systemTrayItemIdentifier:")
    static let remove = NSSelectorFromString("dismissSystemModalTouchBar:")
    private static let dfr = dlopen("/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation", RTLD_LAZY)
    static func implementation(_ selector: Selector, arguments: UInt32) -> IMP? {
        guard let method = class_getClassMethod(NSTouchBar.self, selector),
              method_getNumberOfArguments(method) == arguments else { return nil }
        let ret = method_copyReturnType(method)
        defer { free(ret) }
        guard String(cString: ret) == "v" else { return nil }
        return method_getImplementation(method)
    }
    static var available: Bool {
        implementation(remove, arguments: 3) != nil && implementation(modern, arguments: 5) != nil
    }
    static func present(_ bar: NSTouchBar) -> Bool {
        guard implementation(remove, arguments: 3) != nil, let imp = implementation(modern, arguments: 5) else { return false }
        let receiver: AnyObject = NSTouchBar.self as AnyObject
        if let dfr, let symbol = dlsym(dfr, "DFRSystemModalShowsCloseBoxWhenFrontMost") {
            typealias CloseBox = @convention(c) (Bool) -> Void
            unsafeBitCast(symbol, to: CloseBox.self)(false)
        }
        typealias Call = @convention(c) (AnyObject, Selector, AnyObject, Int64, AnyObject?) -> Void
        // Compact system-modal placement leaves room for the native Control Strip.
        unsafeBitCast(imp, to: Call.self)(receiver, modern, bar, 0, nil)
        return true
    }
    static func dismiss(_ bar: NSTouchBar) {
        guard let imp = implementation(remove, arguments: 3) else { return }
        typealias Call = @convention(c) (AnyObject, Selector, AnyObject) -> Void
        unsafeBitCast(imp, to: Call.self)(NSTouchBar.self as AnyObject, remove, bar)
    }
}

private enum DeckPage: Int, CaseIterable {
    case home, focus, usage, cooling

    var controls: [String] {
        switch self {
        case .home: return ["homeStrip"]
        case .focus: return ["back", "clock", "10", "25", "50", "pause", "stop"]
        case .usage: return ["back", "resets", "refresh", "settings"]
        case .cooling: return ["back", "gauges", "throttle", "manual", "auto"]
        }
    }
}

private let amber = NSColor(srgbRed: 1, green: 0.72, blue: 0.36, alpha: 1)
private let mint = NSColor(srgbRed: 0.44, green: 0.95, blue: 0.75, alpha: 1)

private final class ThrottleCell: NSSliderCell {
    override func drawBar(inside rect: NSRect, flipped: Bool) {
        let rail = NSRect(x: rect.minX + 1, y: rect.midY - 2, width: max(1, rect.width - 2), height: 4)
        NSColor(srgbRed: 0.15, green: 0.21, blue: 0.23, alpha: 1).setFill()
        NSBezierPath(roundedRect: rail, xRadius: 2, yRadius: 2).fill()
        let progress = max(0, min(1, (doubleValue - minValue) / max(1, maxValue - minValue)))
        if isEnabled, progress > 0 {
            amber.withAlphaComponent(0.65).setFill()
            NSBezierPath(roundedRect: NSRect(x: rail.minX, y: rail.minY, width: rail.width * progress, height: rail.height),
                         xRadius: 2, yRadius: 2).fill()
        }
        NSColor(white: 0.52, alpha: 0.75).setStroke()
        let scale = NSBezierPath()
        scale.lineWidth = 1
        for tick in 0...8 {
            let x = rail.minX + CGFloat(tick) * rail.width / 8
            scale.move(to: NSPoint(x: x, y: rail.midY + 4))
            scale.line(to: NSPoint(x: x, y: rail.midY + (tick % 4 == 0 ? 9 : 7)))
        }
        scale.stroke()
    }

    override func drawKnob(_ rect: NSRect) {
        let lever = NSRect(x: rect.midX - 7, y: rect.midY - 8, width: 14, height: 16)
        let shell = NSBezierPath(roundedRect: lever, xRadius: 3, yRadius: 3)
        NSColor(srgbRed: 0.11, green: 0.14, blue: 0.16, alpha: 1).setFill()
        shell.fill()
        let trim = isEnabled ? amber : NSColor(white: 0.40, alpha: 1)
        trim.setStroke()
        shell.lineWidth = 1.5
        shell.stroke()
        trim.setFill()
        for offset in [-3.0, 0, 3.0] {
            NSRect(x: lever.minX + 3, y: lever.midY + offset, width: 8, height: 1).fill()
        }
    }
}

private final class ThrottleSlider: NSSlider {
    private(set) var tracking = false
    override func mouseDown(with event: NSEvent) {
        tracking = true
        defer { tracking = false }
        super.mouseDown(with: event)
    }
}

private final class RunnerImage: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class AvatarTaps {
    private var pending: Timer?
    func press(single: @escaping () -> Void, double: () -> Void) {
        if pending != nil {
            cancel()
            double()
        } else {
            let timer = Timer(timeInterval: NSEvent.doubleClickInterval, repeats: false) { [weak self] _ in
                self?.pending = nil
                single()
            }
            pending = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }
    func cancel() { pending?.invalidate(); pending = nil }
}

// A successful write can precede the firmware's updated target register.
private func awaitingTarget(_ reply: FanResponse?, rpm: Int) -> Bool {
    guard let reply, reply.state == .manual, reply.requested == rpm,
          let reading = reply.reading, reading.mode == 1, reading.safeToOverride,
          let target = reading.target else { return false }
    return abs(target - rpm) > 100
}

final class App: NSObject, NSApplicationDelegate, NSTouchBarDelegate {
    private var page: DeckPage = .home
    private var systemBar: NSTouchBar?
    private var transition = 0
    private var sleeping = false
    private var observers: [NSObjectProtocol] = []
    private var controls: [String: NSButton] = [:]
    private let avatarTaps = AvatarTaps()
    private weak var homeStrip: NSView?
    private var runner: RunnerImage?
    private var runTimer: Timer?
    private var avatar: NSButton?
    private var clock: NSTextField?
    private var resetClock: NSTextField?
    private var temperatures: NSTextField?
    private var tachometer: NSTextField?
    private var throttleText: NSTextField?
    private var throttle: ThrottleSlider?
    private var nextVisibilityCheck = ProcessInfo.processInfo.systemUptime
    private var visibilityDelay = 2.0
    private var fanTimer: Timer?
    private var refreshTimer: Timer?
    private var focusTimer: Timer?
    private var danceTimer: Timer?
    private var focusEnd: Date?
    private var focusPausedSeconds: Int?
    private var usageUpdated: Date?
    private var limits: [WindowLimit] = []
    private var fetchingUsage = false
    private var failedUsage = false
    private let fanQueue = DispatchQueue(label: "se.richardtran.megamind.touchbar.fan", qos: .utility)
    private var smcReader: SMC? // Accessed only by fanQueue.
    private var fan: FanResponse?
    private var fanPollPending = false
    private var fanActionPending = false
    private var fanRevision = 0
    private var confirmResetUntil: TimeInterval = 0
    private var resetFailed = false
    private var selectedRPM: Int?
    private var fanActivity: NSObjectProtocol?
    private var fanArmed = false {
        didSet {
            guard oldValue != fanArmed else { return }
            if fanArmed {
                fanActivity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                                    reason: "Övervakar manuell fläktstyrning")
            } else if let fanActivity {
                ProcessInfo.processInfo.endActivity(fanActivity)
                self.fanActivity = nil
            }
        }
    }
    private var controlMessage: String?
    private var chatIsFront: Bool { NSWorkspace.shared.frontmostApplication?.bundleIdentifier == chatAppID }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let events = NSWorkspace.shared.notificationCenter
        observers.append(events.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            self?.syncTouchBar()
        })
        observers.append(events.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.sleeping = true
            self?.endFanSession()
            self?.syncTouchBar()
        })
        observers.append(events.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.sleeping = false
            self?.syncTouchBar()
        })
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            guard let self, self.chatIsFront, !self.sleeping else { return }
            self.renderUsage()
            if self.needsUsageRefresh { self.refreshUsage() }
        }
        fanTimer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.chatIsFront && !self.sleeping {
                let now = ProcessInfo.processInfo.systemUptime
                if self.systemBar?.isVisible == true {
                    self.visibilityDelay = 2
                } else if now >= self.nextVisibilityCheck {
                    if let bar = self.systemBar { SystemTouchBar.dismiss(bar) }
                    self.systemBar = nil
                    self.clearControls()
                    self.present(self.page)
                    self.visibilityDelay = min(30, self.visibilityDelay * 2)
                }
            } else if self.systemBar != nil { self.syncTouchBar() }
            guard !self.sleeping else { return }
            if self.fanArmed {
                self.refreshFan(.renew)
            } else if self.page == .cooling && self.chatIsFront {
                self.refreshFan(.status)
            }
        }
        if let fanTimer { RunLoop.main.add(fanTimer, forMode: .common) }
        syncTouchBar()
    }

    func applicationWillTerminate(_ note: Notification) {
        observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        if let systemBar { SystemTouchBar.dismiss(systemBar) }
        endFanSession()
    }

    private func syncTouchBar() {
        if chatIsFront && !sleeping {
            if systemBar == nil { present(page) }
            if needsUsageRefresh { refreshUsage() }
        } else {
            visibilityDelay = 2
            leaveCooling()
            page = .home
            transition += 1
            if let systemBar { SystemTouchBar.dismiss(systemBar) }
            systemBar = nil
            clearControls()
        }
    }

    private func show(_ next: DeckPage) {
        guard chatIsFront, !sleeping, next != page else { return }
        if page == .cooling { leaveCooling() }
        page = next
        transition += 1
        let ticket = transition
        if let systemBar { SystemTouchBar.dismiss(systemBar) }
        systemBar = nil
        clearControls()
        // Presentation is asynchronous in the system Touch Bar host.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.07) { [weak self] in
            guard let self, self.transition == ticket, self.systemBar == nil, self.chatIsFront, !self.sleeping else { return }
            self.present(next)
        }
    }

    private func clearControls() {
        avatarTaps.cancel()
        stopRun()
        danceTimer?.invalidate()
        homeStrip = nil
        controls.removeAll()
        avatar = nil; clock = nil; resetClock = nil
        temperatures = nil; tachometer = nil; throttle = nil; throttleText = nil
    }

    private func newBar(_ page: DeckPage) -> NSTouchBar {
        let bar = NSTouchBar()
        systemBar = bar
        bar.delegate = self
        bar.defaultItemIdentifiers = page.controls.map { NSTouchBarItem.Identifier($0) }
        return bar
    }

    private func present(_ next: DeckPage) {
        nextVisibilityCheck = ProcessInfo.processInfo.systemUptime + visibilityDelay
        guard SystemTouchBar.present(newBar(next)) else {
            systemBar = nil
            log.error("System Touch Bar unavailable")
            return
        }
        log.debug("Displayed page \(next.rawValue)")
        if next == .cooling { refreshFan(.status) }
    }

    @objc private func navigate(_ sender: NSButton) {
        guard controls.values.contains(where: { $0 === sender }), let next = DeckPage(rawValue: sender.tag) else { return }
        show(next)
    }

    private func button(_ title: String, _ action: Selector, tint: NSColor = .labelColor) -> NSButton {
        let view = NSButton(title: title, target: self, action: action)
        view.bezelStyle = .rounded
        view.font = .monospacedSystemFont(ofSize: 13, weight: .semibold)
        view.contentTintColor = tint
        return view
    }

    private func nav(_ title: String, _ next: DeckPage, tint: NSColor) -> NSButton {
        let view = button(title, #selector(navigate(_:)), tint: tint)
        view.tag = next.rawValue
        return view
    }

    private func readout(_ value: String, tint: NSColor, size: CGFloat = 12) -> NSTextField {
        let label = NSTextField(labelWithString: value)
        label.font = .monospacedSystemFont(ofSize: size, weight: .semibold)
        label.textColor = tint
        return label
    }

    func touchBar(_ touchBar: NSTouchBar, makeItemForIdentifier identifier: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        guard touchBar === systemBar else { return nil }
        let item = NSCustomTouchBarItem(identifier: identifier)
        let id = identifier.rawValue
        let view: NSView
        switch id {
        case "homeStrip":
            let buttons = ["dance", "focus", "cooling", "usage"].compactMap {
                (self.touchBar(touchBar, makeItemForIdentifier: NSTouchBarItem.Identifier($0)) as? NSCustomTouchBarItem)?.view
            }
            let stack = NSStackView(views: buttons)
            stack.spacing = 8
            let host = NSView()
            host.addSubview(stack)
            stack.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: host.leadingAnchor),
                stack.trailingAnchor.constraint(lessThanOrEqualTo: host.trailingAnchor),
                stack.centerYAnchor.constraint(equalTo: host.centerYAnchor),
                host.heightAnchor.constraint(equalToConstant: touchSpriteHeight)])
            homeStrip = host
            view = host
        case "dance":
            let icon = button("", #selector(avatarPressed))
            icon.isBordered = false
            icon.focusRingType = .none
            icon.image = sprite(0, height: touchSpriteHeight)
            icon.imagePosition = .imageOnly
            icon.imageScaling = .scaleNone
            icon.widthAnchor.constraint(equalToConstant: 55).isActive = true
            icon.heightAnchor.constraint(equalToConstant: touchSpriteHeight).isActive = true
            icon.setAccessibilityLabel("Null Signal")
            avatar = icon
            view = icon
        case "focus": view = nav("◷ FOKUS", .focus, tint: amber)
        case "usage": view = nav("USAGE", .usage, tint: violet)
        case "cooling": view = nav("✣ KYLNING", .cooling, tint: mint)
        case "back":
            let back = nav("‹", .home, tint: accent)
            back.setAccessibilityLabel("Tillbaka")
            view = back
        case "clock":
            let label = readout("—:—", tint: amber, size: 15)
            clock = label
            view = label
        case "10", "25", "50":
            let preset = button("\(id)m", #selector(selectFocus(_:)), tint: amber)
            preset.setAccessibilityLabel("\(id) minuters fokus")
            preset.tag = Int(id) ?? 0
            view = preset
        case "pause": view = button("Paus", #selector(pauseFocus))
        case "stop": view = button("Avbryt", #selector(stopFocus))
        case "resets":
            let label = readout("Återställning —", tint: accent)
            resetClock = label
            view = label
        case "refresh": view = button("Uppdatera", #selector(refreshUsage))
        case "settings": view = button("Inställningar ↗", #selector(openUsage))
        case "gauges":
            let temps = readout("CPU —  GPU —", tint: mint, size: 11)
            let rpm = readout("FAN — RPM", tint: .white, size: 12)
            temps.toolTip = "Varmaste läsbara CPU- och GPU-sensor"
            rpm.toolTip = "Fläktens uppmätta varvtal"
            let stack = NSStackView(views: [temps, rpm])
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 0
            temperatures = temps; tachometer = rpm
            view = stack
        case "throttle":
            let label = readout("THR · LÄSER", tint: amber, size: 10)
            let slider = ThrottleSlider(frame: .zero)
            slider.cell = ThrottleCell()
            slider.target = self
            slider.action = #selector(setThrottle(_:))
            slider.isContinuous = false
            slider.isEnabled = false
            slider.setAccessibilityLabel("Fläktens målvarvtal i RPM")
            slider.widthAnchor.constraint(equalToConstant: 132).isActive = true
            slider.heightAnchor.constraint(equalToConstant: 18).isActive = true
            let stack = NSStackView(views: [label, slider])
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 0
            throttle = slider; throttleText = label
            view = stack
        case "manual":
            view = button("Manuell", #selector(startManual), tint: amber)
        case "auto":
            let auto = button("AUTO", #selector(autoFan), tint: mint)
            auto.setAccessibilityLabel("Återgå till automatisk fläktstyrning")
            view = auto
        default: return nil
        }
        item.view = view
        if let button = view as? NSButton { controls[id] = button }
        updateFocus()
        renderUsage()
        renderFan()
        return item
    }

    private func endFanSession() {
        fanRevision += 1
        fanActionPending = false
        let owned = fanArmed
        fanArmed = false
        fanQueue.sync {
            if owned { _ = FanSocket.request(.auto) }
        }
    }

    private func leaveCooling() {
        confirmResetUntil = 0
        resetFailed = false
        selectedRPM = nil
        fan = nil
        controlMessage = nil
    }

    private func refreshFan(_ command: FanCommand, selected: Int? = nil) {
        if selected == nil {
            guard !fanPollPending, !fanActionPending else { return }
            fanPollPending = true
        } else {
            fanRevision += 1
            fanActionPending = true
        }
        let revision = fanRevision
        fanQueue.async { [weak self] in
            guard let self else { return }
            var reply = FanSocket.request(command)
            if case .renew = command, reply == nil {
                _ = FanSocket.request(.auto)
            }
            let firstTarget = reply?.reading?.target ?? -1
            if let rpm = selected {
                let started = ProcessInfo.processInfo.systemUptime
                for _ in 0..<8 where awaitingTarget(reply, rpm: rpm) {
                    Thread.sleep(forTimeInterval: 0.075)
                    reply = FanSocket.request(.status)
                    if ProcessInfo.processInfo.systemUptime - started >= 0.8 { break }
                }
            }
            let rejected = selected.map { rpm in
                guard let reply, reply.state == .manual, reply.requested == rpm,
                      reply.reading?.mode == 1, reply.reading?.safeToOverride == true, let target = reply.reading?.target else { return true }
                return abs(target - rpm) > 100
            } ?? false
            if let selected {
                log.notice("Manuell: valt=\(selected) förstaSMCmål=\(firstTarget) svar=\(reply?.state.rawValue ?? "saknas", privacy: .public) begärt=\(reply?.requested ?? -1) läge=\(reply?.reading?.mode ?? -1) SMC-mål=\(reply?.reading?.target ?? -1) uppmätt=\(reply?.reading?.actual ?? -1)")
            }
            let failure = reply?.failure ?? (rejected && reply?.state == .manual ? "SMC-mål ej bekräftat" : nil)
            if let failure { log.notice("Fläktbesked: \(failure, privacy: .public)") }
            if rejected && (reply == nil || reply?.state == .manual || reply?.state == .recovery) {
                reply = FanSocket.request(.auto)
            }
            let noContact = reply == nil
            let response = reply ?? FanResponse(state: .unavailable, reading: self.localReading(), requested: nil)
            DispatchQueue.main.async {
                if selected == nil { self.fanPollPending = false }
                guard self.fanRevision == revision else { return }
                if selected != nil { self.fanActionPending = false }
                self.fan = response
                if response.state != .manual || response.reading?.mode != 1 { self.fanArmed = false }
                if rejected && response.state == .auto && response.reading?.mode == 0 {
                    self.controlMessage = "AUTO · " + (failure ?? "MÅL NEKAT")
                } else if noContact {
                    self.controlMessage = "INGEN KONTAKT"
                } else if selected != nil || response.state != .auto || self.controlMessage?.hasPrefix("AUTO · ") != true {
                    self.controlMessage = nil
                }
                self.renderFan()
            }
        }
    }

    private func localReading() -> FanReading? {
        if smcReader == nil { smcReader = SMC() }
        return smcReader?.snapshot()
    }

    @objc private func setThrottle(_ sender: NSSlider) {
        guard !fanActionPending, chatIsFront, page == .cooling, fan?.canSet == true else { return }
        selectedRPM = sender.integerValue
        log.notice("Reglage: valt RPM=\(sender.integerValue)")
        renderFan()
    }

    private var manualAvailable: Bool {
        guard !fanActionPending, let fan, fan.supportsExplicitReset == true, let reading = fan.reading,
              reading.safeToOverride else { return false }
        return (fan.state == .auto && reading.mode == 0) ||
               (fanArmed && fan.state == .manual && reading.mode == 1)
    }

    @objc private func startManual() {
        guard page == .cooling, chatIsFront, !sleeping, manualAvailable,
              let rpm = throttle?.integerValue, fan?.reading?.range?.contains(rpm) == true else { return }
        controlMessage = "STÄLLER IN"
        fanArmed = true
        refreshFan(.target(rpm), selected: rpm)
        renderFan()
    }

    @objc private func autoFan() {
        guard page == .cooling, chatIsFront, !sleeping else { return }
        let reset = fan?.canResetStoppedFan == true
        if reset {
            let now = ProcessInfo.processInfo.systemUptime
            if now >= confirmResetUntil {
                confirmResetUntil = now + 5
                resetFailed = false
                renderFan()
                return
            }
        } else {
            guard fanArmed || fan?.state == .manual || fan?.state == .recovery else { return }
        }
        confirmResetUntil = 0
        fanRevision += 1
        fanActionPending = true
        controlMessage = "VÄXLAR TILL AUTO"
        renderFan()
        let revision = fanRevision
        // Queue Auto even when a previous target write is still being processed.
        fanQueue.async { [weak self] in
            let response = FanSocket.request(reset ? .explicitReset : .auto)
            DispatchQueue.main.async {
                guard let self, self.fanRevision == revision else { return }
                self.fanActionPending = false
                self.fanArmed = false
                self.controlMessage = response == nil ? "TAPPAD KONTAKT" : nil
                self.resetFailed = ![0, 3].contains(response?.reading?.mode ?? -1)
                self.fan = response
                self.renderFan()
            }
        }
    }

    private func renderFan() {
        let reading = fan?.reading
        let degrees: (Double?) -> String = { value in value.map { "\(Int($0.rounded()))°" } ?? "—" }
        let actual = reading?.actual.map(String.init) ?? "—"
        temperatures?.stringValue = "CPU \(degrees(reading?.cpu))  GPU \(degrees(reading?.gpu))"
        tachometer?.stringValue = "FAN \(actual) RPM"
        let state: String
        switch fan?.state {
        case .auto?: state = reading?.mode == 0 ? "AUTO" : "OBEKRÄFTAT"
        case .manual?: state = "MAN · \(fan?.requested.map(String.init) ?? "—") RPM"
        case .system?: state = "MACOS STYR"
        case .cooldown?:
            if let cpu = reading?.cpu, cpu >= 92 { state = "CPU ≥ 92°" }
            else if let gpu = reading?.gpu, gpu >= 92 { state = "GPU ≥ 92°" }
            else if reading?.cpu == nil { state = "CPU-DATA SAKNAS" }
            else if reading?.gpu == nil { state = "GPU-DATA SAKNAS" }
            else if reading?.actual == nil || reading?.range == nil { state = "FLÄKTDATA SAKNAS" }
            else { state = "MACOS VÄRMESKYDD" }
        case .busy?: state = "OKÄND STYRNING"
        case .recovery?: state = "AUTO EJ BEKRÄFTAT"
        case .unavailable?: state = "ENDAST MÄTNING"
        case nil: state = "LÄSER"
        }
        throttleText?.stringValue = "THR · " + (controlMessage ?? state)
        if reading?.mode == 0 || reading?.mode == 3 { resetFailed = false }
        let stopped = fan?.canResetStoppedFan == true
        let confirming = stopped && ProcessInfo.processInfo.systemUptime < confirmResetUntil
        if confirming { throttleText?.stringValue = "ERSÄTT OKÄND STYRNING?" }
        else if resetFailed { throttleText?.stringValue = "AUTO EJ BEKRÄFTAT" }
        else if fan?.state == .busy && reading?.actual == 0 && reading?.target == 0 {
            throttleText?.stringValue = stopped ? "OKÄND · 0 RPM" : "OKÄND · UPPDATERA HJÄLPARE"
        }
        controls["auto"]?.title = confirming ? "Bekräfta Auto" : (stopped ? "Återställ Auto" : "AUTO")
        controls["auto"]?.contentTintColor = fan?.state == .auto && reading?.mode == 0 ? mint : amber
        controls["auto"]?.isEnabled = (stopped && !fanActionPending) || fanArmed || fan?.state == .manual || fan?.state == .recovery
        if fan != nil && fan?.supportsExplicitReset != true && !stopped && !resetFailed {
            controls["manual"]?.title = "Kräver hjälpare 1.4.4"
        } else { controls["manual"]?.title = "Manuell" }
        controls["manual"]?.isEnabled = false
        guard let throttle else { return }
        guard manualAvailable, let range = reading?.range else { throttle.isEnabled = false; return }
        let minimum = fan?.state == .auto ? max(range.lowerBound, reading?.actual ?? range.lowerBound) : range.lowerBound
        guard minimum < range.upperBound else { throttle.isEnabled = false; return }
        if !throttle.tracking {
            throttle.minValue = Double(minimum)
            throttle.maxValue = Double(range.upperBound)
            throttle.integerValue = min(range.upperBound, max(minimum, selectedRPM ?? fan?.requested ?? reading?.actual ?? minimum))
        }
        controls["manual"]?.isEnabled = true
        if let rpm = selectedRPM, controlMessage == nil { throttleText?.stringValue = state + " · VAL " + String(min(range.upperBound, max(minimum, rpm))) }
        throttle.isEnabled = true
    }

    private var needsUsageRefresh: Bool { usageUpdated.map { Date().timeIntervalSince($0) > 180 } ?? true }

    @objc private func refreshUsage() {
        guard !fetchingUsage else { return }
        fetchingUsage = true
        renderUsage()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = try? fetchLimits()
            DispatchQueue.main.async {
                guard let self else { return }
                self.fetchingUsage = false
                self.failedUsage = result == nil
                if let result { self.limits = result; self.usageUpdated = Date() }
                self.renderUsage()
            }
        }
    }

    private func renderUsage() {
        let prefix = failedUsage ? "~" : ""
        let compact = limits.map { "\($0.name) \(prefix)\($0.remaining)%" }.joined(separator: "  ·  ")
        controls["usage"]?.title = compact.isEmpty ? (fetchingUsage ? "Hämtar…" : "USAGE") : compact
        let now = Date().timeIntervalSince1970
        let resets = limits.compactMap { limit in limit.resetsAt.map { limit.name + " " + Self.timeUntil($0, now: now) } }
        resetClock?.stringValue = resets.isEmpty ? "Återställning —" : "Återställning · " + resets.joined(separator: "  ·  ")
    }

    @objc private func openUsage() {
        if let url = URL(string: "https://chatgpt.com/settings/usage") { NSWorkspace.shared.open(url) }
    }

    static func timeUntil(_ epoch: Double, now: Double) -> String {
        let remaining = epoch - now
        guard remaining.isFinite, remaining > 0 else { return "nu" }
        let minutes = Int(min(525600, ceil(remaining / 60)))
        if minutes >= 1440 { return "\(minutes / 1440)d \((minutes % 1440) / 60)h" }
        if minutes >= 60 { return "\(minutes / 60)h \(minutes % 60)m" }
        return "\(minutes)m"
    }

    @objc private func selectFocus(_ sender: NSButton) {
        guard [10, 25, 50].contains(sender.tag) else { return }
        startFocus(seconds: sender.tag * 60)
    }

    private func startFocus(seconds: Int) {
        focusPausedSeconds = nil
        focusEnd = Date().addingTimeInterval(Double(seconds))
        focusTimer?.invalidate()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.updateFocus() }
        focusTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        updateFocus()
    }

    @objc private func pauseFocus() {
        if let paused = focusPausedSeconds { startFocus(seconds: paused); return }
        guard let end = focusEnd else { return }
        let seconds = Int(ceil(end.timeIntervalSinceNow))
        guard seconds > 0 else { updateFocus(); return }
        focusPausedSeconds = seconds
        focusEnd = nil
        focusTimer?.invalidate(); focusTimer = nil
        updateFocus()
    }

    @objc private func stopFocus() {
        focusEnd = nil; focusPausedSeconds = nil
        focusTimer?.invalidate(); focusTimer = nil
        updateFocus()
    }

    private func updateFocus() {
        var remaining = focusPausedSeconds
        if let end = focusEnd {
            let seconds = Int(ceil(end.timeIntervalSinceNow))
            if seconds > 0 { remaining = seconds }
            else {
                focusEnd = nil
                focusTimer?.invalidate(); focusTimer = nil
                NSSound.beep()
                danceNow()
            }
        }
        let paused = focusPausedSeconds != nil
        let time = remaining.map { String(format: "%02d:%02d", $0 / 60, $0 % 60) }
        clock?.stringValue = (paused ? "Ⅱ " : "") + (time ?? "—:—")
        controls["focus"]?.title = time.map { (paused ? "Ⅱ " : "◷ ") + $0 } ?? "◷ FOKUS"
        controls["pause"]?.title = paused ? "Fortsätt" : "Paus"
        controls["pause"]?.isEnabled = remaining != nil
        controls["stop"]?.isEnabled = remaining != nil
    }

    @objc private func avatarPressed() {
        avatarTaps.press(single: { [weak self] in self?.danceNow() },
                         double: { [weak self] in self?.runAcross() })
    }

    private func stopRun() {
        runTimer?.invalidate()
        runTimer = nil
        runner?.removeFromSuperview()
        runner = nil
        avatar?.image = sprite(0, height: touchSpriteHeight)
    }

    private func runAcross() {
        stopRun()
        danceTimer?.invalidate()
        guard let host = homeStrip, let avatar, chatIsFront, systemBar?.isVisible == true,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let image = RunnerImage()
        image.image = sprite(0, height: touchSpriteHeight)
        image.frame.size = image.image!.size
        image.setAccessibilityElement(false)
        host.addSubview(image)
        runner = image
        avatar.image = nil
        let start = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self, weak host] timer in
            guard let self, let host, self.chatIsFront, self.systemBar?.isVisible == true,
                  !self.sleeping, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
                timer.invalidate(); self?.stopRun(); return
            }
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            let fraction = min(1, elapsed / 1.1)
            image.frame.origin = NSPoint(x: fraction * max(0, host.bounds.width - image.frame.width),
                                         y: (host.bounds.height - image.frame.height) / 2)
            image.image = sprite(Int(elapsed * 12) % 7, height: touchSpriteHeight)
            if elapsed >= 1.16 { self.stopRun() }
        }
        runTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func danceNow() {
        danceTimer?.invalidate()
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            avatar?.image = sprite(0, height: touchSpriteHeight)
            return
        }
        var tick = 0
        danceTimer = Timer.scheduledTimer(withTimeInterval: 0.105, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            tick += 1
            let frame = tick >= 22 ? 0 : [1, 2, 3, 4, 0, 5, 6, 5][(tick - 1) % 8]
            self.avatar?.image = sprite(frame, height: touchSpriteHeight)
            if tick >= 22 { timer.invalidate() }
        }
    }

    func selfTest() -> Bool {
        var singles = 0
        var doubles = 0
        let press = { self.avatarTaps.press(single: { singles += 1 }, double: { doubles += 1 }) }
        press(); press()
        press(); clearControls()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: NSEvent.doubleClickInterval + 0.05))
        guard singles == 0, doubles == 1, RunnerImage().hitTest(.zero) == nil else { return false }
        press()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: NSEvent.doubleClickInterval + 0.05))
        guard singles == 1, doubles == 1 else { return false }
        for page in DeckPage.allCases {
            clearControls()
            let bar = newBar(page)
            for id in bar.defaultItemIdentifiers {
                guard touchBar(bar, makeItemForIdentifier: id) is NSCustomTouchBarItem else { return false }
            }
            if page == .home {
                guard controls["focus"]?.action == #selector(navigate(_:)),
                      controls["focus"]?.tag == DeckPage.focus.rawValue,
                      controls["cooling"]?.action == #selector(navigate(_:)),
                      controls["cooling"]?.tag == DeckPage.cooling.rawValue,
                      avatar?.image?.size.height == touchSpriteHeight, avatar?.isBordered == false else { return false }
            }
            if page == .focus {
                for minutes in [10, 25, 50] {
                    guard let preset = controls[String(minutes)], let action = preset.action,
                          NSApp.sendAction(action, to: preset.target, from: preset),
                          focusEnd != nil else { return false }
                    pauseFocus()
                    guard focusPausedSeconds == minutes * 60, focusEnd == nil else { return false }
                    pauseFocus()
                    guard focusPausedSeconds == nil, focusEnd != nil else { return false }
                    stopFocus()
                    guard focusPausedSeconds == nil, focusEnd == nil else { return false }
                }
            }
            if page == .cooling {
                guard controls["manual"]?.action == #selector(startManual) else { return false }
                var reading = FanReading(cpu: 45, gpu: 40, actual: 1200, minimum: 1199, maximum: 7199, mode: 0, target: 1200)
                for (state, mode, allowed) in [(FanResponse.State.auto, 0, true), (.auto, 1, false), (.busy, 1, false), (.cooldown, 0, false)] {
                    reading.mode = mode
                    fan = FanResponse(state: state, reading: reading, requested: nil, supportsExplicitReset: true)
                    renderFan()
                    guard controls["manual"]?.isEnabled == allowed, throttle?.isEnabled == allowed,
                          tachometer?.stringValue.contains("1200") == true,
                          (throttleText?.stringValue == "THR · AUTO") == (state == .auto && mode == 0) else { return false }
                }
                fan = FanResponse(state: .busy, reading: FanReading(actual: 0, mode: 1, target: 0),
                                  requested: nil, supportsExplicitReset: true)
                renderFan()
                let stoppedFan = fan
                fan = FanResponse(state: .cooldown, reading: FanReading(cpu: 36, actual: 0, mode: 0), requested: nil)
                renderFan()
                guard throttleText?.stringValue.contains("GPU-DATA SAKNAS") == true, controls["manual"]?.isEnabled == false else { return false }
                fan = stoppedFan
                renderFan()
                guard controls["auto"]?.title == "Återställ Auto", controls["auto"]?.isEnabled == true,
                      controls["manual"]?.isEnabled == false else { return false }
                confirmResetUntil = ProcessInfo.processInfo.systemUptime + 5
                renderFan()
                guard controls["auto"]?.title == "Bekräfta Auto" else { return false }
                confirmResetUntil = 0
                guard throttle?.cell is ThrottleCell, throttle?.isContinuous == false,
                      controls["auto"]?.action == #selector(autoFan) else { return false }
            }
        }
        return true
    }
}
if CommandLine.arguments.contains("--check-assets") {
    let ok = rawFrames.allSatisfy { frame in
        guard let frame else { return false }
        return frame.width == Int(cutout.width) && frame.height == Int(cutout.height) &&
            [.first, .last, .premultipliedFirst, .premultipliedLast].contains(frame.alphaInfo)
    }
    print(ok ? "PASS: seven transparent Null Signal frames" : "FAIL: missing or invalid sprite")
    exit(ok ? 0 : 1)
}

if CommandLine.arguments.contains("--check-features") {
    _ = NSApplication.shared
    let ok = App().selfTest()
    print(ok ? "PASS: direct navigation, cockpit controls and 10/25/50 focus" : "FAIL: app self-check")
    exit(ok ? 0 : 1)
}

if CommandLine.arguments.contains("--check-fan-helper") {
    exit(FanSocket.request(.status)?.reading == nil ? 1 : 0)
}

if CommandLine.arguments.contains("--read-cooling") {
    let response = FanSocket.request(.status) ?? FanResponse(state: .unavailable, reading: SMC()?.snapshot(), requested: nil)
    if let data = try? JSONEncoder().encode(response) { print(String(decoding: data, as: UTF8.self)) }
    exit(response.reading == nil ? 1 : 0)
}

if CommandLine.arguments.contains("--check-touchbar") {
    print("System modal API: " + (SystemTouchBar.available ? "available" : "unavailable"))
    print("Foreground ChatGPT: " + (NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.openai.codex" ? "yes" : "no"))
    exit(SystemTouchBar.available ? 0 : 1)
}

if CommandLine.arguments.contains("--check-usage") {
    do {
        for w in try fetchLimits() { print("\(w.name): \(w.remaining)% remaining") }
        exit(0)
    } catch { fputs("Codex usage unavailable\n", stderr); exit(1) }
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
