import SwiftUI
#if canImport(LFGCore)
import LFGCore
#endif

/// One model/effort dropdown for live composers and session/task creation.
struct ModelEffortMenu<LabelView: View>: View {
    let sections: [ModelMenuSection]
    let selectedAgent: AgentKind
    let selectedModel: String?
    let efforts: [String]
    let selectedEffort: String?
    var includesDefaultEffort = false
    var modelsDisabled = false
    var effortDisabled = false
    var effortTitle = "Effort"
    var notice: String? = nil
    let identifier: String
    let onModel: (AgentModelSelection) -> Void
    let onEffort: (String?) -> Void
    @ViewBuilder let label: () -> LabelView

    var body: some View {
        Menu {
            if let notice { Text(notice) }
            ForEach(sections.indices, id: \.self) { index in
                let section = sections[index]
                Section(section.title) {
                    ForEach(section.models, id: \.self) { model in
                        Button { onModel(.init(agent: section.agent, model: model)) } label: {
                            if selectedAgent == section.agent && selectedModel == model {
                                Label(ModelChipLabel.model(model), systemImage: "checkmark")
                            } else { Text(ModelChipLabel.model(model)) }
                        }
                        .disabled(modelsDisabled)
                        .accessibilityIdentifier("\(identifier).model.\(section.agent.rawValue).\(model.isEmpty ? "default" : model)")
                    }
                }
            }
            if !efforts.isEmpty {
                Section(effortTitle) {
                    if includesDefaultEffort {
                        Button { onEffort(nil) } label: {
                            if selectedEffort == nil { Label("Default", systemImage: "checkmark") }
                            else { Text("Default") }
                        }
                        .disabled(effortDisabled)
                        .accessibilityIdentifier("\(identifier).effort.default")
                    }
                    ForEach(efforts, id: \.self) { effort in
                        Button { onEffort(effort) } label: {
                            if selectedEffort == effort { Label(SessionEffort.displayName(effort), systemImage: "checkmark") }
                            else { Text(SessionEffort.displayName(effort)) }
                        }
                        .disabled(effortDisabled)
                        .accessibilityIdentifier("\(identifier).effort.\(effort)")
                    }
                }
            }
        } label: { label() }
        .accessibilityIdentifier(identifier)
    }
}
