//
//  VolterApp.swift
//  Volter
//
//  Created by Will on 7/4/26.
//

import Foundation
import SwiftUI

@main
struct VolterApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem?
    var popover: NSPopover?
    private var heightObserver: NSObjectProtocol?
    private var popoverHeight: CGFloat = 0
    private var heightSlideTimer: Timer?
    private var heightSlideStart: CGFloat = 0
    private var heightSlideTarget: CGFloat = 0
    private var heightSlideStep = 0
    private let heightSlideSteps = 10

    func applicationWillTerminate(_ notification: Notification) {
        if let heightObserver {
            NotificationCenter.default.removeObserver(heightObserver)
        }
        heightSlideTimer?.invalidate()
        heightSlideTimer = nil
        // Tell root helper to exit and unlink socket (also exits automatically when ppid dies)
        PrivilegedHelperManager.shared.terminateHelper()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Disable the Dock icon
        NSApp.setActivationPolicy(.accessory)

        // Setup popover window; ContentView posts its measured height as CPU rows expand/collapse.
        let popover = NSPopover()
        popover.contentSize = NSSize(width: 290, height: ContentView.defaultContentHeight)
        popover.behavior = .transient
        let hosting = NSHostingController(rootView: ContentView())
        hosting.sizingOptions = []
        popover.contentViewController = hosting
        self.popover = popover

        heightObserver = NotificationCenter.default.addObserver(
            forName: .volterContentHeightChanged,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let height = note.userInfo?["height"] as? CGFloat else { return }
            self?.setPopoverHeight(height)
        }

        // Setup Menu Bar Item with lightning bolt symbol
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = self.statusItem?.button {
            button.image = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: "Volter")
            button.action = #selector(togglePopover(_:))
        }
    }

    private func setPopoverHeight(_ height: CGFloat) {
        guard let popover else { return }
        let target = max(height, 1)
        heightSlideTimer?.invalidate()
        heightSlideTimer = nil
        if popoverHeight <= 0 || abs(target - popoverHeight) < 0.5 {
            popoverHeight = target
            popover.contentSize = NSSize(width: 290, height: target)
            return
        }
        heightSlideStart = popoverHeight
        heightSlideTarget = target
        heightSlideStep = 0
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            self.heightSlideStep += 1
            if self.heightSlideStep >= self.heightSlideSteps {
                timer.invalidate()
                self.heightSlideTimer = nil
                self.popoverHeight = target
                self.popover?.contentSize = NSSize(width: 290, height: target)
                return
            }
            let t = Double(self.heightSlideStep) / Double(self.heightSlideSteps)
            let eased = 1 - (1 - t) * (1 - t) * (1 - t)
            let current = self.heightSlideStart + (self.heightSlideTarget - self.heightSlideStart) * CGFloat(eased)
            self.popoverHeight = current
            self.popover?.contentSize = NSSize(width: 290, height: current)
        }
        RunLoop.main.add(timer, forMode: .common)
        heightSlideTimer = timer
    }

    @objc func togglePopover(_ sender: AnyObject?) {
        guard let button = statusItem?.button else { return }
        if let popover = popover {
            if popover.isShown {
                heightSlideTimer?.invalidate()
                heightSlideTimer = nil
                popoverHeight = popover.contentSize.height
                popover.performClose(sender)
            } else {
                popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
                popover.contentViewController?.view.window?.makeKey()
            }
        }
    }
}

extension Notification.Name {
    static let volterContentHeightChanged = Notification.Name("VolterContentHeightChanged")
}
