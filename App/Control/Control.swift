import SwiftUI
import WidgetKit
import AppIntents

private let appID = "io.github.sameeralsahab.hpmachelper"

struct SetAutoRotate: SetValueIntent {
    static let title: LocalizedStringResource = "Set Auto-Rotate"
    @Parameter(title: "On") var value: Bool
    func perform() async throws -> some IntentResult {
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("\(appID).\(value ? "on" : "off")"), object: nil, userInfo: nil, deliverImmediately: true)
        return .result()
    }
}

struct OpenSettings: AppIntent {
    static let title: LocalizedStringResource = "HP-MacHelper Settings"
    func perform() async throws -> some IntentResult {
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("\(appID).settings"), object: nil, userInfo: nil, deliverImmediately: true)
        return .result()
    }
}

struct SettingsControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "\(appID).settings-control") {
            ControlWidgetButton(action: OpenSettings()) { Label("HP Settings", systemImage: "gearshape") }
        }
        .displayName("HP-MacHelper Settings")
    }
}

struct ToggleMicMute: AppIntent {
    static let title: LocalizedStringResource = "Mute or Unmute Microphone"
    func perform() async throws -> some IntentResult {
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("\(appID).micmute"), object: nil, userInfo: nil, deliverImmediately: true)
        return .result()
    }
}

struct MicControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "\(appID).mic-control") {
            ControlWidgetButton(action: ToggleMicMute()) { Label("Mic Mute", systemImage: "mic.slash.fill") }
        }
        .displayName("HP Mic Mute")
    }
}

struct Provider: ControlValueProvider {
    let previewValue = false
    func currentValue() async throws -> Bool {
        CFPreferencesAppSynchronize(appID as CFString)
        return CFPreferencesCopyAppValue("AutoRotate" as CFString, appID as CFString) as? Bool ?? false
    }
}

struct RotateControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "\(appID).control", provider: Provider()) { on in
            ControlWidgetToggle("Auto-Rotate", isOn: on, action: SetAutoRotate()) { isOn in
                Label(isOn ? "On" : "Off", systemImage: isOn ? "rotate.right.fill" : "lock.rotation")
            }
        }
        .displayName("Auto-Rotate")
    }
}

@main struct Controls: WidgetBundle {
    var body: some Widget { RotateControl(); SettingsControl(); MicControl() }
}
