// SPDX-License-Identifier: GPL-2.0-only
// Mute lights and mic mute for HP CX8200 laptops.
// LEDs need AppleALC with boot-arg alcverbs=1. Speaker LED = codec GPIO0, mic LED = GPIO1.
import AppKit
import Carbon.HIToolbox
import CoreAudio
import IOKit

// MARK: - Codec verbs through AppleALC's user client
private final class CodecVerbs {
    private var connection: io_connect_t = 0
    private(set) var generation = 0   // bumps on every (re)connect

    var ready: Bool { return open() }

    private func open() -> Bool {
        if connection != 0 { return true }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(0, IOServiceMatching("ALCUserClientProvider"), &iterator) == KERN_SUCCESS else { return false }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            // HDMI codecs match too, so pick the Conexant CX8200 by vendor ID.
            var parent: io_registry_entry_t = 0
            guard connection == 0, IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent) == KERN_SUCCESS else { continue }
            let vendor = IORegistryEntryCreateCFProperty(parent, "IOHDACodecVendorID" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber
            IOObjectRelease(parent)
            if vendor?.uint32Value == 0x14F12008, IOServiceOpen(service, mach_task_self_, 0, &connection) == KERN_SUCCESS {
                generation += 1
            }
        }
        return connection != 0
    }

    @discardableResult
    func send(_ nid: UInt64, _ verb: UInt64, _ param: UInt64) -> UInt32? {
        guard open() else { return nil }
        let input: [UInt64] = [nid, verb, param]
        var output: UInt64 = 0, count: UInt32 = 1
        guard IOConnectCallScalarMethod(connection, 0, input, 3, &output, &count) == KERN_SUCCESS else {
            IOServiceClose(connection); connection = 0; return nil
        }
        return UInt32(truncatingIfNeeded: output)
    }

    // Read-modify-write keeps other GPIO bits as they were.
    private func setBits(get: UInt64, set: UInt64, mask: UInt32, value: UInt32) -> Bool {
        guard let current = send(1, get, 0) else { return false }
        return send(1, set, UInt64((current & 0xFF & ~mask) | (value & mask))) != nil
    }

    func setLights(_ value: UInt32) -> Bool {
        return setBits(get: 0xF16, set: 0x716, mask: 3, value: 3)
            && setBits(get: 0xF17, set: 0x717, mask: 3, value: 3)
            && setBits(get: 0xF15, set: 0x715, mask: 3, value: value)
    }

    // Speaker amp settings from HP's Windows preset for 103C:827D.
    func applyHPAmp() {
        let commands: [UInt32] = [0x01C3A00B, 0x01C64F01, 0x01B30504, 0x01C6A20C, 0x01C6A20F]
        for c in commands { send(UInt64((c >> 20) & 0xFF), UInt64((c >> 16) & 0xF), UInt64(c & 0xFFFF)) }
    }
}

