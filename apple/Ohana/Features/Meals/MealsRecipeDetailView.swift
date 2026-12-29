import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// A recipe's page (web: meals/recipes/[id]): photo, times, tags, the ingredients scaled to the
/// servings chosen here, the steps by hand and with the machine, and the actions: cook, edit,
/// share (text or PDF), move between the lists, photo (upload, AI, remove), delete. Pushed from
/// the recipes, from the meal plan (at the plan's servings) and by `AppRoute.recipe`.
struct MealsRecipeDetailView: View {
    let recipeID: String

    init(recipeID: String, initialServings: Int? = nil) {
        self.recipeID = recipeID
        _servings = State(initialValue: initialServings)
    }

    @Environment(FamilyContext.self) private var family
    @Environment(\.dismiss) private var dismiss
    @Environment(\.undoManager) private var undoManager
    @State private var state: LoadState<RecipeResolved> = .idle
    @State private var ai = MealsAIStatus.none
    @State private var servings: Int?
    @State private var editing = false
    @State private var sharing = false
    @State private var cooking: MealsRecipeRef?
    @State private var confirmDelete = false
    @ScaledMetric(relativeTo: .caption) private var stepBadge: CGFloat = 26
    @State private var photoItem: PhotosPickerItem?
    @State private var pickingPhoto = false
    @State private var importingPhoto = false
    @State private var photoBusy = false
    /// The cook view opens out of "Let’s cook!".
    @Namespace private var cookZoom

