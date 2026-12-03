import AppKit
import SwiftUI
import Combine
import Carbon.HIToolbox

/// Owns the menu bar item using AppKit's NSStatusItem (reliable across macOS
/// versions) and shows the SwiftUI UI from it. Replaces SwiftUI's MenuBarExtra,
/// which fails to register a status item on some systems.
///
/// Because a crowded / notched menu bar can bury the icon in the overflow, the
/// UI can always be reached two other ways that don't need the icon:
///   - a global hotkey (⌥⌘G), and
///   - relaunching the app (Spotlight / `open -a`), handled via reopen.
/// When the icon is hidden, the UI is shown in a floating panel instead of a
/// popover anchored to an off-screen button.
@MainActor
final class StatusBarController: NSObject, NSPopoverDelegate, NSWindowDelegate {
    private let statusItem: NSStatusItem
    private let popover = NSPopover()
    private var floatingPanel: NSPanel?
    let state: AppState

    private var cancellable: AnyCancellable?
    private var activityCancellable: AnyCancellable?
    private var tickTimer: Timer?
    private var hotKeyRef: EventHotKeyRef?

    // Activity orb. The arc rotates only while a tool is working, and the spin is
    // a Core Animation animation rather than a redraw timer, so it costs this
    // process nothing per frame.
    private var orb: ActivityOrb?
    /// A fully transparent image the same size as the orb canvas. It is assigned
    /// once and never changes: its only job is to make the button reserve the
    /// orb's width so the title still lays out to its right.
    private lazy var orbSpacerImage: NSImage = {
        let img = NSImage(size: ActivityOrb.canvasSize)
        img.lockFocus(); img.unlockFocus()   // once, at startup — not per frame
        return img
    }()
    private var completionPreview: Task<Void, Never>?
    private var claudeOrb: ToolActivity = .idle
    private var codexOrb: ToolActivity = .idle
    private var claudeCount: Int = 0
    private var codexCount: Int = 0

    // Approved orb colours.
    private static let orbBlue = NSColor(srgbRed: 0x4d / 255, green: 0x9f / 255, blue: 0xff / 255, alpha: 1) // #4d9fff, brighter for menu-bar contrast
    private static let orbAmber = NSColor(srgbRed: 0xff / 255, green: 0x9f / 255, blue: 0x0a / 255, alpha: 1) // #ff9f0a
    private static let orbGreen = NSColor(srgbRed: 0x34 / 255, green: 0xc7 / 255, blue: 0x59 / 255, alpha: 1) // #34c759
    private static let orbGrey = NSColor(white: 0.55, alpha: 0.55) // dim hollow ring for an idle slot

