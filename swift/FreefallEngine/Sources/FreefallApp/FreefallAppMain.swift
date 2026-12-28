import AppKit
import Combine
import Darwin
import SwiftUI

/// NSHostingView subclass that accepts first-mouse clicks while `FloatingHUDPanel` is non-activating,
/// so Mic / React / Dictate / Done / Stop buttons fire reliably on the very first click without stealing focus!
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
}

final class FloatingHUDPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "q" {
            NSApp.terminate(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
final class FreefallAppDelegate: NSObject, NSApplicationDelegate {
    private let launchInBackground: Bool
    private let disableHotkeys: Bool
    private let viewModel = FreefallViewModel()
    private var hudPanel: FloatingHUDPanel?
    private var hostingView: NSHostingView<FloatingHUDView>?
    private var statusItem: NSStatusItem?
    private var statusMenuHeader: NSMenuItem?
    private var lastPanelHeight: CGFloat = 0
    private var lastMenuBarStatusText = ""
    private var statusSub: AnyCancellable?
    private var workspaceActivateObserver: Any?
    private var lastExternalApp: NSRunningApplication?
    private var hotkeyTap: CFMachPort?
    private var hotkeyTapSource: CFRunLoopSource?
    private var globalVoiceKeyMonitor: Any?
    private var localVoiceKeyMonitor: Any?
    private var globalVoiceKeyUpMonitor: Any?
    private var localVoiceKeyUpMonitor: Any?
    private var pttPressedAt: Date? = nil

    init(launchInBackground: Bool, disableHotkeys: Bool = false) {
        self.launchInBackground = launchInBackground
        self.disableHotkeys = disableHotkeys
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let icon = PathResolver.appIconImage() {
            NSApp.applicationIconImage = icon
        }
        trackExternalFrontmostApp()
        setupMainMenu()
        setupMenuBar()
        setupFloatingHUD()
        viewModel.onStatusChanged = { [weak self] in
            self?.syncMenuBarHeader()
        }
        viewModel.onRestoreExternalFocusForVoice = { [weak self] in
            self?.restoreExternalAppFocusIfNeeded()
        }
        viewModel.onActivateForTextInput = { [weak self] in
            self?.showHUD(activate: true)
        }
        statusSub = viewModel.objectWillChange
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    self?.syncMenuBarHeader()
                }
            }
        viewModel.startPolling()
        if !disableHotkeys {
            installVoiceHotkeyMonitors()
        }
        if !launchInBackground {
            showHUD(activate: true)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !viewModel.daemonRunning {
            Task {
                await viewModel.ensureDaemonAndRefresh()
            }
        }
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        showHUD(activate: true)
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let obs = workspaceActivateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            workspaceActivateObserver = nil
        }
        teardownVoiceHotkeyTap()
        if let m = globalVoiceKeyMonitor { NSEvent.removeMonitor(m) }
        if let m = localVoiceKeyMonitor { NSEvent.removeMonitor(m) }
        if let m = globalVoiceKeyUpMonitor { NSEvent.removeMonitor(m) }
        if let m = localVoiceKeyUpMonitor { NSEvent.removeMonitor(m) }
        viewModel.stopPolling()
        if viewModel.isRunning {
            viewModel.stopGoal()
        }
        viewModel.stopEmbeddedEngineForQuit()
    }

