import AppKit
import Foundation
import Darwin
import Sys1FanCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var menu: NSMenu!
    private var timer: Timer?
    private let store: ConfigStore

    private let stateLineItem = NSMenuItem(title: "Checking daemon…", action: nil, keyEquivalent: "")
    private let thermalLineItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let fanLineItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let modelLineItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private var toggleItem: NSMenuItem!
    private var profileItems: [ControlProfile: NSMenuItem] = [:]

    override init() {
        let dir = ConfigStore.resolveDefaultConfigDir()
        self.store = ConfigStore(configDir: dir)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu = NSMenu()
        menu.autoenablesItems = false

        for item in [stateLineItem, thermalLineItem, fanLineItem, modelLineItem] {
            item.isEnabled = false
            menu.addItem(item)
        }

        menu.addItem(NSMenuItem.separator())

        toggleItem = NSMenuItem(
            title: "Enable System 1 Fan Control",
            action: #selector(toggleEnabled),
            keyEquivalent: ""
        )
        toggleItem.target = self
        menu.addItem(toggleItem)

        menu.addItem(NSMenuItem.separator())

        let profileHeader = NSMenuItem(title: "Profile", action: nil, keyEquivalent: "")
        profileHeader.isEnabled = false
        menu.addItem(profileHeader)

        for profile in ControlProfile.allCases {
            let label = profile.rawValue.capitalized
            let item = NSMenuItem(title: label, action: #selector(selectProfile(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = profile.rawValue
            profileItems[profile] = item
            menu.addItem(item)
        }

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "Quit Menu Bar Icon", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        refreshUI()

        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.refreshUI()
        }
    }

    private func isDaemonAlive(_ status: DaemonStatus) -> Bool {
        guard status.isFresh else { return false }
        if kill(status.daemonPID, 0) == 0 {
            return true
        }
        return errno == EPERM
    }

    private func refreshUI() {
        let config = store.loadControl()
        let status = store.loadStatus()
        let alive = status.map { isDaemonAlive($0) } ?? false

        if let button = statusItem.button {
            let symbolName = config.enabled ? "fan.fill" : "fan.slash"
            let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "sys1-fan")
            img?.isTemplate = true
            button.image = img
            button.imagePosition = .imageLeading

            if !alive {
                button.title = " —"
            } else if !config.enabled {
                button.title = " OFF"
            } else if let s = status {
                button.title = String(format: " %.0f°", s.dieControlC)
            } else {
                button.title = " ON"
            }
        }

        toggleItem.state = config.enabled ? .on : .off
        for (p, item) in profileItems {
            item.state = (p == config.profile) ? .on : .off
        }

        if let s = status, alive {
            let statusLabel = s.enabled ? "ON • \(s.mode)" : "PAUSED (Apple AUTO)"
            stateLineItem.title = "Daemon: \(statusLabel) • \(s.profile.rawValue.capitalized)"
            thermalLineItem.title = String(
                format: "Die %.1f°C (Peak %.1f°C) • HS %.1f°C • %.1fW",
                s.dieControlC, s.cpuPeakC, s.heatsinkC, s.systemPowerW
            )
            let actStr = s.fanActualRPMs.map { String(format: "%.0f", $0) }.joined(separator: "/")
            let tgtStr = s.enabled
                ? s.fanTargetRPMs.map { String(format: "%.0f", $0) }.joined(separator: "/")
                : "AUTO"
            fanLineItem.title = "Fans: \(actStr) RPM → \(tgtStr)"
            modelLineItem.title = String(format: "RLS Model: %.2f°C RMSE (%d samples)", s.rlsDieRMSE, s.rlsSamples)
            thermalLineItem.isHidden = false
            fanLineItem.isHidden = false
            modelLineItem.isHidden = false
        } else {
            stateLineItem.title = "Daemon offline — run sudo ./scripts/install.sh"
            thermalLineItem.title = "Desired: \(config.enabled ? "ON" : "OFF") • \(config.profile.rawValue.capitalized)"
            thermalLineItem.isHidden = false
            fanLineItem.isHidden = true
            modelLineItem.isHidden = true
        }
    }

    @objc private func toggleEnabled() {
        var config = store.loadControl()
        config.enabled.toggle()
        config.updatedAt = Date()
        do {
            try store.saveControl(config)
        } catch {
            stateLineItem.title = "Failed to save control.json: \(error.localizedDescription)"
        }
        refreshUI()
    }

    @objc private func selectProfile(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let profile = ControlProfile(rawValue: raw) else {
            return
        }
        var config = store.loadControl()
        config.profile = profile
        config.updatedAt = Date()
        do {
            try store.saveControl(config)
        } catch {
            stateLineItem.title = "Failed to save control.json: \(error.localizedDescription)"
        }
        refreshUI()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
