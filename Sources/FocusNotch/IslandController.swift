import AppKit
import SwiftUI
import Combine

/// Borderless, transparent panel that sits above the menu bar.
final class IslandPanel: NSPanel {
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovable = false
        isFloatingPanel = true
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
    }
    /// Only while a text field is shown; otherwise no keyboard focus (and no focus rings around the buttons).
    var acceptsKeyboard = false
    override var canBecomeKey: Bool { acceptsKeyboard }
    override var canBecomeMain: Bool { false }
}

/// Responds to the first click even when the panel isn't active.
final class FirstMouseHostingView<V: View>: NSHostingView<V> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
final class IslandUIState: ObservableObject {
    @Published var isExpanded = false
    @Published var showSettings = false { didSet { if !showSettings { confirmDelete = false } } }
    /// Settings show the "delete app" confirmation (needs the keyboard, stays open until answered).
    @Published var confirmDelete = false
    @Published var notchSize = CGSize(width: 190, height: 32)
    @Published var hasNotch = true
    /// Completion animation after a focus phase (green check, ~2.5 s).
    @Published var celebrating = false
    /// After a break ends: "Start a new session?" with yes/no (stays until answered).
    @Published var askNextSession = false
    /// Progress bar turned off → no space reserved to the right of the camera when collapsed.
    @Published var compactRight = false

    static let celebrationDuration: TimeInterval = 2.5

    /// Width left and right of the notch when collapsed.
    static let sideWidth: CGFloat = 136
    /// Right side without progress bar: just enough for the rounded edge next to the notch.
    static let compactSideWidth: CGFloat = 10

    /// Only the plain collapsed island can be asymmetric; everything else is centered on the notch.
    private var isCompact: Bool { compactRight && !isExpanded && !askNextSession && !celebrating }

    /// Width of the island to the left and right of the notch.
    var sides: (left: CGFloat, right: CGFloat) {
        let w = size().width - notchSize.width
        if isCompact { return (Self.sideWidth, Self.compactSideWidth) }
        return (w / 2, w / 2)
    }

    /// Horizontal shift of the island so the notch stays in place when the sides differ.
    var offsetX: CGFloat { (sides.right - sides.left) / 2 }

    func size() -> CGSize {
        if isExpanded {
            // Main view as tall as the round timer; settings need more room
            return CGSize(width: max(660, notchSize.width + 2 * Self.sideWidth + 80),
                          height: notchSize.height + (showSettings ? 246 : 136))
        }
        if askNextSession {
            return CGSize(width: notchSize.width + 2 * Self.sideWidth, height: notchSize.height + 82)
        }
        if celebrating {
            return CGSize(width: notchSize.width + 2 * Self.sideWidth, height: notchSize.height + 76)
        }
        if compactRight {
            return CGSize(width: notchSize.width + Self.sideWidth + Self.compactSideWidth, height: notchSize.height)
        }
        return CGSize(width: notchSize.width + 2 * Self.sideWidth, height: notchSize.height)
    }
}

@MainActor
final class IslandController {
    static let windowSize = CGSize(width: 760, height: 320)

    private let panel = IslandPanel()
    private let model = PomodoroModel()
    private let ui = IslandUIState()
    private var mouseTimer: Timer?
    private var enteredAt: Date?
    private var lastInside = Date.distantPast
    private var pinnedUntil = Date.distantPast