// MARK: - CoreAudio helpers
private enum Audio {
    static func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        _ element: UInt32 = 0) -> AudioObjectPropertyAddress {
        return AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }
    static func get<T>(_ id: AudioObjectID, _ a: AudioObjectPropertyAddress, _ initial: T) -> T? {
        var a = a, value = initial, size = UInt32(MemoryLayout<T>.size)
        guard AudioObjectHasProperty(id, &a) else { return nil }
        let status = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(id, &a, 0, nil, &size, $0) }
        return status == noErr ? value : nil
    }
    static func set<T>(_ id: AudioObjectID, _ a: AudioObjectPropertyAddress, _ value: T) {
        var a = a, value = value
        var settable: DarwinBoolean = false
        guard AudioObjectHasProperty(id, &a), AudioObjectIsPropertySettable(id, &a, &settable) == noErr, settable.boolValue else { return }
        _ = withUnsafeMutablePointer(to: &value) { AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<T>.size), $0) }
    }
    static func defaultDevice(_ selector: AudioObjectPropertySelector) -> AudioDeviceID? {
        let id: AudioDeviceID? = get(AudioObjectID(kAudioObjectSystemObject), address(selector), AudioDeviceID(0))
        return id == 0 ? nil : id
    }
    static func builtInMic() -> AudioDeviceID? {
        var a = address(kAudioHardwarePropertyDevices), size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &a, 0, nil, &size) == noErr, size > 0 else { return nil }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &a, 0, nil, &size, &ids) == noErr else { return nil }
        return ids.first { id in
            var streams = Audio.address(kAudioDevicePropertyStreams, kAudioDevicePropertyScopeInput)
            var bytes: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &bytes) == noErr, bytes > 0 else { return false }
            return Audio.get(id, Audio.address(kAudioDevicePropertyTransportType), UInt32(0)) == kAudioDeviceTransportTypeBuiltIn
        }
    }
    static func volumes(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> [(UInt32, Float32)] {
        return [0, 1, 2].compactMap { (element: UInt32) -> (UInt32, Float32)? in
            guard let v = Audio.get(id, Audio.address(kAudioDevicePropertyVolumeScalar, scope, element), Float32(0)) else { return nil }
            return (element, v)
        }
    }
    static func muteFlag(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> Bool {
        return get(id, address(kAudioDevicePropertyMute, scope), UInt32(0)) == 1
    }
    // Muted by the mute key, or with the slider dragged to zero.
    static func isSilent(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> Bool {
        if muteFlag(id, scope) { return true }
        let v = volumes(id, scope)
        return !v.isEmpty && v.allSatisfy { $0.1 <= 0.001 }
    }
    // Volume is remembered per device and per input source (internal or jack).
    static func key(_ id: AudioDeviceID) -> String {
        var a = address(kAudioDevicePropertyDeviceUID)
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        _ = AudioObjectGetPropertyData(id, &a, 0, nil, &size, &uid)
        let name = uid.map { $0.takeRetainedValue() as String } ?? "\(id)"
        let source = get(id, address(kAudioDevicePropertyDataSource, kAudioDevicePropertyScopeInput), UInt32(0)) ?? 0
        return "\(name)#\(source)"
    }
}

// MARK: - Controller
final class AudioLights: NSObject {
    static let shared = AudioLights()
    private let queue = DispatchQueue(label: "hpmachelper.audio")
    private let codec = CodecVerbs()
    private let store = UserDefaults.standard
    private var timer: DispatchSourceTimer?
    // Touched only on `queue`.
    private var written: UInt32?, lastWrite = Date.distantPast, lastTick = Date()
    private var lastMic: Bool?, ampGeneration = -1
    // Read on the main thread for the menu.
    private(set) var micMuted = false
    private(set) var lightsReady = false

    var ampEnabled: Bool {
        get { return store.bool(forKey: "HPAmp") }
        set { store.set(newValue, forKey: "HPAmp"); queue.async { self.ampGeneration = -1 } }
    }

    func start() {
        guard timer == nil else { return }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.queue.asyncAfter(deadline: .now() + 2) { self?.written = nil; self?.ampGeneration = -1 }
        }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(250), leeway: .milliseconds(50))
        t.setEventHandler { [weak self] in self?.tick() }
        timer = t; t.resume()
    }

    func toggleMic() {
        queue.async {
            let current = Audio.defaultDevice(kAudioHardwarePropertyDefaultInputDevice)
            var targets: [AudioDeviceID] = []
            if let internalMic = Audio.builtInMic() { targets.append(internalMic) }
            if let c = current, !targets.contains(c) { targets.append(c) }
            guard let active = current ?? targets.first else { return }
            let mute = !Audio.isSilent(active, kAudioDevicePropertyScopeInput)
            for id in targets { mute ? self.mute(id) : self.unmute(id) }
            self.tick()
        }
    }

    private func mute(_ id: AudioDeviceID) {
        let scope = kAudioDevicePropertyScopeInput, key = Audio.key(id)
        var saved = store.dictionary(forKey: "MicSaved") as? [String: Double] ?? [:]
        if let v = Audio.volumes(id, scope).map({ $0.1 }).max(), v > 0.001 { saved[key] = Double(v) }
        store.set(saved, forKey: "MicSaved")
        for (element, _) in Audio.volumes(id, scope) {
            Audio.set(id, Audio.address(kAudioDevicePropertyVolumeScalar, scope, element), Float32(0))
        }
        Audio.set(id, Audio.address(kAudioDevicePropertyMute, scope), UInt32(1))
        var ours = store.stringArray(forKey: "MicMutedByUs") ?? []
        if !ours.contains(key) { ours.append(key); store.set(ours, forKey: "MicMutedByUs") }
    }

    private func unmute(_ id: AudioDeviceID) {
        let scope = kAudioDevicePropertyScopeInput, key = Audio.key(id)
        let saved = store.dictionary(forKey: "MicSaved") as? [String: Double] ?? [:]
        Audio.set(id, Audio.address(kAudioDevicePropertyMute, scope), UInt32(0))
        for (element, v) in Audio.volumes(id, scope) where v <= 0.001 {
            Audio.set(id, Audio.address(kAudioDevicePropertyVolumeScalar, scope, element), Float32(saved[key] ?? 0.5))
        }
        store.set((store.stringArray(forKey: "MicMutedByUs") ?? []).filter { $0 != key }, forKey: "MicMutedByUs")
    }

    private func tick() {
        let now = Date()
        if now.timeIntervalSince(lastTick) > 2 { written = nil; ampGeneration = -1 }   // slept
        lastTick = now

        var mic = false
        if let input = Audio.defaultDevice(kAudioHardwarePropertyDefaultInputDevice) {
            let scope = kAudioDevicePropertyScopeInput
            // Slider raised by hand while we hold the mute flag: treat that as unmute.
            if (store.stringArray(forKey: "MicMutedByUs") ?? []).contains(Audio.key(input)),
               Audio.volumes(input, scope).contains(where: { $0.1 > 0.001 }) {
                unmute(input)
            }
            mic = Audio.isSilent(input, scope)
        }
        var speaker = false
        if let output = Audio.defaultDevice(kAudioHardwarePropertyDefaultOutputDevice) {
            speaker = Audio.isSilent(output, kAudioDevicePropertyScopeOutput)
        }

        let value: UInt32 = (speaker ? 1 : 0) | (mic ? 2 : 0)
        if value != written || now.timeIntervalSince(lastWrite) >= 10 {
            let ok = codec.setLights(value)
            written = ok ? value : nil
            lastWrite = ok ? now : .distantPast
            DispatchQueue.main.async { self.lightsReady = ok }
        }
        if ampEnabled && codec.ready && ampGeneration != codec.generation {
            codec.applyHPAmp(); ampGeneration = codec.generation
        }
        if mic != lastMic {
            let announce = lastMic != nil
            lastMic = mic
            DispatchQueue.main.async {
                self.micMuted = mic
                if announce { Toast.show(mic ? "Microphone muted" : "Microphone on") }
            }
        }
    }
}

