import AppKit
import Combine
import SwiftUI

final class FloatingHUDPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class FreefallAppDelegate: NSObject, NSApplicationDelegate {
    private let viewModel = FreefallViewModel()
    private var hudPanel: FloatingHUDPanel?
    private var hostingView: NSHostingView<FloatingHUDView>?
    private var statusItem: NSStatusItem?
    private var statusMenuHeader: NSMenuItem?
    private var stateSub: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let icon = PathResolver.appIconImage() {
            NSApp.applicationIconImage = icon
        }
        setupMenuBar()
        setupFloatingHUD()
        viewModel.onStatusChanged = { [weak self] in
            self?.syncMenuBarAndPanelSize()
        }
        stateSub = viewModel.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async {
                self?.syncMenuBarAndPanelSize()
            }
        }
        viewModel.startPolling()
        showHUD(activate: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showHUD(activate: true)
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        viewModel.stopPolling()
        if viewModel.isRunning {
            viewModel.stopGoal()
        }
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
        let rootView = FloatingHUDView(vm: viewModel)
        let host = NSHostingView(rootView: rootView)
        host.translatesAutoresizingMaskIntoConstraints = false

        let initialSize = CGSize(width: 536, height: 84)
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
        // Exclude Freefall's own floating HUD from ScreenCaptureKit screenshots so the agent never sees it!
        panel.sharingType = .none
        panel.contentView = host

        positionPanelBottomCenter(panel, height: initialSize.height)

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

    private func syncMenuBarAndPanelSize() {
        statusMenuHeader?.title = viewModel.menuBarStatusText
        guard let panel = hudPanel, let host = hostingView else { return }
        host.layoutSubtreeIfNeeded()
        let fitting = host.fittingSize
        let targetW = max(536, fitting.width)
        let targetH = max(76, fitting.height)
        let old = panel.frame
        if abs(old.height - targetH) > 1.0 || abs(old.width - targetW) > 1.0 {
            // Keep bottom edge anchored cleanly as drawers open/close upward!
            let newRect = NSRect(x: old.minX, y: old.minY, width: targetW, height: targetH)
            panel.setFrame(newRect, display: true, animate: true)
        }
    }

    private func showHUD(activate: Bool) {
        guard let panel = hudPanel else { return }
        syncMenuBarAndPanelSize()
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
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = FreefallAppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}