    private func trackExternalFrontmostApp() {
        let myPID = ProcessInfo.processInfo.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != myPID {
            lastExternalApp = front
        }
        workspaceActivateObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                app.processIdentifier != myPID
            else { return }
            Task { @MainActor [weak self] in
                self?.lastExternalApp = app
            }
        }
    }

    private func restoreExternalAppFocusIfNeeded() {
        guard NSApp.isActive, let prev = lastExternalApp, !prev.isTerminated else { return }
        prev.activate(options: [])
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        // Freefall application menu (top-left macOS menu bar + Cmd+Q)
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "Freefall")

        let toggleItem = NSMenuItem(
            title: "Show / Hide Floating Bar", action: #selector(toggleHUDAction), keyEquivalent: "f")
        toggleItem.target = self
        appMenu.addItem(toggleItem)

        let voiceItem = NSMenuItem(
            title: "Toggle Voice Listening (⌥Space)", action: #selector(toggleVoiceAction), keyEquivalent: "")
        voiceItem.target = self
        appMenu.addItem(voiceItem)

        let diagItem = NSMenuItem(
            title: "Diagnostics & Settings…", action: #selector(openDiagnosticsAction), keyEquivalent: ",")
        diagItem.target = self
        appMenu.addItem(diagItem)

        let stopItem = NSMenuItem(
            title: "Emergency Stop (Release Keys)", action: #selector(emergencyStopAction), keyEquivalent: ".")
        stopItem.target = self
        appMenu.addItem(stopItem)

        appMenu.addItem(.separator())

        let hideItem = NSMenuItem(title: "Hide Freefall", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(hideItem)

        let hideOthersItem = NSMenuItem(
            title: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthersItem)

        appMenu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit Freefall", action: #selector(quitAction), keyEquivalent: "q")
        quitItem.target = self
        appMenu.addItem(quitItem)

        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // Standard Edit menu so Cmd+C / Cmd+V / Cmd+X / Cmd+A / Cmd+Z work in the prompt TextField
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        NSApp.mainMenu = mainMenu
    }

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            let sym = NSImage(systemSymbolName: "chevron.down.circle.fill", accessibilityDescription: "Freefall")
            sym?.isTemplate = true
            button.image = sym
            button.toolTip = "Freefall"
        }

        let menu = NSMenu()
        let header = NSMenuItem(title: "Freefall · Starting…", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        statusMenuHeader = header

        menu.addItem(.separator())

        let toggleItem = NSMenuItem(
            title: "Show / Hide Floating Bar", action: #selector(toggleHUDAction), keyEquivalent: "f")
        toggleItem.target = self
        menu.addItem(toggleItem)

        let voiceItem = NSMenuItem(
            title: "Toggle Voice Listening (⌥Space)", action: #selector(toggleVoiceAction), keyEquivalent: "")
        voiceItem.target = self
        menu.addItem(voiceItem)

        let highlightItem = NSMenuItem(
            title: "Test Screen Highlight", action: #selector(testHighlightAction), keyEquivalent: "")
        highlightItem.target = self
        menu.addItem(highlightItem)

        let diagItem = NSMenuItem(
            title: "Diagnostics & Settings…", action: #selector(openDiagnosticsAction), keyEquivalent: ",")
        diagItem.target = self
        menu.addItem(diagItem)

        menu.addItem(.separator())

        let stopItem = NSMenuItem(
            title: "Emergency Stop (Release Keys)", action: #selector(emergencyStopAction), keyEquivalent: ".")
        stopItem.target = self
        menu.addItem(stopItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit Freefall", action: #selector(quitAction), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
        statusItem = item
    }

    private func setupFloatingHUD() {
        let rootView = FloatingHUDView(vm: viewModel) { [weak self] contentHeight in
            DispatchQueue.main.async {
                self?.resizePanel(toHeight: contentHeight)
            }
        }
        let host = FirstMouseHostingView(rootView: rootView)
        // Let our bottom-anchored `resizePanel(toHeight:)` own panel geometry using SwiftUI's
        // exact post-layout GeometryReader height (never stale `fittingSize` or top-anchored jumps).
        host.autoresizingMask = [.width, .height]
        host.sizingOptions = []

        let initialSize = CGSize(width: FloatingHUDView.panelWidth, height: 96)
        let panel = FloatingHUDPanel(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.becomesKeyOnlyIfNeeded = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isMovableByWindowBackground = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // Freefall's own ScreenCaptureKit engine excludes our PID directly via SCContentFilter,
        // so keep standard sharingType so macOS screenshots still show the HUD when debugging.
        panel.sharingType = .readOnly
        panel.contentView = host

        positionPanelTopCenter(panel, height: initialSize.height)
        lastPanelHeight = initialSize.height

        hudPanel = panel
        hostingView = host
    }

    private func positionPanelTopCenter(_ panel: NSPanel, height: CGFloat) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let vis = screen.visibleFrame
        let w = panel.frame.width
        let x = vis.midX - (w / 2.0)
        // Anchor neatly underneath the macOS menu bar (accounts for 20pt top glow padding).
        let topGap: CGFloat = 4.0
        let y = vis.maxY - topGap - height
        panel.setFrame(NSRect(x: x, y: y, width: w, height: height), display: true)
    }

    private func syncMenuBarHeader() {
        let statusText = viewModel.menuBarStatusText
        if statusText != lastMenuBarStatusText {
            lastMenuBarStatusText = statusText
            statusMenuHeader?.title = statusText
        }
    }

    private func resizePanel(toHeight rawHeight: CGFloat) {
        guard let panel = hudPanel else { return }
        let targetW = FloatingHUDView.panelWidth
        let targetH = max(84, ceil(rawHeight))
        guard abs(lastPanelHeight - targetH) > 0.5 || abs(panel.frame.width - targetW) > 0.5 else {
            return
        }
        lastPanelHeight = targetH
        let old = panel.frame
        // Keep TOP edge rock-solid anchored underneath the menu bar as drawers/banners expand downward.
        let newY = old.maxY - targetH
        let newRect = NSRect(x: old.minX, y: newY, width: targetW, height: targetH)
        panel.setFrame(newRect, display: true, animate: false)
    }

    private func showHUD(activate: Bool) {
        guard let panel = hudPanel else { return }
        syncMenuBarHeader()
        panel.orderFrontRegardless()
        if activate {
            if NSApp.activationPolicy() != .regular {
                NSApp.setActivationPolicy(.regular)
            }
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
        }
    }

    @objc private func toggleHUDAction() {
        guard let panel = hudPanel else { return }
        if panel.isVisible {
            panel.orderOut(nil)
        } else {
            showHUD(activate: true)
        }
    }

    @objc private func toggleVoiceAction() {
        showHUD(activate: false)
        viewModel.toggleVoiceListening()
    }

    /// Wispr Flow / OpenWhispr-style global Option+Space shortcut:
    /// - Quick tap (< 300ms): toggles continuous live voice listening on/off (stopping cancels without firing stray fragments).
    /// - Hold (>= 300ms) and release: push-to-talk (stops & finalizes immediately on key-up!).
    /// Uses an active `CGEventTap` so `⌥Space` is cleanly swallowed instead of inserting `\u{00A0}` into other apps,
    /// falling back to `NSEvent` monitors if the tap cannot be created.
    private func installVoiceHotkeyMonitors() {
        if installVoiceHotkeyCGEventTap() {
            return
        }

        let handleKeyDown: (NSEvent) -> Bool = { [weak self] event in
            guard let self else { return false }
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            // Option + Space (keyCode 49)
            guard event.keyCode == 49, mods == .option, !event.isARepeat else { return false }
            DispatchQueue.main.async {
                self.handleVoiceHotkeyDown()
            }
            return true
        }

        let handleKeyUp: (NSEvent) -> Void = { [weak self] event in
            guard let self, event.keyCode == 49 else { return }
            DispatchQueue.main.async {
                self.handleVoiceHotkeyRelease()
            }
        }

        globalVoiceKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { ev in
            _ = handleKeyDown(ev)
        }
        localVoiceKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { ev in
            return handleKeyDown(ev) ? nil : ev
        }
        globalVoiceKeyUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyUp) { ev in
            handleKeyUp(ev)
        }
        localVoiceKeyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { ev in
            handleKeyUp(ev)
            return ev
        }
    }

    private func handleVoiceHotkeyDown() {
        if viewModel.voiceListening {
            pttPressedAt = nil
            Task { await viewModel.stopVoiceListening(finalize: false) }
        } else {
            pttPressedAt = Date()
            showHUD(activate: false)
            Task { await viewModel.startVoiceListening(continuous: true) }
        }
    }

    private func handleVoiceHotkeyRelease() {
        if let pressed = pttPressedAt {
            let heldMs = Date().timeIntervalSince(pressed) * 1000.0
            pttPressedAt = nil
            if heldMs >= 300.0 && viewModel.voiceListening {
                Task { await viewModel.stopVoiceListening(finalize: true) }
            }
        }
    }

    private func installVoiceHotkeyCGEventTap() -> Bool {
        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        guard
            let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
                    guard let refcon else { return Unmanaged.passUnretained(event) }
                    let delegate = Unmanaged<FreefallAppDelegate>.fromOpaque(refcon).takeUnretainedValue()
                    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                        DispatchQueue.main.async {
                            if let t = delegate.hotkeyTap {
                                CGEvent.tapEnable(tap: t, enable: true)
                            }
                        }
                        return Unmanaged.passUnretained(event)
                    }
                    let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
                    let mods = event.flags.intersection([.maskAlternate, .maskCommand, .maskControl, .maskShift])
                    if type == .keyDown && keyCode == 49 && mods == .maskAlternate {
                        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                        if !isRepeat {
                            DispatchQueue.main.async {
                                delegate.handleVoiceHotkeyDown()
                            }
                        }
                        // Swallow Option+Space so other apps never receive a stray non-breaking space!
                        return nil
                    }
                    if type == .keyUp && keyCode == 49 {
                        DispatchQueue.main.async {
                            delegate.handleVoiceHotkeyRelease()
                        }
                    } else if type == .flagsChanged && !event.flags.contains(.maskAlternate) {
                        DispatchQueue.main.async {
                            delegate.handleVoiceHotkeyRelease()
                        }
                    }
                    return Unmanaged.passUnretained(event)
                },
                userInfo: selfPtr
            )
        else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        hotkeyTap = tap
        hotkeyTapSource = source
        return true
    }

    private func teardownVoiceHotkeyTap() {
        if let tap = hotkeyTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let src = hotkeyTapSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
        }
        hotkeyTapSource = nil
        hotkeyTap = nil
    }

    @objc private func testHighlightAction() {
        viewModel.testOverlayHighlight()
    }

    @objc private func openDiagnosticsAction() {
        viewModel.showStepsDrawer = false
        viewModel.showDiagnostics = true
        showHUD(activate: true)
    }

    @objc private func emergencyStopAction() {
        viewModel.emergencyRelease()
    }

    @objc private func quitAction() {
        NSApp.terminate(nil)
    }
}

@main
struct FreefallAppMain {
    static func main() {
        // Ignore SIGPIPE so disconnected Unix socket clients never kill the app.
        signal(SIGPIPE, SIG_IGN)
        let background = CommandLine.arguments.contains("--background")
        let disableHotkeys = CommandLine.arguments.contains("--no-hotkeys")
        let app = NSApplication.shared
        app.setActivationPolicy(background ? .accessory : .regular)
        let delegate = FreefallAppDelegate(launchInBackground: background, disableHotkeys: disableHotkeys)
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}