    init(state: AppState) {
        self.state = state
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        // Build the SwiftUI host lazily on show and release it on close. Keeping a
        // host alive while hidden makes it re-render on every AppState change and
        // steadily accumulate memory (NSAttributedString run-arrays + SwiftUI graph),
        // which is the source of long-uptime RSS growth for a menu-bar app.
        popover.contentSize = NSSize(width: Theme.popoverWidth, height: Theme.popoverHeight)
        popover.behavior = .transient
        popover.animates = false   // instant open, no fade/scale delay
        popover.delegate = self

        // Persist the item's position once the user drags it out of the overflow.
        statusItem.autosaveName = "ReserveGaugeSourceStatusItem"
        statusItem.isVisible = true

        if let button = statusItem.button {
            button.imagePosition = .imageLeading
            button.action = #selector(statusItemClicked)
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])   // also catch right-click
        }

        updateButton()
        if SourceDistribution.allowsBundledIntegrations { registerHotKey() }

        cancellable = state.objectWillChange.sink { [weak self] in
            DispatchQueue.main.async { self?.updateButton() }
        }
        let m = state.activityMonitor
        activityCancellable = m.$claudeState
            .combineLatest(m.$codexState, m.$claudeActive, m.$codexActive)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] claude, codex, claudeN, codexN in
                self?.applyActivityState(claude: claude, codex: codex, claudeN: claudeN, codexN: codexN)
            }
        // The menu-bar title is also refreshed on every state change (sink above),
        // so this timer only keeps the minute-scale countdown current — 60s is
        // ample and halves the idle wakeups vs the old 30s.
        let t = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateButton() }
        }
        t.tolerance = 10            // coalesce the wakeup (battery)
        RunLoop.main.add(t, forMode: .common)
        tickTimer = t
    }

    deinit {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
    }

    // MARK: - NSPopoverDelegate

    /// NSPopover's backing window is opaque by default, so our Liquid Glass has
    /// nothing behind it to sample and renders flat/dark. Make the window
    /// non-opaque and clear so the glass refracts the desktop, like the panel.
    func popoverDidShow(_ notification: Notification) {
        // Only touch the window itself. Walking and mutating NSPopover's private
        // frame-view hierarchy (wantsLayer / layer backgrounds) destabilised Auto
        // Layout and crashed when the popover resized (e.g. opening Settings).
        guard let win = popover.contentViewController?.view.window else { return }
        win.isOpaque = false
        win.backgroundColor = .clear
    }

    /// Release the SwiftUI host once the popover closes so it stops rendering (and
    /// accumulating memory) while hidden.
    func popoverDidClose(_ notification: Notification) {
        popover.contentViewController = nil
    }

    // MARK: - NSWindowDelegate (floating panel)

    /// The floating panel hides on deactivate; drop its host too so it doesn't
    /// keep rendering off-screen.
    func windowDidResignKey(_ notification: Notification) {
        guard let panel = notification.object as? NSPanel, panel === floatingPanel else { return }
        releaseFloatingPanel()
    }

    private func releaseFloatingPanel() {
        guard let panel = floatingPanel else { return }
        floatingPanel = nil
        panel.delegate = nil
        panel.orderOut(nil)
        panel.contentViewController = nil
    }

    // MARK: - Button

    func updateButton() {
        updateIcon()
        updateText()
    }

    /// The icon only — the one part the orb animation redraws per frame. With the
    /// feature on both variants use the same fixed canvas, so swapping the image
    /// never changes the item's width and so never triggers a title relayout.
    private func updateIcon() {
        guard let button = statusItem.button else { return }
        let status = MenuBarTitleBuilder.status(state: state)

        // With the activity feature on, the icon keeps a constant width whatever
        // the state, so the menu bar never shifts as agents start/stop: idle
        // centres the SF Symbol in the same canvas the orbs use, active shows the
        // two-slot composite. With the feature off, use the compact symbol.
        if !state.settings.activityOrbEnabled {
            completionPreview?.cancel()
            completionPreview = nil
            orb?.stopAll()
            orb?.container.isHidden = true
            button.image = symbolImage(for: status)
            return
        }

        if claudeOrb != .working && codexOrb != .working {
            orb?.stopAll()
            orb?.container.isHidden = true
            button.image = idleIconImage(for: status, showCompletion: completionPreview != nil)
            return
        }

        let orb = existingOrb(for: button)
        orb.container.isHidden = false
        button.image = orbSpacerImage
        orb.reposition(in: button)
        let running: [ToolActivity] = [claudeOrb, codexOrb].map { $0 == .working ? .working : .idle }
        orb.apply(states: running, counts: [claudeCount, codexCount])
    }

    private func existingOrb(for button: NSButton) -> ActivityOrb {
        if let orb { return orb }
        let o = ActivityOrb(slotColors: [Self.orbBlue, Self.orbAmber],
                            doneColor: Self.orbGreen, idleColor: Self.orbGrey)
        o.attach(to: button)
        orb = o
        return o
    }

    private var displayedMarks: [MenuBarQuotaReading]?

    /// The title and tooltip. Assigning `title` re-measures the button and
    /// renegotiates the status item's width with WindowServer, so it is written
    /// only when the text actually changed — and never from the orb's per-frame
    /// redraw, which used to drive that relayout at 30 Hz for as long as any
    /// agent was working.
    private func updateText() {
        guard let button = statusItem.button else { return }
        if state.settings.menuBarDisplayMode == .providerMarks {
            let readings = MenuBarTitleBuilder.quotaReadings(state: state)
            if displayedMarks != readings {
                displayedMarks = readings
                button.attributedTitle = MenuBarMarks.title(readings)
                orb?.reposition(in: button)
            }
            let spoken = MenuBarMarks.accessibilityLabel(readings, showRemaining: state.settings.showRemaining)
            button.setAccessibilityLabel(spoken.isEmpty ? "ReserveGauge, awaiting quota" : "ReserveGauge, \(spoken)")
        } else {
            if displayedMarks != nil {
                displayedMarks = nil
                button.setAccessibilityLabel(nil)
                button.attributedTitle = NSAttributedString()
            }
            let title = MenuBarTitleBuilder.title(state: state)
            let newTitle = title.isEmpty ? "" : " " + title
            if button.title != newTitle {
                button.title = newTitle
                orb?.reposition(in: button)
            }
        }
        let tip = "ReserveGauge — \(MenuBarTitleBuilder.status(state: state).pillLabel)  (⌥⌘G)"
        if button.toolTip != tip { button.toolTip = tip }
    }

    /// The compact template SF Symbol (feature off).
    private func symbolImage(for status: ForecastStatus) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        let image = NSImage(systemSymbolName: MenuBarTitleBuilder.symbol(for: status),
                            accessibilityDescription: "ReserveGauge")?
            .withSymbolConfiguration(config)
        image?.isTemplate = true
        return image
    }

    /// The SF Symbol centred in the same fixed canvas the orb composite uses, so
    /// turning agents on/off doesn't change the menu-bar item width.
    private func idleIconImage(for status: ForecastStatus, showCompletion: Bool) -> NSImage {
        let size = NSSize(width: 36, height: 18)
        let image = NSImage(size: size)
        image.lockFocus()
        let symbol = showCompletion && status != .limited
            ? NSImage(systemSymbolName: "checkmark", accessibilityDescription: "Agent finished")?
                .withSymbolConfiguration(.init(pointSize: 14, weight: .medium))
            : symbolImage(for: status)
        if let sym = symbol {
            let s = sym.size
            sym.draw(at: NSPoint(x: (size.width - s.width) / 2, y: (size.height - s.height) / 2),
                     from: .zero, operation: .sourceOver, fraction: 1)
        }
        image.unlockFocus()
        image.isTemplate = true   // keep the glyph menu-bar-tinted
        return image
    }

    // MARK: - Activity orb

    private func applyActivityState(claude: ToolActivity, codex: ToolActivity, claudeN: Int, codexN: Int) {
        let finished = (claudeOrb == .working && claude == .done) || (codexOrb == .working && codex == .done)
        let started = (claudeOrb != .working && claude == .working) || (codexOrb != .working && codex == .working)
        if started || finished {
            completionPreview?.cancel()
            completionPreview = nil
        }
        if finished && state.settings.activityOrbEnabled {
            completionPreview = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 3_000_000_000) }
                catch { return }
                self?.completionPreview = nil
                self?.updateIcon()
            }
        }
        claudeOrb = claude
        codexOrb = codex
        claudeCount = claudeN
        codexCount = codexN
        // The spin starts/stops inside the orb itself, driven by these states.
        updateButton()
    }

    /// Spin period in seconds, shared with the in-app arc so both match.
    static let orbSpinPeriod: Double = 1.5

    /// Current spin angle derived from the wall clock, so independent renderers
    /// (AppKit menu bar + SwiftUI popover) stay phase-locked instead of drifting.
    static func clockSpinAngle() -> CGFloat {
        let t = Date().timeIntervalSinceReferenceDate
        return CGFloat((t.truncatingRemainder(dividingBy: orbSpinPeriod) / orbSpinPeriod) * 360)
    }

    // MARK: - Show / toggle

    @objc private func statusItemClicked() {
        let event = NSApp.currentEvent
        let isRightClick = event?.type == .rightMouseUp
            || event?.modifierFlags.contains(.control) == true
        if isRightClick { showContextMenu() } else { toggleUI() }
    }

    /// Right-click / control-click menu with quick actions. Built fresh each time
    /// so the snooze state is current. Standard NSStatusItem trick: attach the
    /// menu, click to pop it, then detach so a left-click still hits the action.
    private func showContextMenu() {
        let menu = NSMenu()
        menu.addItem(item("Open ReserveGauge", #selector(menuOpen)))
        menu.addItem(item("Refresh now", #selector(menuRefresh)))

        let snooze = NSMenuItem(title: "Snooze alerts", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        if let until = state.settings.notificationsSnoozedUntil, until > Date() {
            sub.addItem(item("Resume now (snoozed to \(TimeFormatting.clock(until)))", #selector(menuResumeAlerts)))
        } else {
            let hour = item("For 1 hour", #selector(menuSnooze(_:))); hour.representedObject = 3600.0
            let three = item("For 3 hours", #selector(menuSnooze(_:))); three.representedObject = 10800.0
            sub.addItem(hour); sub.addItem(three)
        }
        snooze.submenu = sub
        menu.addItem(snooze)

        menu.addItem(.separator())
        menu.addItem(item("Quit ReserveGauge", #selector(menuQuit), key: "q"))

        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil   // detach so the next left-click toggles the UI
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        return i
    }

    @objc private func menuOpen() { showUI() }
    @objc private func menuRefresh() { state.refresh(); state.refreshCodexResetCredits() }
    @objc private func menuSnooze(_ sender: NSMenuItem) {
        if let secs = sender.representedObject as? Double {
            state.settings.notificationsSnoozedUntil = Date().addingTimeInterval(secs)
        }
    }
    @objc private func menuResumeAlerts() { state.settings.notificationsSnoozedUntil = nil }
    @objc private func menuQuit() { NSApp.terminate(nil) }

    /// Toggle visibility (used by the icon and the hotkey).
    func toggleUI() {
        if popover.isShown { popover.performClose(nil); return }
        if let p = floatingPanel, p.isVisible { releaseFloatingPanel(); return }
        showUI()
    }

    /// Always show the UI (used on app reopen). Shows instantly from cached
    /// state, then refreshes a tick later so opening never blocks on the
    /// snapshot/forecast work.
    func showUI() {
        // Drop any previous account’s reset balance before the first visible frame.
        state.refreshResetCreditsIfStale()
        if let button = statusItem.button, isButtonOnScreen(button) {
            releaseFloatingPanel()
            if popover.contentViewController == nil {
                let host = NSHostingController(rootView: PopoverView().environmentObject(state))
                host.sizingOptions = []   // fixed size: don't re-measure fitting size each update
                popover.contentViewController = host
            }
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        } else {
            showFloatingPanel()
        }
        DispatchQueue.main.async { [weak self] in
            self?.state.refresh()
            self?.updateButton()
        }
    }

    /// Whether the status item button is actually on a visible screen (it is not
    /// when macOS has tucked it into the notch overflow, which parks the window
    /// far off any display). We test intersection with the connected screens and
    /// must NOT assume x >= 0: a display arranged left of the built-in one lives
    /// at negative coordinates, and the old x >= 0 guard sent the popover to the
    /// wrong screen on those setups.
    private func isButtonOnScreen(_ button: NSStatusBarButton) -> Bool {
        guard let win = button.window else { return false }
        return NSScreen.screens.contains { $0.frame.intersects(win.frame) }
    }

    /// The display the user is interacting with: the one under the pointer, else
    /// the status item's own screen, else the system main screen. Used so the
    /// floating-panel fallback opens on the right monitor, not always the built-in.
    private func activeScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(mouse) }
            ?? statusItem.button?.window?.screen
            ?? NSScreen.main
    }

    private func showFloatingPanel() {
        let panel = floatingPanel ?? makeFloatingPanel()
        panel.delegate = self
        floatingPanel = panel
        positionTopRight(panel)
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func makeFloatingPanel() -> NSPanel {
        let host = NSHostingController(rootView: PopoverView().environmentObject(state))
        host.sizingOptions = []   // fixed size: avoid per-update fitting-size re-measure
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Theme.popoverWidth, height: Theme.popoverHeight),
            styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.hidesOnDeactivate = true
        panel.isReleasedWhenClosed = false
        // Translucent so the liquid-glass backing samples the desktop behind.
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.contentViewController = host
        return panel
    }

    private func positionTopRight(_ panel: NSPanel) {
        guard let screen = activeScreen() else { return }
        let v = screen.visibleFrame
        let size = panel.frame.size
        let x = v.maxX - size.width - 12
        let y = v.maxY - size.height - 8
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    // MARK: - Global hotkey (⌥⌘G), no special permission required

    private func registerHotKey() {
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                      eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            guard let userData else { return noErr }
            let controller = Unmanaged<StatusBarController>.fromOpaque(userData).takeUnretainedValue()
            Task { @MainActor in controller.toggleUI() }
            return noErr
        }, 1, &eventType, Unmanaged.passUnretained(self).toOpaque(), nil)

        let id = EventHotKeyID(signature: OSType(0x52475547), id: 1) // 'RGUG'
        var ref: EventHotKeyRef?
        RegisterEventHotKey(UInt32(kVK_ANSI_G), UInt32(cmdKey | optionKey),
                            id, GetApplicationEventTarget(), 0, &ref)
        hotKeyRef = ref
    }
}
