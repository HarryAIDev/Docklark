import AppKit

enum WorkspacePresentationPreset: String, CaseIterable {
    case terminal, operations
    var title: String {
        self == .terminal ? toolText("终端布局", "Terminal layout") : toolText("运维布局", "Operations layout")
    }
}

@MainActor
final class WorkspacePanelPreferences {
    private let defaults: UserDefaults
    private let persists: Bool
    private var transientPreset = WorkspacePresentationPreset.terminal
    private var transientWidth: CGFloat = 280
    private var transientHeight: CGFloat = 260
    private var transientAssistantWidth: CGFloat = 420
    init(defaults: UserDefaults = .standard, persists: Bool = true) { self.defaults = defaults; self.persists = persists }
    var preset: WorkspacePresentationPreset {
        get { persists ? WorkspacePresentationPreset(rawValue: defaults.string(forKey: "Docklark.Panels.Preset") ?? "") ?? .terminal : transientPreset }
        set { transientPreset = newValue; if persists { defaults.set(newValue.rawValue, forKey: "Docklark.Panels.Preset") } }
    }
    var inspectorWidth: CGFloat {
        get { persists ? dimension("InspectorWidth", fallback: 280, range: 280...480) : transientWidth }
        set { transientWidth = min(480, max(280, newValue)); if persists { defaults.set(Double(transientWidth), forKey: "Docklark.Panels.InspectorWidth") } }
    }
    var filesHeight: CGFloat {
        get { persists ? dimension("FilesHeight", fallback: 260, range: 220...900) : transientHeight }
        set { transientHeight = min(900, max(220, newValue)); if persists { defaults.set(Double(transientHeight), forKey: "Docklark.Panels.FilesHeight") } }
    }
    var assistantWidth: CGFloat {
        get { persists ? dimension("AssistantWidth", fallback: 420, range: 360...720) : transientAssistantWidth }
        set { transientAssistantWidth = min(720, max(360, newValue)); if persists { defaults.set(Double(transientAssistantWidth), forKey: "Docklark.Panels.AssistantWidth") } }
    }
    private func dimension(_ name: String, fallback: CGFloat, range: ClosedRange<CGFloat>) -> CGFloat {
        guard let value = defaults.object(forKey: "Docklark.Panels." + name) as? Double, value.isFinite else { return fallback }
        return min(range.upperBound, max(range.lowerBound, CGFloat(value)))
    }
}