// MARK: - On-screen notice
enum Toast {
    private static var panel: NSPanel?
    private static var serial = 0
    static func show(_ text: String) {
        panel?.orderOut(nil)
        guard let screen = NSScreen.main else { return }
        let frame = NSRect(x: screen.frame.midX - 120, y: screen.frame.minY + 140, width: 240, height: 48)
        let p = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false; p.backgroundColor = .clear; p.ignoresMouseEvents = true
        p.level = .statusBar; p.collectionBehavior = [.canJoinAllSpaces, .stationary]
        let view = NSView(frame: NSRect(origin: .zero, size: frame.size))
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor(white: 0, alpha: 0.85).cgColor
        view.layer?.cornerRadius = 14
        let label = NSTextField(labelWithString: text)
        label.textColor = .white; label.alignment = .center; label.font = .systemFont(ofSize: 15, weight: .medium)
        label.frame = NSRect(x: 0, y: 14, width: 240, height: 20)
        view.addSubview(label); p.contentView = view
        p.orderFrontRegardless(); panel = p
        serial += 1
        let mine = serial
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { if mine == serial { panel?.orderOut(nil) } }
    }
}

// MARK: - Global shortcut (Carbon: works on every macOS, needs no permission)
final class MicHotKey {
    static let shared = MicHotKey()
    private var ref: EventHotKeyRef?
    private var installed = false
    private let store = UserDefaults.standard

    var label: String { return store.string(forKey: "MicKeyLabel") ?? "⌃⌥⌘M" }

    func register() {
        if !installed {
            var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in AudioLights.shared.toggleMic(); return noErr }, 1, &type, nil, nil)
            installed = true
        }
        unregister()
        let code = store.object(forKey: "MicKeyCode") as? Int ?? kVK_ANSI_M
        let mods = store.object(forKey: "MicKeyMods") as? Int ?? (controlKey | optionKey | cmdKey)
        let id = EventHotKeyID(signature: OSType(0x48504D43), id: 1)
        RegisterEventHotKey(UInt32(code), UInt32(mods), id, GetApplicationEventTarget(), 0, &ref)
    }

    func unregister() {
        if let r = ref { UnregisterEventHotKey(r); ref = nil }
    }

    func save(_ event: NSEvent) {
        var mods = 0, text = ""
        if event.modifierFlags.contains(.control) { mods |= controlKey; text += "⌃" }
        if event.modifierFlags.contains(.option) { mods |= optionKey; text += "⌥" }
        if event.modifierFlags.contains(.shift) { mods |= shiftKey; text += "⇧" }
        if event.modifierFlags.contains(.command) { mods |= cmdKey; text += "⌘" }
        let name = event.charactersIgnoringModifiers?.uppercased() ?? ""
        let printable = name.unicodeScalars.first.map { $0.value > 32 && $0.value < 127 } ?? false
        text += printable ? name : "key \(event.keyCode)"
        store.set(Int(event.keyCode), forKey: "MicKeyCode")
        store.set(mods, forKey: "MicKeyMods")
        store.set(text, forKey: "MicKeyLabel")
    }
}
