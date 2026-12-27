import AppKit
import AVFoundation
import SwiftUI

// DIY auto brightness: a short camera look after movement, wake, or every 10 minutes.
final class AutoBrightness: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate, NSWindowDelegate {
    static let shared = AutoBrightness()
    private let store = UserDefaults.standard
    private let queue = DispatchQueue(label: "hpmachelper.camera")
    @Published var status = "Off"
    @Published var enabled = UserDefaults.standard.bool(forKey: "BrightnessOn") {
        didSet { store.set(enabled, forKey: "BrightnessOn"); if enabled { measure(force: true) } else { status = "Off" } }
    }
    @Published var cameraID = UserDefaults.standard.string(forKey: "CameraID") ?? "" {
        didSet { store.set(cameraID, forKey: "CameraID") }
    }
    // Hackintosh webcams are USB devices, so include external cameras too.
    var cameras: [AVCaptureDevice] {
        var types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera]
        if #available(macOS 14.0, *) { types.append(.external) } else { types.append(.externalUnknown) }
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified).devices
        // Skip virtual and infrared cameras; list the HD camera first so it is the default.
        return found.filter { !$0.localizedName.contains("Virtual") && !$0.localizedName.contains(" IR ") }
            .sorted { $0.localizedName.contains("HD") && !$1.localizedName.contains("HD") }
    }
    private var session: AVCaptureSession?
    private var started = Date(), lastCheck = Date.distantPast
    private var samples: [Double] = []
    private var last: [Double]?
    private var moved = false
    private var window: NSWindow?

    func start() {
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.watch() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self?.measure(force: true) }
        }
        if enabled { measure(force: true) }
    }

    private func watch() {
        guard enabled else { return }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IntelISH"))
        if service != 0 {
            defer { IOObjectRelease(service) }
            if let s = IORegistryEntryCreateCFProperty(service, "AccelSample" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any] {
                let now = ["RawX", "RawY", "RawZ"].compactMap { (s[$0] as? NSNumber).map { $0.doubleValue / 1_000_000 } }
                if now.count == 3, let old = last {
                    let delta = zip(now, old).map { abs($0 - $1) }.reduce(0, +)
                    if delta > 0.25 { moved = true }
                    else if moved && delta < 0.05 && Date().timeIntervalSince(lastCheck) > 30 { moved = false; measure(force: true) }
                }
                if now.count == 3 { last = now }
            }
        }
        if Date().timeIntervalSince(lastCheck) > 600 { measure(force: true) }
    }

    private var display: CGDirectDisplayID? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 8), n: UInt32 = 0
        CGGetOnlineDisplayList(8, &ids, &n)
        return ids.prefix(Int(n)).first { CGDisplayIsBuiltin($0) != 0 && CGDisplayIsAsleep($0) == 0 }
    }

    func measure(force: Bool) {
        guard enabled || force, session == nil, display != nil else { return }
        lastCheck = Date()
        AVCaptureDevice.requestAccess(for: .video) { [weak self] ok in
            DispatchQueue.main.async { ok ? self?.capture() : (self?.status = "Camera permission denied") }
        }
    }

    private func capture() {
        guard enabled, session == nil else { return }
        guard let camera = cameras.first(where: { $0.uniqueID == cameraID }) ?? cameras.first,
              let input = try? AVCaptureDeviceInput(device: camera) else { status = "No camera"; return }
        let s = AVCaptureSession(), out = AVCaptureVideoDataOutput()
        s.sessionPreset = .low
        out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        out.setSampleBufferDelegate(self, queue: queue)
        guard s.canAddInput(input), s.canAddOutput(out) else { status = "Camera busy"; return }
        s.addInput(input); s.addOutput(out); session = s; status = "Looking…"
        queue.async { self.samples = []; self.started = Date(); s.startRunning() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            if self?.session === s { self?.finish(nil) }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        // Wait for the camera's own exposure to settle before reading.
        guard Date().timeIntervalSince(started) > 1.5, samples.count < 5,
              let image = CMSampleBufferGetImageBuffer(buffer) else { return }
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(image, 0)?.assumingMemoryBound(to: UInt8.self) else { return }
        let w = CVPixelBufferGetWidthOfPlane(image, 0), h = CVPixelBufferGetHeightOfPlane(image, 0)
        let row = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        var sum = 0, count = 0
        for y in stride(from: 0, to: h, by: 8) { for x in stride(from: 0, to: w, by: 8) { sum += Int(base[y * row + x]); count += 1 } }
        samples.append(Double(sum) / Double(max(count, 1)) / 255)
        if samples.count == 5 {
            let mean = samples.reduce(0, +) / 5
            DispatchQueue.main.async { self.finish(mean) }
        }
    }

    private func finish(_ luma: Double?) {
        guard let s = session else { return }
        session = nil; queue.async { s.stopRunning() }
        guard enabled, let luma, let id = display else { status = enabled ? "No reading" : "Off"; return }
        // A nearly black frame usually means the shutter is closed: change nothing.
        if luma < 0.03 { status = "Camera covered or very dark"; return }
        let target = Float(min(1, max(0.15, 0.15 + 0.85 * (max(0, luma - 0.05) / 0.55).squareRoot())))
        setBrightness(id, target)
        status = "Set to \(Int(target * 100))%"
    }

    // Private API: moves the same brightness slider that System Settings shows.
    private func setBrightness(_ id: CGDirectDisplayID, _ target: Float) {
        typealias Get = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
        typealias Set = @convention(c) (CGDirectDisplayID, Float) -> Int32
        guard let lib = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW),
              let g = dlsym(lib, "DisplayServicesGetBrightness"), let p = dlsym(lib, "DisplayServicesSetBrightness") else { return }
        let get = unsafeBitCast(g, to: Get.self), set = unsafeBitCast(p, to: Set.self)
        var from: Float = target
        _ = get(id, &from)
        for i in 1...10 {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.05) { _ = set(id, from + (target - from) * Float(i) / 10) }
        }
    }

    func showSettings() {
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(model: self)))
            w.title = "HP-MacHelper"; w.styleMask = [.titled, .closable, .miniaturizable]
            w.isReleasedWhenClosed = false; w.delegate = self; w.center(); window = w
        }
        NSApp.setActivationPolicy(.regular)
        window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) { NSApp.setActivationPolicy(.accessory) }
}

struct SettingsView: View {
    @ObservedObject var model: AutoBrightness
    var body: some View {
        Form {
            Toggle("DIY Auto Brightness", isOn: $model.enabled)
            Picker("Camera", selection: $model.cameraID) {
                Text("Default").tag("")
                ForEach(model.cameras, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
            }
            Button("Check now") { model.measure(force: false) }.disabled(!model.enabled)
            Text(model.status).foregroundColor(.secondary)
            Text("The camera light turns on briefly. No images are saved.").font(.caption)
            FaceSection()
        }
        .padding(20).frame(width: 380)
    }
}
