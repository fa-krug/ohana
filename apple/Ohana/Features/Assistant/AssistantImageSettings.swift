import SwiftUI

/// The model that makes images as the settings' form has it: the assistant's provider or one
/// of its own with a key of its own.
struct AssistantImageModel: Equatable {
    /// "" = the assistant's provider.
    var baseUrl = ""
    /// Typed; "" keeps the saved one.
    var apiKey = ""
    /// "" = no images.
    var model = ""

    init() {}

    init(_ settings: AssistantSettings) {
        baseUrl = settings.imageBaseUrl ?? ""
        model = settings.imageModel ?? ""
    }

    /// What saving sends. An older server has no provider of its own for images: only the model.
    func fill(_ patch: inout AssistantSettingsPatch, for settings: AssistantSettings) {
        patch.imageModel = model.trimmingCharacters(in: .whitespaces)
        guard settings.imageBaseUrl != nil else { return }
        let url = baseUrl.trimmingCharacters(in: .whitespaces)
        patch.imageBaseUrl = url
        if !url.isEmpty, !apiKey.isEmpty { patch.imageKey = apiKey }
    }

    /// The models that make pictures by their name; all of them when none says so.
    nonisolated static func imageModels(in models: [String]) -> [String] {
        let words = ["image", "imagen", "dall-e", "flux", "diffusion", "sdxl"]
        let found = models.filter { model in words.contains { model.localizedCaseInsensitiveContains($0) } }
        return found.isEmpty ? models : found
    }
}

/// Settings → Assistant → Images: the provider (the assistant's unless another is picked), its
/// key, and the model.
struct AssistantImageSection: View {
    let settings: AssistantSettings
    @Binding var images: AssistantImageModel
    /// The assistant's endpoint as typed, whose models are listed without a provider of its own.
    let assistantUrl: String
    let assistantKey: String

    /// "Other" picked: the URL is typed.
    @State private var isCustom = false

    /// The presets that make pictures through an API Ohana's server speaks.
    private static let presets = ["OpenAI", "OpenRouter", "Gemini"]

    private var canHaveProvider: Bool { settings.imageBaseUrl != nil }

    /// The provider picked: "" the assistant's, a preset, or "other".
    private var provider: Binding<String> {
        Binding {
            if isCustom { return AssistantProviders.other }
            let name = AssistantProviders.provider(for: images.baseUrl)
            return name.isEmpty || Self.presets.contains(name) ? name : AssistantProviders.other
        } set: { name in
            guard name != provider.wrappedValue else { return }
            isCustom = name == AssistantProviders.other
            // Another provider has other models, and the key typed isn't its.
            images = AssistantImageModel()
            images.baseUrl = AssistantProviders.url(of: name) ?? ""
        }
    }

    var body: some View {
        Section {
            if canHaveProvider {
                Picker("Provider", selection: provider) {
                    Text("Same as the assistant").tag("")
                    ForEach(Self.presets, id: \.self) { Text(verbatim: $0).tag($0) }
                    Text("Other (OpenAI-compatible)").tag(AssistantProviders.other)
                }
                if provider.wrappedValue == AssistantProviders.other { urlField }
                if !provider.wrappedValue.isEmpty { keyField }
            }
            AssistantModelRow(model: $images.model,
                              url: images.baseUrl.isEmpty ? assistantUrl : images.baseUrl,
                              key: images.baseUrl.isEmpty ? assistantKey : images.apiKey,
                              images: true)
        } header: {
            Text("Images")
        } footer: {
            Text("Creates images with AI, such as photos of your recipes. Without a model there are none.")
        }
        .onChange(of: settings) { isCustom = false }
    }

    private var urlField: some View {
        TextField("API URL", text: $images.baseUrl, prompt: Text(verbatim: "https://api.openai.com/v1"))
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            .keyboardType(.URL)
            #endif
    }

    private var keyField: some View {
        // The saved key belongs to the saved URL.
        let isSaved = settings.hasImageKey == true && images.baseUrl == settings.imageBaseUrl
        return SecureField("API key", text: $images.apiKey,
                           prompt: Text(verbatim: isSaved ? "••••••••\(settings.imageKeyHint ?? "")" : "sk-…"))
    }
}
