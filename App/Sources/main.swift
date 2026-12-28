// SPDX-License-Identifier: GPL-2.0-only
// Copyright 2026 yjmd2222. Rotation engine extracted from the HP YogaSMC fork.
import AppKit
import ServiceManagement
import Darwin

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var item: NSStatusItem?
    private var controller: RotationController?
    private var instanceFD: Int32 = -1
    private var loginItem: NSMenuItem?
    private var micItem: NSMenuItem?, ampItem: NSMenuItem?, lightItem: NSMenuItem?
    private let diagnostics = CommandLine.arguments.contains("--diagnose")

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        if !diagnostics && !acquireInstance() { NSApp.terminate(nil); return }
        let menu = NSMenu(title: "HP-MacHelper")
        controller = RotationController(menu: diagnostics ? nil : menu, defaults: .standard, monitoringOnly: diagnostics)
        if diagnostics {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                print("Monitoring-only diagnostics: ~/Library/Logs/HP-MacHelper/rotation.log")
                NSApp.terminate(nil)
            }
            return
        }
        for (name, on) in [("on", true), ("off", false)] {
            DistributedNotificationCenter.default().addObserver(forName: Notification.Name("io.github.sameeralsahab.hpmachelper.\(name)"),
                object: nil, queue: .main) { [weak self] _ in self?.controller?.setAuto(on) }
        }
        AutoBrightness.shared.start()
        if #available(macOS 13.0, *) { FaceUnlock.shared.start() }
        AudioLights.shared.start()
        MicHotKey.shared.register()
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("io.github.sameeralsahab.hpmachelper.micmute"),
            object: nil, queue: .main) { _ in AudioLights.shared.toggleMic() }
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("io.github.sameeralsahab.hpmachelper.settings"),
            object: nil, queue: .main) { _ in AutoBrightness.shared.showSettings() }
        micItem = NSMenuItem(title: "Mute Microphone", action: #selector(toggleMic), keyEquivalent: "")
        micItem?.target = self; menu.addItem(micItem!)
        ampItem = NSMenuItem(title: "HP Speaker Power (B&O preset)", action: #selector(toggleAmp), keyEquivalent: "")
        ampItem?.target = self; menu.addItem(ampItem!)
        lightItem = NSMenuItem(title: "Mute lights: checking…", action: nil, keyEquivalent: "")
        menu.addItem(lightItem!)
        menu.addItem(.separator())
        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self; menu.addItem(settings)
        menu.addItem(.separator())
        loginItem = NSMenuItem(title: "Start at Login", action: #selector(toggleLogin), keyEquivalent: "")
        loginItem?.target = self; menu.addItem(loginItem!)
        let logs = NSMenuItem(title: "Open Logs", action: #selector(openLogs), keyEquivalent: "")
        logs.target = self; menu.addItem(logs)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit HP-MacHelper", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self; menu.addItem(quit)
        menu.delegate = self
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let mark = NSImage(named: "HPMark"); mark?.isTemplate = true
        item?.button?.image = mark
        item?.button?.toolTip = "HP-MacHelper"
        item?.menu = menu
        // Ask once on first launch to open at login.
        if !UserDefaults.standard.bool(forKey: "AskedLogin") {
            UserDefaults.standard.set(true, forKey: "AskedLogin")
            let alert = NSAlert(); alert.messageText = "Open at login?"
            alert.addButton(withTitle: "Allow"); alert.addButton(withTitle: "Not Now")
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn { toggleLogin() }
        }
        refreshLogin()
        loginLog("Started")
    }

    private func acquireInstance() -> Bool {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("ISHRotation", isDirectory: true)
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        catch { loginLog("Cannot create instance directory: \(error)"); return false }
        instanceFD = open(folder.appendingPathComponent("instance.lock").path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard instanceFD >= 0, flock(instanceFD, LOCK_EX | LOCK_NB) == 0 else {
            loginLog("Another HP-MacHelper instance is running, or instance lock failed")
            if instanceFD >= 0 { close(instanceFD); instanceFD = -1 }
            return false
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller?.stop()
        if instanceFD >= 0 { close(instanceFD); instanceFD = -1 }
    }
    func menuWillOpen(_ menu: NSMenu) {
        refreshLogin()
        micItem?.state = AudioLights.shared.micMuted ? .on : .off
        micItem?.title = "Mute Microphone (\(MicHotKey.shared.label))"
        ampItem?.state = AudioLights.shared.ampEnabled ? .on : .off
        // The earlier command-line helper would fight this app over the lights.
        if FileManager.default.fileExists(atPath: "/Library/LaunchAgents/com.hp1030g2.mute-led.plist") {
            lightItem?.title = "Remove old hp-mute-led: sudo ./uninstall.sh"
        } else {
            lightItem?.title = AudioLights.shared.lightsReady ? "Mute lights: working" : "Mute lights: need AppleALC and alcverbs=1"
        }
    }
    @objc private func toggleMic() { AudioLights.shared.toggleMic() }
    @objc private func toggleAmp() {
        AudioLights.shared.ampEnabled.toggle()
        if !AudioLights.shared.ampEnabled {
            let alert = NSAlert(); alert.messageText = "Shut down to restore the normal amp settings"
            NSApp.activate(ignoringOtherApps: true); alert.runModal()
        }
    }

    // macOS 13 has SMAppService; older systems use a LaunchAgent file.
    private var agentURL: URL {
        return FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!
            .appendingPathComponent("LaunchAgents/io.github.sameeralsahab.hpmachelper.plist")
    }
    private func refreshLogin() {
        if #available(macOS 13.0, *) {
            let status = SMAppService.mainApp.status
            loginItem?.state = status == .enabled || status == .requiresApproval ? .on : .off
            loginItem?.title = status == .requiresApproval ? "Start at Login (Allow in Settings)" : "Start at Login"
        } else {
            loginItem?.state = FileManager.default.fileExists(atPath: agentURL.path) ? .on : .off
        }
    }
    @objc private func toggleLogin() {
        do {
            if #available(macOS 13.0, *) {
                let service = SMAppService.mainApp
                if service.status == .enabled || service.status == .requiresApproval { try service.unregister() }
                else { try service.register() }
                loginLog("Login toggle status=\(service.status.rawValue)")
                if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            } else if FileManager.default.fileExists(atPath: agentURL.path) {
                try FileManager.default.removeItem(at: agentURL)
            } else if let executable = Bundle.main.executablePath {
                try FileManager.default.createDirectory(at: agentURL.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: nil)
                let agent: NSDictionary = ["Label": "io.github.sameeralsahab.hpmachelper",
                                           "ProgramArguments": [executable], "RunAtLoad": true]
                let data = try PropertyListSerialization.data(fromPropertyList: agent, format: .xml, options: 0)
                try data.write(to: agentURL)
            }
            refreshLogin()
        } catch {
            loginLog("Login registration failed: \(error)")
            let alert = NSAlert(); alert.messageText = "Could not change login startup"
            alert.informativeText = error.localizedDescription; alert.runModal()
        }
    }
    @objc private func openLogs() {
        NSWorkspace.shared.open(FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Logs/HP-MacHelper", isDirectory: true))
    }
    @objc private func openSettings() { AutoBrightness.shared.showSettings() }
    @objc private func quitApp() { NSApp.terminate(nil) }
    private func loginLog(_ text: String) {
        let directory = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Logs/HP-MacHelper", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("login.log")
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber,
           size.intValue > 262144 { try? FileManager.default.removeItem(at: url) }
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        if let bytes = "\(Date()) \(text)\n".data(using: .utf8), let file = FileHandle(forWritingAtPath: url.path) {
            file.seekToEndOfFile(); file.write(bytes); file.closeFile()
        }
    }
}
let delegate = AppDelegate()
let app = NSApplication.shared
app.delegate = delegate
app.run()
