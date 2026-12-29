import SwiftUI

/// The efforts a model takes, to choose one. Nothing for a model without them.
struct EffortPicker: View {
    let title: LocalizedStringKey
    let model: String

    @Environment(SettingsStore.self) private var settings

    var body: some View {
        let efforts = ModelCatalog.efforts(for: model)
        if !efforts.isEmpty {
            Picker(title, selection: selection) {
                Text(verbatim: Effort.title(of: nil)).tag(Effort?.none)
                ForEach(efforts, id: \.self) { effort in
                    Text(verbatim: Effort.title(of: effort)).tag(Effort?.some(effort))
                }
            }
        }
    }

    private var selection: Binding<Effort?> {
        Binding {
            settings.effort(for: model)
        } set: { effort in
            settings.setEffort(effort, for: model)
        }
    }
}

extension Effort {
    /// Nil is the model's default.
    static func title(of effort: Effort?) -> String {
        guard let effort else { return String(localized: "Default") }
        return switch effort {
        case .off: String(localized: "No reasoning")
        case .low: String(localized: "Low")
        case .medium: String(localized: "Medium")
        case .high: String(localized: "High")
        case .xhigh: String(localized: "Very high")
        case .max: String(localized: "Maximum")
        }
    }
}
