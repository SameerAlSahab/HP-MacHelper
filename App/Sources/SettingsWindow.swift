// SPDX-License-Identifier: GPL-2.0-only
// AppKit settings window, so it works from macOS 10.13 onwards.
import AppKit

final class SettingsWindow: NSObject, NSWindowDelegate {
    static let shared = SettingsWindow()
    private var window: NSWindow?
    private var timer: Timer?
    private var monitor: Any?
    private let brightness = NSButton(checkboxWithTitle: "DIY Auto Brightness", target: nil, action: nil)
    private let cameraPopup = NSPopUpButton()
    private let checkButton = NSButton(title: "Check now", target: nil, action: nil)
    private let brightnessStatus = NSTextField(labelWithString: "")
    private let shortcut = NSButton(title: "", target: nil, action: nil)
    private let face = NSButton(checkboxWithTitle: "HP Face Unlock", target: nil, action: nil)
    private let password = NSSecureTextField()
    private let faceStatus = NSTextField(labelWithString: "")

    func show() {
        if window == nil { build() }
        reloadCameras(); refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.refresh() }
        NSApp.setActivationPolicy(.regular)
        window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }

    private func button(_ title: String, _ action: Selector) -> NSButton {
        return NSButton(title: title, target: self, action: action)
    }

    private func build() {
        for (control, action) in [(brightness, #selector(toggleBrightness)), (checkButton, #selector(checkNow)),
                                  (shortcut, #selector(recordShortcut)), (face, #selector(toggleFace))] {
            control.target = self; control.action = action
        }
        cameraPopup.target = self; cameraPopup.action = #selector(pickCamera)
        password.placeholderString = "Login password"
        var views: [NSView] = [brightness, cameraPopup, checkButton, brightnessStatus,
                               NSTextField(labelWithString: "Mic mute shortcut (click, then press keys; Esc cancels)"), shortcut]
        if #available(macOS 13.0, *) {
            views += [face, password, button("Register face", #selector(registerFace)),
                      button("Delete face data", #selector(forgetFace)), faceStatus]
        } else {
            views.append(NSTextField(labelWithString: "Face Unlock needs macOS 13 or later."))
        }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            content.widthAnchor.constraint(equalToConstant: 380)])
        if #available(macOS 13.0, *) { password.widthAnchor.constraint(equalToConstant: 260).isActive = true }
        let controller = NSViewController()
        controller.view = content
        let w = NSWindow(contentViewController: controller)
        w.title = "HP-MacHelper"; w.styleMask = [.titled, .closable, .miniaturizable]
        w.isReleasedWhenClosed = false; w.delegate = self; w.center(); window = w
    }

    private func reloadCameras() {
        cameraPopup.removeAllItems()
        cameraPopup.addItem(withTitle: "Default camera")
        for camera in AutoBrightness.shared.cameras {
            let item = NSMenuItem(title: camera.localizedName, action: nil, keyEquivalent: "")
            item.representedObject = camera.uniqueID
            cameraPopup.menu?.addItem(item)
            if camera.uniqueID == AutoBrightness.shared.cameraID { cameraPopup.select(item) }
        }
    }

    private func refresh() {
        let model = AutoBrightness.shared
        brightness.state = model.enabled ? .on : .off
        checkButton.isEnabled = model.enabled
        brightnessStatus.stringValue = model.status
        if monitor == nil { shortcut.title = MicHotKey.shared.label }
        if #available(macOS 13.0, *) {
            face.state = FaceUnlock.shared.enabled ? .on : .off
            faceStatus.stringValue = FaceUnlock.shared.status
        }
    }

    @objc private func toggleBrightness() { AutoBrightness.shared.enabled = brightness.state == .on }
    @objc private func pickCamera() { AutoBrightness.shared.cameraID = cameraPopup.selectedItem?.representedObject as? String ?? "" }
    @objc private func checkNow() { AutoBrightness.shared.measure(force: false) }
    @objc private func recordShortcut() {
        guard monitor == nil else { return }
        shortcut.title = "Press keys…"
        MicHotKey.shared.unregister()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode != 53 { MicHotKey.shared.save(event) }
            self?.endRecording()
            return nil
        }
    }
    private func endRecording() {
        guard let m = monitor else { return }
        NSEvent.removeMonitor(m); monitor = nil
        MicHotKey.shared.register(); refresh()
    }
    @objc private func toggleFace() {
        if #available(macOS 13.0, *) { FaceUnlock.shared.enabled = face.state == .on }
    }
    @objc private func registerFace() {
        if #available(macOS 13.0, *) { FaceUnlock.shared.register(password: password.stringValue); password.stringValue = "" }
    }
    @objc private func forgetFace() {
        if #available(macOS 13.0, *) { FaceUnlock.shared.forget() }
    }

    func windowWillClose(_ notification: Notification) {
        endRecording()
        timer?.invalidate(); timer = nil
        password.stringValue = ""
        NSApp.setActivationPolicy(.accessory)
    }
}
