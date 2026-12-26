import SwiftUI

/// POST /ai/models: what the provider offers.
nonisolated struct AssistantModelList: OffMainDecodable, Equatable {
    var models: [String]
    /// What the provider calls them, by id; nil from an older server.
    var names: [String: String]?
    /// Asked for images: the provider told which ones make them, these are only those.
    var imagesOnly: Bool?

    func name(of model: String) -> String? { names?[model] }

    /// The models to pick from: with nothing searched all of them (`images`: those that make
    /// pictures by their name, unless the provider told them apart), else those whose id or name
    /// has every word of `query`.
    func shown(_ query: String, images: Bool = false) -> [String] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        if words.isEmpty { return images && imagesOnly != true ? AssistantImageModel.imageModels(in: models) : models }
        return models.filter { model in
            let text = "\(model) \(name(of: model) ?? "")"
            let plain = Self.squeezed(text)
            return words.allSatisfy { word in
                if text.localizedStandardContains(word) { return true }
                // "gpt5" finds "gpt-5"; not for numbers alone ("5.6" would find "256k").
                let word = Self.squeezed(word)
                return word.contains(where: \.isLetter) && plain.contains(word)
            }
        }
    }

    /// Only the letters and digits, lowercase.
    private static func squeezed(_ text: String) -> String {
        String(text.lowercased().filter { $0.isLetter || $0.isNumber })
    }
}

/// The settings' row for a model: the one chosen; a tap searches the provider's models.
struct AssistantModelRow: View {
    @Environment(FamilyContext.self) private var family
    @Binding var model: String
    /// The provider's URL and key as typed ("" = the saved key).
    let url: String
    let key: String
    /// The model that makes images, which may be none.
    var images = false

    @State private var isPicking = false
    /// Kept while the provider stays the same, so the list opens at once the next time.
    @State private var list: LoadState<AssistantModelList> = .idle

    var body: some View {
        Button {
            isPicking = true
        } label: {
            LabeledContent("Model") {
                HStack(spacing: 6) {
                    title.lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(url.trimmingCharacters(in: .whitespaces).isEmpty)
        .onChange(of: url) { list = .idle }
        .onChange(of: key) { list = .idle }
        .sheet(isPresented: $isPicking) {
            AssistantModelPicker(model: $model, list: list, images: images, load: load)
        }
    }

    private var title: Text {
        if !model.isEmpty { return Text(verbatim: model) }
        return images ? Text("No images") : Text("Pick a model")
    }

    private func load() async {
        struct Body: Encodable {
            let baseUrl: String
            let apiKey: String?
            let images: Bool
        }
        let body = Body(baseUrl: url.trimmingCharacters(in: .whitespaces),
                        apiKey: key.isEmpty ? nil : key, images: images)
        await LoadState.run($list) {
            try await family.api.send(.post, "/ai/models", body: body, as: AssistantModelList.self)
        }
    }
}

/// The provider's models, searchable by id and name. What is typed can be used as it is: not
/// every provider lists its models, or all of them.
private struct AssistantModelPicker: View {
    @Binding var model: String
    let list: LoadState<AssistantModelList>
    let images: Bool
    let load: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var typed: String { query.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        NavigationStack {
            List {
                if images, typed.isEmpty { row(nil) }
                switch list {
                case .idle, .loading:
                    ProgressView().frame(maxWidth: .infinity)
                case let .failed(message):
                    Section {
                        Label {
                            Text(verbatim: message)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                                .accessibilityHidden(true)
                        }
                        Button("Try again") { Task { await load() } }
                    }
                case let .loaded(value), let .saved(value, _, _):
                    models(value)
                }
                if !typed.isEmpty, list.value?.models.contains(typed) != true {
                    Section {
                        Button("Use “\(typed)”") { pick(typed) }
                    } footer: {
                        Text("For a model that isn’t listed: its ID, exactly as the provider writes it.")
                    }
                }
            }
            .searchable(text: $query, prompt: Text("Search models"))
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .navigationTitle("Model")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    CancelButton(hasChanges: false)
                }
            }
            .task {
                if list.value == nil { await load() }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 520)
        #endif
    }

    @ViewBuilder
    private func models(_ value: AssistantModelList) -> some View {
        let shown = value.shown(typed, images: images)
        // The one chosen first, listed or not.
        if typed.isEmpty, !model.isEmpty {
            Section { row(model, name: value.name(of: model)) }
        }
        Section {
            ForEach(shown.filter { !typed.isEmpty || $0 != model }, id: \.self) { id in
                row(id, name: value.name(of: id))
            }
            if shown.isEmpty {
                Group {
                    typed.isEmpty ? Text("The API returned no models") : Text("No models found")
                }
                .foregroundStyle(.secondary)
            }
        }
    }

    /// A model by its name with the id below; nil: none.
    private func row(_ id: String?, name: String? = nil) -> some View {
        let isSelected = (id ?? "") == model
        return Button {
            pick(id ?? "")
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    if let id {
                        Text(verbatim: name ?? id)
                        if name != nil {
                            Text(verbatim: id).font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        Text("No images")
                    }
                }
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityHidden(true)
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func pick(_ id: String) {
        model = id
        dismiss()
    }
}
