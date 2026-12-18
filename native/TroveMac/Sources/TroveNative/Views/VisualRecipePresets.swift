import SwiftUI

struct VisualRecipePresets: View {
    @ObservedObject var app: AppState
    @ObservedObject var recipe: VisualRecipeSessionStore
    @ViewState private var presented = false
    @ViewState private var name = ""
    @ViewState private var saved: [VisualRecipePreset] = []
    @ViewState private var removing: VisualRecipePreset?
    @ViewState private var message: String?

    var body: some View {
        Button {
            name = ""
            message = nil
            saved = []
            do { saved = try VisualRecipePreset.load(app.workbench.libraryID) }
            catch { message = error.localizedDescription }
            presented = true
        } label: {
            Image(systemName: "bookmark").frame(width: 24, height: 24)
        }
        .buttonStyle(.borderless)
        .disabled(recipe.isSearching || app.workbench.libraryID.isEmpty)
        .help(SemanticText.label("presets"))
        .accessibilityLabel(SemanticText.label("presets"))
        .popover(isPresented: $presented) {
            VStack(alignment: .leading, spacing: 10) {
                Text(SemanticText.label("presets")).font(.headline)
                if recipe.hasActiveTerms {
                    HStack {
                        TextField(SemanticText.label("nameRecipe"), text: $name)
                        Button(SemanticText.label("save")) {
                            change(VisualRecipePreset(name: name, app: app), remove: false)
                        }
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                if let message { Text(message).foregroundStyle(.secondary) }
                if saved.isEmpty {
                    Text(SemanticText.label("empty")).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(saved) { preset in
                                HStack {
                                    Button {
                                        if preset.restore(in: app) { presented = false }
                                        else { message = SemanticText.label("invalid") }
                                    } label: {
                                        Text(preset.name).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .buttonStyle(.borderless)
                                    Button { removing = preset } label: {
                                        Image(systemName: "trash").frame(width: 24, height: 24)
                                    }
                                    .accessibilityLabel(SemanticText.label("delete"))
                                    .buttonStyle(.borderless)
                                }
                            }
                        }
                    }.frame(height: min(218, CGFloat(saved.count) * 32))
                }
            }
            .padding(14).frame(width: 308)
            .alert(SemanticText.label("confirm"), isPresented: Binding(
                get: { removing != nil }, set: { if !$0 { removing = nil } }
            ), presenting: removing) { item in
                Button(WorkText.t("cancel"), role: .cancel) {}
                Button(SemanticText.label("delete"), role: .destructive) { change(item, remove: true) }
            }
        }
        .troveOnChange(of: app.workbench.libraryID) { _, _ in presented = false }
    }

    private func change(_ item: VisualRecipePreset, remove: Bool) {
        guard item.libraryID == app.workbench.libraryID else { return }
        do {
            saved = try item.store(remove: remove)
            message = nil
            name = ""
        } catch { message = error.localizedDescription }
    }
}