    var body: some View {
        LoadStateView(state: state, retry: load, keepsContent: true) { recipe in
            content(recipe)
        }
        .ohanaBackground(ModuleTint.meals)
        .navigationTitle(state.value?.detail.title ?? String(localized: "Recipe"))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: family.revision(.recipes)) { await load() }
        .task { ai = (try? await family.api.get("/meals/status", as: MealsAIStatus.self)) ?? ai }
        .toolbar { if let recipe = state.value { toolbar(recipe) } }
        .sheet(isPresented: $editing) {
            if let recipe = state.value {
                RecipeEditorSheet(mode: .edit(recipe))
            }
        }
        .sheet(isPresented: $sharing) {
            if let recipe = state.value {
                RecipeExportSheet(recipe: recipe, portions: servings ?? recipe.detail.defaultServings)
            }
        }
        .cookPresentation($cooking, from: cookZoom)
        #if os(iOS)
        .photosPicker(isPresented: $pickingPhoto, selection: $photoItem, matching: .images)
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            photoItem = nil
            Task {
                guard let data = try? await item.loadTransferable(type: Data.self) else { return }
                await upload(data)
            }
        }
        #endif
        .fileImporter(isPresented: $importingPhoto, allowedContentTypes: [.image]) { result in
            guard case let .success(url) = result else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else { return }
            Task { await upload(data) }
        }
        .alert("Delete recipe?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) {
                if let recipe = state.value?.detail {
                    withAnimation(Motion.change) {
                        MealsPendingDeletes.shared.schedule(recipe.id, kind: .recipe, title: recipe.title,
                                                            family: family, undoManager: undoManager)
                    }
                    dismiss()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Delete this recipe? You’ll have a few seconds to undo.")
        }
    }

    private func load() async {
        await LoadState.run($state, Self.request(family.api, recipeID: recipeID), RecipeResolved.init)
    }

    /// A recipe's GET, for its page and the cook view (the prefetch asks the same): one copy, so
    /// a recipe opened once cooks offline too.
    static func request(_ api: FamilyAPI, recipeID: String) -> CachedGet<RecipeDetailResponse> {
        api.cached("/meals/recipes/\(recipeID)")
    }

    // MARK: Page

    private func content(_ recipe: RecipeResolved) -> some View {
        let detail = recipe.detail
        let portions = servings ?? detail.defaultServings
        return ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                hero(detail)
                VStack(alignment: .leading, spacing: 10) {
                    Text(detail.title)
                        .font(.largeTitle.bold())
                        .fixedSize(horizontal: false, vertical: true)
                    RecipeMetaRow(prep: detail.prepTimeMinutes, cook: detail.cookTimeMinutes, servings: detail.defaultServings)
                    if !detail.description.isEmpty {
                        Text(detail.description)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !detail.tags.isEmpty {
                        RecipeFlowLayout(spacing: 6) {
                            ForEach(detail.tags) { RecipeTagChip(tag: $0) }
                        }
                    }
                }
                actions(recipe)
                servingsCard(detail, portions: portions)
                if !detail.ingredients.isEmpty {
                    CardSection("Ingredients", systemImage: "carrot", tint: ModuleTint.meals) {
                        ForEach(recipe.lines(servings: portions)) { line in
                            RecipeIngredientLineView(line: line)
                        }
                    }
                }
                stepsSection(recipe, .manual, portions: portions)
                stepsSection(recipe, .machine, portions: portions)
            }
            .frame(maxWidth: 820)
            .frame(maxWidth: .infinity)
            .padding(.horizontal)
            .padding(.bottom, 32)
        }
    }

    private func hero(_ detail: RecipeDetail) -> some View {
        ZStack(alignment: .bottomTrailing) {
            RemoteImage(path: detail.imagePath) { RecipePhotoPlaceholder() }
                .frame(height: 280)
                .frame(maxWidth: .infinity)
                .clipShape(.rect(cornerRadius: 28))
                .backgroundExtensionEffect()
                .accessibilityHidden(true)
            if photoBusy {
                ProgressView()
                    .padding(10)
                    .glassEffect(.regular, in: .circle)
                    .padding(12)
            }
        }
        .padding(.top, 8)
    }

    private func actions(_ recipe: RecipeResolved) -> some View {
        HStack(spacing: 10) {
            Button {
                cooking = MealsRecipeRef(recipeID: recipeID, servings: servings)
            } label: {
                Label("Let’s cook!", systemImage: "frying.pan")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(recipe.detail.manualSteps.isEmpty && recipe.detail.machineSteps.isEmpty)
            // Under half its height (the button's own capsule shows): a larger radius isn't capped, and
            // its ends met in a point.
            .zoomSource(id: recipeID, in: cookZoom, cornerRadius: 20)
            Button {
                sharing = true
            } label: {
                Label("Share", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .help("Share as text or PDF")
        }
        .tint(ModuleTint.meals)
    }

    private func servingsCard(_ detail: RecipeDetail, portions: Int) -> some View {
        HStack {
            Label("Servings", systemImage: "person.2")
                .font(.headline)
            Spacer()
            if portions != detail.defaultServings {
                Button("Reset") { withAnimation(Motion.change) { servings = nil } }
                    .buttonStyle(.borderless)
                    .font(.callout)
            }
            Stepper(value: Binding(get: { portions }, set: { servings = $0 }), in: 1...50) {
                Text(verbatim: "\(portions)")
                    .font(.title3.monospacedDigit().weight(.semibold))
                    .contentTransition(.numericText())
            }
            .fixedSize()
        }
        .contentCard(cornerRadius: 22, padding: 14)
        .animation(Motion.change, value: portions)
    }

    @ViewBuilder
    private func stepsSection(_ recipe: RecipeResolved, _ method: RecipeCookMethod, portions: Int) -> some View {
        let steps = recipe.steps(method)
        if !steps.isEmpty {
            CardSection(method == .manual ? LocalizedStringKey("By Hand") : LocalizedStringKey("Machine"),
                         systemImage: method == .manual ? "hand.raised" : "gearshape.2", tint: ModuleTint.meals) {
                ForEach(Array(steps.enumerated()), id: \.element.id) { index, step in
                    HStack(alignment: .top, spacing: 12) {
                        Text(verbatim: "\(index + 1)")
                            .font(.caption.bold())
                            .foregroundStyle(.white)
                            .frame(width: stepBadge, height: stepBadge)
                            .background(method == .manual ? ModuleTint.mealsFill : Color(rgb: 0x6B6B70), in: .circle)
                            .accessibilityLabel("Step \(index + 1)")
                        VStack(alignment: .leading, spacing: 6) {
                            if let program = RecipeProgram.title(of: step.programType) {
                                Text(program).font(.subheadline.weight(.semibold)).foregroundStyle(ModuleTint.meals)
                            }
                            if !step.instruction.isEmpty {
                                Text(step.instruction).fixedSize(horizontal: false, vertical: true)
                            }
                            RecipeStepParams(step: step)
                            let lines = recipe.lines(of: step, servings: portions)
                            if !lines.isEmpty {
                                VStack(alignment: .leading, spacing: 2) {
                                    ForEach(lines) { RecipeIngredientLineView(line: $0, compact: true) }
                                }
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .accessibilityElement(children: .combine)
                    if index < steps.count - 1 { Divider() }
                }
            }
        }
    }

    // MARK: Toolbar and actions

    @ToolbarContentBuilder
    private func toolbar(_ recipe: RecipeResolved) -> some ToolbarContent {
        // Changes wait for the server's latest recipe, not the copy on the device.
        if family.canEdit, !state.isSaved {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    editing = true
                } label: {
                    Label("Edit", systemImage: "pencil")
                }
                // ⌘E is the system's "Use Selection for Find".
                .keyboardShortcut("e", modifiers: [.command, .option])
                Menu {
                    Menu {
                        Button {
                            #if os(iOS)
                            pickingPhoto = true
                            #else
                            importingPhoto = true
                            #endif
                        } label: {
                            Label("Upload Photo", systemImage: "photo.badge.plus")
                        }
                        #if os(iOS)
                        Button {
                            importingPhoto = true
                        } label: {
                            Label("Choose File", systemImage: "folder")
                        }
                        #endif
                        if ai.photos {
                            Button {
                                generatePhoto()
                            } label: {
                                Label("Generate with AI", systemImage: "sparkles")
                            }
                        }
                        if recipe.detail.imagePath != nil {
                            Button(role: .destructive) {
                                removePhoto()
                            } label: {
                                Label("Remove Photo", systemImage: "photo.badge.minus")
                            }
                        }
                    } label: {
                        Label("Photo", systemImage: "photo")
                    }
                    .disabled(photoBusy)
                    Section {
                        Button {
                            move(recipe.detail)
                        } label: {
                            if recipe.detail.list == .known {
                                Label("Move to Want to try", systemImage: "arrow.right.arrow.left")
                            } else {
                                Label("Move to Favourites", systemImage: "arrow.right.arrow.left")
                            }
                        }
                        Button(role: .destructive) {
                            confirmDelete = true
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                } label: {
                    Label("More", systemImage: "ellipsis")
                }
            }
        }
    }

    private func move(_ recipe: RecipeDetail) {
        perform {
            let _: RecipeMoveResponse = try await family.api.send(.post, "/meals/recipes/\(recipe.id)/move")
            family.didChange(.recipes, .meals)
        }
    }

    private func upload(_ data: Data) async {
        photoBusy = true
        defer { photoBusy = false }
        do {
            try await family.api.uploadRecipePhoto(recipeID, data: data)
            family.didChange(.recipes, .meals)
        } catch {
            ErrorBanner.shared.show(error)
        }
    }

    private func generatePhoto() {
        photoBusy = true
        perform {
            defer { photoBusy = false }
            let client = family.api.client
            var req = client.request(.post, family.api.path("/meals/recipes/\(recipeID)/image/generate"))
            req.timeoutInterval = 180
            _ = try await client.data(for: req)
            family.didChange(.recipes, .meals)
        }
    }

    private func removePhoto() {
        perform {
            try await family.api.perform(.delete, "/meals/recipes/\(recipeID)/image")
            family.didChange(.recipes, .meals)
        }
    }
}

/// "400 g Tomato": quantity, unit, name.
struct RecipeIngredientLineView: View {
    let line: RecipeResolved.Line
    var compact = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(line.quantity)
                .fontWeight(.semibold)
                .monospacedDigit()
            if !line.unit.isEmpty {
                Text(line.unit).foregroundStyle(.secondary)
            }
            Text(line.name)
            Spacer(minLength: 0)
        }
        .font(compact ? .callout : .body)
        .foregroundStyle(compact ? .secondary : .primary)
    }
}