    init() {
        let root = IslandView()
            .environmentObject(model)
            .environmentObject(ui)
        let host = FirstMouseHostingView(rootView: root)
        host.sizingOptions = []
        panel.contentView = host
        layout()

        // Briefly expand when a phase ends
        // Commands from the widget (App Intents) – the app is not activated
        for command in FocusCommand.all {
            DistributedNotificationCenter.default().addObserver(
                forName: FocusCommand.notificationName(command), object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { _ = self?.perform(command) }
            }
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier != Bundle.main.bundleIdentifier else { return }
            MainActor.assumeIsolated { self?.previousApp = app }
        }

        // Focus done: show the green check, then close again by itself
        // Focus done → green check. Break done → ask whether to start the next session.
        model.onPhaseFinished = { [weak self] finished in
            guard let self else { return }
            if finished == .focus {
                self.celebrate()
            } else if finished.isBreak {
                self.celebrationEnd?.cancel()
                self.ui.celebrating = false
                self.ui.askNextSession = true
            }
        }

        // Started some other way (header, widget, …) → the question is answered
        phaseObserver = model.$phase.sink { [weak self] phase in
            if phase != .idle { self?.ui.askNextSession = false }
        }

        // Progress bar off → free the space to the right of the camera
        progressBarObserver = model.$settings.map(\.showProgressBar).removeDuplicates().sink { [weak self] shown in
            self?.ui.compactRight = !shown
        }

        // Mirroring setting changed → show/hide right away
        mirroringObserver = model.$settings.map(\.hideWhenMirroring).removeDuplicates().dropFirst().sink { [weak self] _ in
            self?.updateVisibility()
        }

        // Unused for the chosen time → quit (not while someone is looking at the open island)
        model.onInactive = { [weak self] in
            guard let self, !self.ui.isExpanded else { return }
            NSApp.terminate(nil)
        }

        // Delete confirmation: accept keyboard input while it is open, a click elsewhere closes it
        confirmDeleteObserver = ui.$confirmDelete.removeDuplicates().dropFirst().sink { [weak self] shown in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.setKeyboardInput(shown) } }
        }
        NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: panel, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                if self?.ui.confirmDelete == true { self?.ui.confirmDelete = false }
            }
        }

        let t = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.trackMouse() }
        }
        RunLoop.main.add(t, forMode: .common)
        mouseTimer = t
    }

    /// Last active other app – gets focus back after a widget click.
    private var previousApp: NSRunningApplication?

    private var celebrationEnd: DispatchWorkItem?
    private var phaseObserver: AnyCancellable?
    private var progressBarObserver: AnyCancellable?
    private var mirroringObserver: AnyCancellable?
    private var confirmDeleteObserver: AnyCancellable?

    private func setKeyboardInput(_ on: Bool) {
        guard panel.acceptsKeyboard != on else { return }
        panel.acceptsKeyboard = on
        if on {
            panel.makeKey()
        } else {
            // Re-ordering the panel hands the keyboard back to the app the user was in
            panel.orderOut(nil)
            updateVisibility()
        }
    }

    private func celebrate() {
        celebrationEnd?.cancel()
        ui.celebrating = true
        let end = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.ui.celebrating = false } }
        celebrationEnd = end
        DispatchQueue.main.asyncAfter(deadline: .now() + IslandUIState.celebrationDuration, execute: end)
    }

    /// Control via URL (from the widget).
    func handle(url: URL) {
        guard url.scheme == "focusnotch", let command = url.host else { return }
        if command == "settings" {
            ui.askNextSession = false
            ui.showSettings = true
            ui.isExpanded = true
            pinnedUntil = Date().addingTimeInterval(8) // keep open until the mouse arrives
            return
        }
        // Timer actions: don't expand, hand focus back right away
        if perform(command), NSApp.isActive, let app = previousApp, !app.isTerminated { app.activate() }
    }

    /// Runs a timer command. Returns false if the command is unknown.
    @discardableResult
    func perform(_ command: String) -> Bool {
        switch command {
        case "start": model.start()
        case "toggle": model.togglePause()
        case "pause": model.pause()
        case "skip": model.skip()
        case "stop": model.cancel()
        default: return false
        }
        return true
    }

    /// Notch screen, else the built-in display, else the primary display (menu bar).
    /// Never NSScreen.main: that follows the active window and could be a projector.
    private func targetScreen() -> NSScreen {
        NSScreen.screens.first { $0.safeAreaInsets.top > 0 }
            ?? NSScreen.screens.first { Self.displayID($0).map { CGDisplayIsBuiltin($0) != 0 } ?? false }
            ?? NSScreen.screens[0]
    }

    private static func displayID(_ screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    /// True while any display mirrors another (projector/TV in mirror mode, AirPlay mirroring).
    private static func isMirroring() -> Bool {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 1 else { return false }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return false }
        return ids.prefix(Int(count)).contains { CGDisplayIsInMirrorSet($0) != 0 }
    }

    private func updateVisibility() {
        if model.settings.hideWhenMirroring && Self.isMirroring() {
            panel.orderOut(nil)
        } else {
            panel.orderFrontRegardless()
        }
    }

    func layout() {
        let s = targetScreen()
        if s.safeAreaInsets.top > 0, let l = s.auxiliaryTopLeftArea, let r = s.auxiliaryTopRightArea {
            ui.notchSize = CGSize(width: s.frame.width - l.width - r.width, height: s.safeAreaInsets.top)
            ui.hasNotch = true
        } else {
            let menuBar = s.frame.maxY - s.visibleFrame.maxY
            ui.notchSize = CGSize(width: 190, height: menuBar > 0 ? menuBar : 24)
            ui.hasNotch = false
        }
        let w = Self.windowSize
        panel.setFrame(NSRect(x: s.frame.midX - w.width / 2, y: s.frame.maxY - w.height,
                              width: w.width, height: w.height), display: true)
        updateVisibility()
    }

    private func trackMouse() {
        let p = NSEvent.mouseLocation
        let f = panel.frame
        let size = ui.size()
        let pad: CGFloat = ui.isExpanded ? 14 : 2
        let hot = NSRect(x: f.midX + ui.offsetX - size.width / 2 - pad, y: f.maxY - size.height - pad,
                         width: size.width + 2 * pad, height: size.height + pad + 4)
        let inside = hot.contains(p)
        let now = Date()

        if inside {
            if enteredAt == nil { enteredAt = now }
            lastInside = now
        } else {
            enteredAt = nil
        }

        // While asking for the next session: don't expand on hover, just make the buttons clickable
        if ui.askNextSession {
            if ui.isExpanded { ui.isExpanded = false; ui.showSettings = false }
            panel.ignoresMouseEvents = !inside
            return
        }

        // At least a moment, so that just passing over the island doesn't open it
        let delay = max(0.08, model.settings.hoverDelay)
        let dwellDone = enteredAt.map { now.timeIntervalSince($0) > delay } ?? false
        let shouldExpand: Bool
        if ui.isExpanded {
            shouldExpand = inside || ui.confirmDelete || now < pinnedUntil || now.timeIntervalSince(lastInside) < 0.35
        } else {
            shouldExpand = dwellDone || now < pinnedUntil
        }

        if shouldExpand != ui.isExpanded {
            ui.isExpanded = shouldExpand
            if !shouldExpand { ui.showSettings = false }
        }
        // Clickable while still collapsed too: the header buttons must work during the hover delay
        panel.ignoresMouseEvents = !(ui.isExpanded || inside)
    }
}
