import AppKit
import Foundation
import SwiftUI
import WindNavCore

@MainActor
final class MenuBarSettingsController: NSObject, NSPopoverDelegate {
    private let statusItem: NSStatusItem
    private let popover = NSPopover()
    private let viewModel: MenuBarViewModel
    private lazy var hostingController = NSHostingController(rootView: MenuBarPanelView(viewModel: viewModel))

    private var localClickMonitor: Any?
    private var globalClickMonitor: Any?

    init(runtime: WindNavRuntime, settingsStore: FileSettingsStateStore) throws {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let alertPresenter = AppKitMenuBarAlertPresenter()
        self.viewModel = try MenuBarViewModel(
            runtime: runtime,
            settingsStore: settingsStore,
            alertPresenter: alertPresenter
        )
        super.init()

        viewModel.reconcileLaunchAtLoginStateOnStartup()
        configureStatusButton()
        configurePopover()
        viewModel.presentOnboardingIfNeeded()
    }

    func popoverDidClose(_ notification: Notification) {
        removeEventMonitors()
    }

    @objc private func togglePopover(_ sender: Any?) {
        if popover.isShown {
            closePopover(sender)
        } else {
            showPopover()
        }
    }

    private func configureStatusButton() {
        guard let button = statusItem.button else { return }
        button.title = ""
        button.image = NSImage(systemSymbolName: "rectangle.stack.fill", accessibilityDescription: "WindNav")
        button.imageScaling = .scaleProportionallyDown
        button.target = self
        button.action = #selector(togglePopover(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    private func configurePopover() {
        popover.animates = false
        popover.behavior = .applicationDefined
        popover.delegate = self
    }

    private func showPopover() {
        guard let button = statusItem.button else { return }

        NSApp.activate(ignoringOtherApps: true)
        viewModel.refreshFromDiskIfPossible()
        popover.contentViewController = hostingController
        // macOS 27 positions the popover from `contentSize` (default 320×320) before the
        // hosting controller reports its size, then shrinks it bottom-anchored, leaving a gap
        // under the menu bar. Size it explicitly first.
        popover.contentSize = hostingController.sizeThatFits(
            in: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        )
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        startEventMonitors()
    }

    private func closePopover(_ sender: Any?) {
        popover.performClose(sender)
    }

    private func startEventMonitors() {
        guard localClickMonitor == nil, globalClickMonitor == nil else { return }

        localClickMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            guard let self else { return event }
            guard self.popover.isShown else { return event }
            if self.isEventOnStatusItemButton(event) { return event }
            // The popover's transparent edge covers the bottom of the status item; a click there closes it too.
            if self.isEventInsidePopover(event), !self.isMouseOverStatusItem() { return event }
            self.closePopover(nil)
            return event
        }

        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            // macOS reports clicks on the status item here too. Closing on mouse down would make the
            // button action on mouse up open the popover again.
            guard let self, !self.isMouseOverStatusItem() else { return }
            DispatchQueue.main.async {
                guard self.popover.isShown else { return }
                self.closePopover(nil)
            }
        }
    }

    private func removeEventMonitors() {
        if let localClickMonitor {
            NSEvent.removeMonitor(localClickMonitor)
            self.localClickMonitor = nil
        }
        if let globalClickMonitor {
            NSEvent.removeMonitor(globalClickMonitor)
            self.globalClickMonitor = nil
        }
    }

    private func isEventInsidePopover(_ event: NSEvent) -> Bool {
        guard let popoverWindow = popover.contentViewController?.view.window else { return false }
        return event.window === popoverWindow
    }

    private func isEventOnStatusItemButton(_ event: NSEvent) -> Bool {
        guard let button = statusItem.button else { return false }
        return event.window === button.window
    }

    // The clickable area spans the full height of the menu bar, a little more than the item's window.
    private func isMouseOverStatusItem() -> Bool {
        guard let window = statusItem.button?.window, let screen = window.screen else { return false }
        let mouse = NSEvent.mouseLocation
        let menuBarBottom = min(window.frame.minY, screen.visibleFrame.maxY)
        return (window.frame.minX...window.frame.maxX).contains(mouse.x)
            && (menuBarBottom...screen.frame.maxY).contains(mouse.y)
    }
}
