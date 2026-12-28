import AppKit
import AVFoundation
import CoreImage
import OpenDirectory
import SwiftUI

// HP Face Unlock: IR camera only. A convenience feature, not Apple Face ID.
@available(macOS 13.0, *)
final class FaceUnlock: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    static let shared = FaceUnlock()
    var enabled = UserDefaults.standard.bool(forKey: "FaceOn") {
        didSet { UserDefaults.standard.set(enabled, forKey: "FaceOn"); if !enabled { stop("Off") } }
    }
    var status = "Ready"
    private let queue = DispatchQueue(label: "hpmachelper.face")            // frames
    private let cameraQueue = DispatchQueue(label: "hpmachelper.face.camera") // start and stop
    private let context = CIContext()
    private var session: AVCaptureSession?
    private var output: AVCaptureVideoDataOutput?
    private var watchdog: Timer?
    private var pendingWake: DispatchWorkItem?
    private var lastSuccess = Date.distantPast
    private var embedder: ArcFaceEmbedder?
    private var enrolling = false
    // Touched only on `queue`.
    private var current: AVCaptureOutput?, dark: Double?, hits = 0, templates: [[Float]] = [], collected: [[Float]] = [], done = false
    private var panel: NSPanel?
    private let pill = PillModel()

    func start() {
        let c = NSWorkspace.shared.notificationCenter
        for n in [NSWorkspace.screensDidWakeNotification, NSWorkspace.didWakeNotification] {
            c.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in self?.wake() }
        }
        for n in [NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification] {
            c.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in
                self?.pendingWake?.cancel(); self?.cancelScan("Ready")
            }
        }
        // Unlocked by password or Touch ID while we were still looking: release the camera.
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil, queue: .main) { [weak self] _ in self?.pendingWake?.cancel(); self?.cancelScan("Unlocked") }
        NotificationCenter.default.addObserver(forName: Notification.Name("AVCaptureSessionRuntimeErrorNotification"), object: nil, queue: .main) { [weak self] note in
            if let s = self?.session, note.object as? AVCaptureSession === s { self?.stop("Camera error") }
        }
    }

    // Both wake notifications arrive together: merge them into one scan.
    private func wake() {
        pendingWake?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.locked, Date().timeIntervalSince(self.lastSuccess) > 8 else { return }
            self.scan(enroll: false)
        }
        pendingWake = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    // Ends an unlock scan only. Registration keeps running.
    private func cancelScan(_ message: String) {
        if session != nil && !enrolling { stop(message) }
    }

    private var locked: Bool { (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false }

    // MARK: Keychain
    private func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "HP-MacHelper.face", kSecAttrAccount as String: key]
    }
    private func save(_ key: String, _ data: Data) -> Bool {
        SecItemDelete(query(key) as CFDictionary)
        var q = query(key); q[kSecValueData as String] = data
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }
    private func load(_ key: String) -> Data? {
        var q = query(key); q[kSecReturnData as String] = true
        var out: AnyObject?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess ? out as? Data : nil
    }
    func forget() { SecItemDelete(query("password") as CFDictionary); SecItemDelete(query("face") as CFDictionary); enabled = false; status = "Deleted" }

    func register(password: String) {
        // Check the password first, so a typo is never typed at the lock screen.
        guard let node = try? ODNode(session: ODSession.default(), type: ODNodeType(kODNodeTypeLocalNodes)),
              let user = try? node.record(withRecordType: kODRecordTypeUsers, name: NSUserName(), attributes: nil),
              (try? user.verifyPassword(password)) != nil else { status = "Wrong password"; return }
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        guard save("password", Data(password.utf8)) else { status = "Keychain error"; return }
        scan(enroll: true)
    }

    // MARK: Camera
    func scan(enroll: Bool) {
        guard session == nil, enroll || enabled else { return }
        var type = AVCaptureDevice.DeviceType.externalUnknown
        if #available(macOS 14.0, *) { type = .external }
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: [type, .builtInWideAngleCamera], mediaType: .video, position: .unspecified).devices
        guard let camera = found.first(where: { $0.localizedName.contains(" IR ") }),
              let input = try? AVCaptureDeviceInput(device: camera) else { status = "IR camera not found"; return }
        var stored: [[Float]] = []
        if !enroll {
            guard let d = load("face"), let t = try? JSONDecoder().decode([[Float]].self, from: d) else { status = "Register first"; return }
            stored = t
        }
        if embedder == nil { embedder = try? ArcFaceEmbedder() }
        guard embedder != nil else { status = "Model failed to load"; return }
        let s = AVCaptureSession(), out = AVCaptureVideoDataOutput()
        out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        out.setSampleBufferDelegate(self, queue: queue)
        guard s.canAddInput(input), s.canAddOutput(out) else { status = "Camera busy"; return }
        s.addInput(input); s.addOutput(out); session = s; output = out; enrolling = enroll
        status = enroll ? "Look at the camera and turn your head slightly…" : "Scanning…"
        show(.scanning)
        queue.async { self.current = out; self.dark = nil; self.hits = 0; self.collected = []; self.templates = stored; self.done = false }
        cameraQueue.async { s.startRunning() }
        let deadline = Date().addingTimeInterval(enroll ? 20 : 6)
        watchdog = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            guard let self = self, self.session === s else { return }
            if !enroll && !self.locked { self.stop("Unlocked") }
            else if Date() >= deadline { self.stop("Not recognised"); self.show(.failed) }
        }
    }

    // Turns the camera and its IR emitter off. Safe to call more than once.
    private func stop(_ message: String) {
        watchdog?.invalidate(); watchdog = nil
        status = message; panel?.orderOut(nil)
        guard let s = session else { return }
        let out = output
        session = nil; output = nil
        out?.setSampleBufferDelegate(nil, queue: nil)
        queue.async { self.done = true; self.current = nil }
        cameraQueue.async {
            s.stopRunning()
            s.beginConfiguration()
            s.inputs.forEach { s.removeInput($0) }
            s.outputs.forEach { s.removeOutput($0) }
            s.commitConfiguration()
        }
    }

    private func brightness(_ image: CIImage, _ rect: CGRect) -> Double {
        let avg = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: rect)])
        var p = [UInt8](repeating: 0, count: 4)
        context.render(avg, toBitmap: &p, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: nil)
        return Double(p[1])
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard !done, output === current, let pixels = CMSampleBufferGetImageBuffer(buffer) else { return }
        let image = CIImage(cvPixelBuffer: pixels)
        // The IR LEDs blink: remember the unlit frame and recognise only lit ones.
        let whole = brightness(image, image.extent)
        if let d = dark, whole > d + 6 {} else { if dark == nil || whole < dark! + 6 { dark = whole }; return }
        guard let cg = context.createCGImage(image, from: image.extent) else { return }
        guard let face = try? FaceDetector.detectFaces(in: cg).max(by: { $0.boundingBox.width < $1.boundingBox.width }),
              face.normalizedBoundingBox.width > 0.18 else { return }
        let b = face.normalizedBoundingBox, w = CGFloat(cg.width), h = CGFloat(cg.height)
        // A real face close to the LEDs gets clearly brighter when they light up.
        let region = CGRect(x: b.minX * w, y: b.minY * h, width: b.width * w, height: b.height * h)
        guard brightness(image, region) - (dark ?? 0) > 20,
              let aligned = FaceAligner.align(face, from: cg),
              let e = try? embedder?.embedding(for: aligned.image) else { return }
        if enrolling {
            collected.append(e)
            if collected.count == 20, let data = try? JSONEncoder().encode(collected) {
                done = true
                DispatchQueue.main.async { let ok = self.save("face", data); self.stop(ok ? "Face registered" : "Keychain error"); if ok { self.enabled = true } }
            }
        } else {
            let best = templates.map { FaceEmbedding.cosineSimilarity(e, $0) }.max() ?? 0
            hits = best > 0.55 ? hits + 1 : 0
            if hits == 3 { done = true; DispatchQueue.main.async { self.unlock() } }
        }
    }

    // MARK: Unlock
    private func unlock() {
        lastSuccess = Date(); stop("Recognised"); show(.success)
        guard locked, AXIsProcessTrusted(), let data = load("password"), let text = String(data: data, encoding: .utf8) else { return }
        for ch in text {
            var u = Array(String(ch).utf16)
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
                e?.keyboardSetUnicodeString(stringLength: u.count, unicodeString: &u); e?.post(tap: .cghidEventTap)
            }
        }
        for down in [true, false] { CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: down)?.post(tap: .cghidEventTap) }
    }

    // MARK: Animation
    private func show(_ state: PillModel.State) {
        if panel == nil, let screen = NSScreen.main {
            let p = NSPanel(contentRect: NSRect(x: screen.frame.midX - 130, y: screen.frame.maxY - 80, width: 260, height: 80),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.isOpaque = false; p.backgroundColor = .clear; p.ignoresMouseEvents = true
            p.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
            p.collectionBehavior = [.canJoinAllSpaces, .stationary]
            p.contentView = NSHostingView(rootView: PillView(model: pill))
            panel = p
        }
        pill.state = state; panel?.orderFrontRegardless()
        if let p = panel { LockScreenSpace.add(p) }
        if state != .scanning { DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in if self?.session == nil { self?.panel?.orderOut(nil) } } }
    }
}

