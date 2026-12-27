import AppKit
import Combine
import Darwin
import SwiftUI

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
    private let viewModel = FreefallViewModel()
    private var hudPanel: FloatingHUDPanel?
    private var hostingView: NSHostingView<FloatingHUDView>?
    private var statusItem: NSStatusItem?
    private var statusMenuHeader: NSMenuItem?
    private var lastPanelHeight: CGFloat = 0
    private var lastMenuBarStatusText = ""
    private var statusSub: AnyCancellable?

    init(launchInBackground: Bool) {
        self.launchInBackground = launchInBackground
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let icon = PathResolver.appIconImage() {
            NSApp.applicationIconImage = icon
        }
        setupMainMenu()
        setupMenuBar()
        setupFloatingHUD()
        viewModel.onStatusChanged = { [weak self] in
            self?.syncMenuBarHeader()
        }
        statusSub = viewModel.objectWillChange
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    self?.syncMenuBarHeader()
                }
            }
        viewModel.startPolling()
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
        viewModel.stopPolling()
        if viewModel.isRunning {
            viewModel.stopGoal()
        }
        viewModel.stopEmbeddedEngineForQuit()
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        // Freefall application menu (top-left macOS menu bar + Cmd+Q)
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "Freefall")

        let toggleItem = NSMenuItem(title: "Show / Hide Floating Bar", action: #selector(toggleHUDAction), keyEquivalent: "f")
        toggleItem.target = self
        appMenu.addItem(toggleItem)

        let diagItem = NSMenuItem(title: "Diagnostics & Settings…", action: #selector(openDiagnosticsAction), keyEquivalent: ",")
        diagItem.target = self
        appMenu.addItem(diagItem)

        let stopItem = NSMenuItem(title: "Emergency Stop (Release Keys)", action: #selector(emergencyStopAction), keyEquivalent: ".")
        stopItem.target = self
        appMenu.addItem(stopItem)

        appMenu.addItem(.separator())

        let hideItem = NSMenuItem(title: "Hide Freefall", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(hideItem)

        let hideOthersItem = NSMenuItem(title: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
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

        let toggleItem = NSMenuItem(title: "Show / Hide Floating Bar", action: #selector(toggleHUDAction), keyEquivalent: "f")
        toggleItem.target = self
        menu.addItem(toggleItem)

        let highlightItem = NSMenuItem(title: "Test Screen Highlight", action: #selector(testHighlightAction), keyEquivalent: "")
        highlightItem.target = self
        menu.addItem(highlightItem)

        let diagItem = NSMenuItem(title: "Diagnostics & Settings…", action: #selector(openDiagnosticsAction), keyEquivalent: ",")
        diagItem.target = self
        menu.addItem(diagItem)

        menu.addItem(.separator())

        let stopItem = NSMenuItem(title: "Emergency Stop (Release Keys)", action: #selector(emergencyStopAction), keyEquivalent: ".")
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
        let host = NSHostingView(rootView: rootView)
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
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // Freefall's own ScreenCaptureKit engine excludes our PID directly via SCContentFilter,
        // so keep standard sharingType so macOS screenshots still show the HUD when debugging.
        panel.sharingType = .readOnly
        panel.contentView = host

        positionPanelBottomCenter(panel, height: initialSize.height)
        lastPanelHeight = initialSize.height

        hudPanel = panel
        hostingView = host
    }

    private func positionPanelBottomCenter(_ panel: NSPanel, height: CGFloat) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let vis = screen.visibleFrame
        let w = panel.frame.width
        let x = vis.midX - (w / 2.0)
        let y = vis.minY + 18.0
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
        // Keep bottom edge rock-solid anchored as drawers/banners open or close upward.
        let newRect = NSRect(x: old.minX, y: old.minY, width: targetW, height: targetH)
        panel.setFrame(newRect, display: true, animate: false)
    }

    private func showHUD(activate: Bool) {
        guard let panel = hudPanel else { return }
        syncMenuBarHeader()
        panel.orderFrontRegardless()
        if activate {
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
        let app = NSApplication.shared
        app.setActivationPolicy(background ? .accessory : .regular)
        let delegate = FreefallAppDelegate(launchInBackground: background)
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}