// Private SkyLight calls, needed to draw above the lock screen.
enum LockScreenSpace {
    private static let lib = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
    private static func f<T>(_ n: String, _ t: T.Type) -> T? { dlsym(lib, n).map { unsafeBitCast($0, to: T.self) } }
    private static let connection = f("SLSMainConnectionID", (@convention(c) () -> Int32).self)?() ?? 0
    private static let space: Int32 = {
        let s = f("SLSSpaceCreate", (@convention(c) (Int32, Int32, Int32) -> Int32).self)?(connection, 1, 0) ?? 0
        _ = f("SLSSpaceSetAbsoluteLevel", (@convention(c) (Int32, Int32, Int32) -> Int32).self)?(connection, s, 400)
        _ = f("SLSShowSpaces", (@convention(c) (Int32, CFArray) -> Int32).self)?(connection, [s] as CFArray)
        return s
    }()
    static func add(_ window: NSWindow) {
        _ = f("SLSSpaceAddWindowsAndRemoveFromSpaces", (@convention(c) (Int32, Int32, CFArray, Int32) -> Int32).self)?(connection, space, [window.windowNumber] as CFArray, 7)
    }
}

@available(macOS 13.0, *)
final class PillModel: ObservableObject { enum State { case scanning, success, failed }; @Published var state = State.scanning }

@available(macOS 13.0, *)
struct PillView: View {
    @ObservedObject var model: PillModel
    @State private var spin = false
    var body: some View {
        let ok = model.state == .success, busy = model.state == .scanning
        HStack(spacing: 10) {
            Image(systemName: busy ? "faceid" : ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                .font(.system(size: 26)).foregroundColor(busy ? .white : ok ? .green : .red)
                .scaleEffect(busy && spin ? 1.15 : 1)
            if busy { Text("Looking for you").foregroundColor(.white) }
        }
        .padding(.horizontal, busy ? 24 : 16).frame(height: 52)
        .background(Capsule().fill(Color.black))
        .animation(.spring(response: 0.4, dampingFraction: 0.65), value: model.state)
        .animation(.easeInOut(duration: 0.6).repeatForever(), value: spin)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { spin = true }
    }
}
