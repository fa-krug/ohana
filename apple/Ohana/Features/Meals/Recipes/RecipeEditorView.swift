import SwiftUI

/// Creating or editing a recipe (web: recipe-editor.tsx): name, description, servings and times,
/// the list, ingredients from the shared list (or new ones) with quantities and units, steps by
/// hand and with the machine (program, settings, the step's share of the ingredients), tags.
/// With changes it can't be swiped away, and Cancel asks before discarding them.
struct RecipeEditorSheet: View {
    enum Mode {
        case create(RecipeListType)
        case edit(RecipeResolved)
    }

    let mode: Mode
    var onSaved: ((String) -> Void)?

    @Environment(FamilyContext.self) private var family
    @Environment(\.dismiss) private var dismiss
    @State private var state: LoadState<Loaded> = .idle

    struct Loaded {
        let model: RecipeEditorModel
        let catalog: RecipeCatalog
        var tags: [RecipeTag]
    }

    var body: some View {
        NavigationStack {
            LoadStateView(state: state, retry: load) { loaded in
                RecipeEditorForm(model: loaded.model, catalog: loaded.catalog, tags: loaded.tags, onSaved: { id in
                    onSaved?(id)
                    dismiss()
                })
            }
            .toolbar {
                if state.value == nil {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", role: .cancel) { dismiss() }
                    }
                }
            }
        }
        .task { await load() }
        .errorBanner()
        .recipeSheetFrame(minWidth: 620, minHeight: 680)
    }

    private func load() async {
        await LoadState.run($state) {
            // Side by side: the catalog (every ingredient) and the tags are separate requests.
            let api = family.api
            async let catalog = RecipeCatalogCache.load(api)
            async let tags = RecipeTagsView.request(api).fetchOrSaved()
            let (c, t) = try await (catalog, tags)
            let model: RecipeEditorModel
            switch mode {
            case let .create(list):
                model = RecipeEditorModel(listType: list)
            case let .edit(recipe):
                // Names of ingredients new since the catalog was cached come with the recipe.
                model = RecipeEditorModel(recipe.detail, catalog: c.ingredients + Array(recipe.ingredientsByID.values))
            }
            return Loaded(model: model, catalog: c, tags: t.tags)
        }
    }
}

private struct RecipeEditorForm: View {
    @Bindable var model: RecipeEditorModel
    let catalog: RecipeCatalog
    @State var tags: [RecipeTag]
    let onSaved: (String) -> Void

    @Environment(FamilyContext.self) private var family
    @State private var saving = false
    @State private var newTag = RecipeNewTag()

    /// A tag typed but not added counts too.
    private var hasChanges: Bool { model.hasChanges || newTag.isValid }

    var body: some View {
        Form {
            Section {
                TextField("Recipe name", text: $model.title, prompt: Text("What’s it called?"))
                    .font(.headline)
                TextField("Description", text: $model.description, axis: .vertical)
                    .lineLimit(2...6)
                if model.isNew {
                    Picker("List", selection: $model.listType) {
                        ForEach(RecipeListType.allCases) { Text($0.title).tag($0) }
                    }
                }
            } footer: {
                // Not before the form is touched: a new recipe starts without a name.
                if let problem = model.titleProblem, hasChanges {
                    Text(problem).foregroundStyle(.red)
                }
            }
            Section {
                Stepper(value: $model.servings, in: 1...100) {
                    LabeledContent("Servings", value: "\(model.servings)")
                }
                RecipeMinutesField(title: "Prep (min)", value: $model.prepMinutes)
                RecipeMinutesField(title: "Cooking (min)", value: $model.cookMinutes)
            }

            ingredientsSection
            stepsSection(.manual)
            if model.steps(.machine).isEmpty {
                Section {
                    Button {
                        withAnimation(Motion.change) { model.addStep(.machine) }
                    } label: {
                        Label("Add Machine Steps", systemImage: "gearshape.2")
                    }
                } footer: {
                    Text("Steps for a kitchen machine, with its programs and settings.")
                }
            } else {
                stepsSection(.machine)
            }
            tagsSection
        }
        .formStyle(.grouped)
        .readableWidth()
        .navigationTitle(model.isNew ? LocalizedStringKey("New Recipe") : LocalizedStringKey("Edit Recipe"))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                CancelButton(hasChanges: hasChanges)
            }
            ToolbarItem(placement: .confirmationAction) {
                if saving {
                    ProgressView()
                } else {
                    Button("Save", role: .confirm) { save() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!model.problems.isEmpty)
                }
            }
        }
        .discardGuard(hasChanges: hasChanges || saving)
    }

    // MARK: Ingredients

    private var ingredientsSection: some View {
        Section {
            ForEach($model.ingredients) { $row in
                RecipeIngredientRowEditor(row: $row, catalog: catalog,
                                          overAllocated: model.overAllocatedRows.contains(row.id)) {
                    withAnimation(Motion.change) { model.removeIngredient(row.id) }
                }
            }
            .onDelete { model.removeIngredients(at: $0) }
            Button {
                withAnimation(Motion.change) { model.addIngredient(defaultUnit: catalog.units.first?.id ?? 1) }
            } label: {
                Label("Add ingredient", systemImage: "plus.circle.fill")
            }
        } header: {
            Text("Ingredients")
        } footer: {
            let problems = model.ingredientProblems
            if !problems.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(problems, id: \.self) { Text($0) }
                }
                .foregroundStyle(.red)
            }
        }
    }

    // MARK: Steps

    private func stepsSection(_ method: RecipeCookMethod) -> some View {
        Section {
            let rows = model.steps(method)
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, step in
                if let binding = binding(for: step.id) {
                    RecipeStepEditor(step: binding, number: index + 1, model: model, catalog: catalog,
                                     canMoveUp: model.canMoveStep(step.id, by: -1),
                                     canMoveDown: model.canMoveStep(step.id, by: 1),
                                     move: { delta in
                                         withAnimation(Motion.change) { model.moveStep(step.id, by: delta) }
                                     },
                                     remove: { withAnimation(Motion.change) { model.removeStep(step.id) } })
                }
            }
            Button {
                withAnimation(Motion.change) { model.addStep(method) }
            } label: {
                Label("Add step", systemImage: "plus.circle.fill")
            }
        } header: {
            Text(method == .manual ? LocalizedStringKey("Manual steps") : LocalizedStringKey("Machine steps"))
        }
    }

    private func binding(for id: UUID) -> Binding<RecipeEditorModel.StepRow>? {
        guard model.steps.contains(where: { $0.id == id }) else { return nil }
        return Binding(
            get: { model.steps.first { $0.id == id } ?? RecipeEditorModel.StepRow(method: .manual) },
            set: { value in
                if let i = model.steps.firstIndex(where: { $0.id == id }) { model.steps[i] = value }
            })
    }

    // MARK: Tags

    private var tagsSection: some View {
        Section {
            RecipeTagPicker(tags: tags, selection: $model.tagIDs)
                .padding(.vertical, 4)
            DisclosureGroup("New tag") {
                RecipeNewTagFields(tag: $newTag)
                Text(RecipeNewTag.oneNameHint)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("Add") { createTag() }
                    .disabled(!newTag.isValid)
            }
        } header: {
            Text("Tags")
        }
    }

    private func createTag() {
        let input = newTag
        let body = input.body
        if tags.contains(where: { $0.category == input.category.rawValue && $0.nameEn.lowercased() == body.nameEn.lowercased() }) {
            ErrorBanner.shared.show(String(localized: "A tag with that name already exists in this category."))
            return
        }
        perform {
            let created: RecipeIDResponse = try await family.api.send(.post, "/meals/tags", body: body)
            tags.append(RecipeTag(id: created.id, category: input.category.rawValue,
                                  nameEn: body.nameEn, nameDe: body.nameDe))
            model.tagIDs.insert(created.id)
            newTag = RecipeNewTag(category: input.category)
            family.didChange(.recipes)
        }
    }

    // MARK: Saving

    private func save() {
        saving = true
        let payload = model.payload
        let recipeID = model.recipeID
        perform {
            defer { saving = false }
            let id: String
            if let recipeID {
                let res: RecipeIDResponse = try await family.api.send(.patch, "/meals/recipes/\(recipeID)", body: payload)
                id = res.id
            } else {
                let res: RecipeIDResponse = try await family.api.send(.post, "/meals/recipes", body: payload)
                id = res.id
            }
            if payload.ingredients.contains(where: { $0.ingredientId == nil }) {
                // New ingredients joined the shared list.
                _ = try? await RecipeCatalogCache.load(family.api, refresh: true)
            }
            family.didChange(.recipes, .meals, .mealPlan)
            onSaved(id)
        }
    }
}

/// A whole number of minutes, or nothing.
private struct RecipeMinutesField: View {
    let title: LocalizedStringKey
    @Binding var value: Int?

    var body: some View {
        LabeledContent(title) {
            TextField(title, value: $value, format: .number, prompt: Text("—"))
                .multilineTextAlignment(.trailing)
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
                .frame(maxWidth: 120)
                .labelsHidden()
        }
    }
}

/// A menu to pick from inside a form row. iOS takes a tap anywhere in a row as one on its picker, so
/// there it's a borderless menu, which only opens when it's tapped itself.
private struct RecipeRowPicker<Value: Hashable, Options: View>: View {
    let title: LocalizedStringKey
    /// What's picked, in words.
    let value: String
    @Binding var selection: Value
    @ViewBuilder let options: Options

    var body: some View {
        #if os(iOS)
        Menu {
            Picker(title, selection: $selection) { options }
                .pickerStyle(.inline)
                .labelsHidden()
        } label: {
            HStack(spacing: 4) {
                Text(value)
                Image(systemName: "chevron.up.chevron.down").imageScale(.small)
            }
            .padding(.vertical, 8)
            .contentShape(.rect)
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(value))
        #else
        Picker(title, selection: $selection) { options }
            .labelsHidden()
        #endif
    }
}

@MainActor private extension RecipeCatalog {
    /// A unit as the editor shows it: its abbreviation, else its name.
    func unitText(_ id: Int) -> String { units.first { $0.id == id }.map(unitText) ?? "" }

    func unitText(_ unit: RecipeUnit) -> String {
        unit.abbreviation.isEmpty ? RecipeLocale.pick(en: unit.nameEn, de: unit.nameDe) : unit.abbreviation
    }

    /// "200 g"
    func amountText(_ amount: Decimal, unit id: Int) -> String {
        "\(RecipeQuantity.input(amount)) \(unitText(id))".trimmingCharacters(in: .whitespaces)
    }
}

/// One ingredient: the name with suggestions from the shared list, quantity and unit.
private struct RecipeIngredientRowEditor: View {
    @Binding var row: RecipeEditorModel.IngredientRow
    let catalog: RecipeCatalog
    let overAllocated: Bool
    let remove: () -> Void
    @FocusState private var nameFocused: Bool

    private var suggestions: [RecipeCatalogIngredient] {
        let query = row.name.trimmingCharacters(in: .whitespaces)
        guard nameFocused, !query.isEmpty else { return [] }
        if let id = row.ingredientID, catalog.ingredients.first(where: { $0.id == id })?.name == query { return [] }
        return catalog.ingredients
            .filter { $0.name.localizedStandardContains(query) }
            .sorted { a, b in
                let ap = a.name.lowercased().hasPrefix(query.lowercased()), bp = b.name.lowercased().hasPrefix(query.lowercased())
                if ap != bp { return ap }
                return a.name.localizedCompare(b.name) == .orderedAscending
            }
            .prefix(6)
            .map { $0 }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: row.ingredientID == nil ? "plus.circle" : "checkmark.circle.fill")
                    .foregroundStyle(row.ingredientID == nil ? Color.secondary : ModuleTint.meals)
                    .help(row.ingredientID == nil ? LocalizedStringKey("A new ingredient") : LocalizedStringKey("From the ingredient list"))
                TextField("Ingredient", text: Binding(get: { row.name }, set: { value in
                    row.name = value
                    row.ingredientID = catalog.ingredients.first { $0.name.caseInsensitiveCompare(value) == .orderedSame }?.id
                }), prompt: Text("Search ingredient…"))
                .focused($nameFocused)
                #if os(iOS)
                .textInputAutocapitalization(.sentences)
                #endif
                TextField("Qty", text: $row.quantity)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 64)
                    #if os(iOS)
                    .keyboardType(.decimalPad)
                    #endif
                    .foregroundStyle(overAllocated ? .red : .primary)
                RecipeRowPicker(title: "Unit", value: catalog.unitText(row.unitID), selection: $row.unitID) {
                    ForEach(catalog.units) { unit in
                        Text(catalog.unitText(unit)).tag(unit.id)
                    }
                }
                .fixedSize()
                #if os(macOS)
                Button(role: .destructive, action: remove) { Image(systemName: "minus.circle").iconHitTarget() }
                    .buttonStyle(.borderless)
                    .help("Remove")
                    .accessibilityLabel("Remove")
                #endif
            }
            if !suggestions.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(suggestions) { item in
                            Button(item.name) {
                                row.ingredientID = item.id
                                row.name = item.name
                                nameFocused = false
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
        .contentShape(.rect)
        .onTapGesture { nameFocused = true }
    }
}

/// One step: for the machine its program and settings, the instruction, and which part of
/// the recipe's ingredients goes in: offered while the instruction is typed, until the steps
/// have used them up, all that's left or a part of it.
private struct RecipeStepEditor: View {
    @Binding var step: RecipeEditorModel.StepRow
    let number: Int
    let model: RecipeEditorModel
    let catalog: RecipeCatalog
    let canMoveUp: Bool
    let canMoveDown: Bool
    let move: (Int) -> Void
    let remove: () -> Void
    @FocusState private var instructionFocused: Bool
    /// Where the instruction was typed last (nil: at its end).
    @State private var caret: Int?
    /// The ingredient whose amount is being asked for, and what's typed.
    @State private var asking: RecipeEditorModel.Available?
    @State private var amount = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Step \(number)").font(.subheadline.weight(.semibold))
                Spacer()
                Menu {
                    Button("Move up", systemImage: "arrow.up") { move(-1) }.disabled(!canMoveUp)
                    Button("Move down", systemImage: "arrow.down") { move(1) }.disabled(!canMoveDown)
                    Divider()
                    Button("Remove", systemImage: "trash", role: .destructive, action: remove)
                } label: {
                    Label("More", systemImage: "ellipsis").labelStyle(.iconOnly).iconHitTarget()
                }
                .menuStyle(.button)
                .buttonStyle(.borderless)
                .menuIndicator(.hidden)
                .fixedSize()
            }
            if step.method == .machine { programEditor }
            TextField("Instruction", text: instruction, prompt: Text("What to do in this step…"), axis: .vertical)
                .lineLimit(2...8)
                .focused($instructionFocused)
            if instructionFocused { suggestions }
            sharesEditor
        }
        .padding(.vertical, 4)
        .contentShape(.rect)
        .onTapGesture { instructionFocused = true }
        .alert(Text("How much \(asking?.name ?? "")?"),
               isPresented: Binding { asking != nil } set: { if !$0 { asking = nil } }, presenting: asking) { item in
            TextField("Qty", text: $amount)
                #if os(iOS)
                .keyboardType(.decimalPad)
                #endif
            Button("Add") { take(item, RecipeQuantity.parse(amount)) }
                .disabled(!isValid(amount, of: item))
            Button("Cancel", role: .cancel) {}
        } message: { item in
            if let left = item.left { Text("\(catalog.amountText(left, unit: item.unitID)) left") }
        }
    }

    // MARK: The recipe's ingredients as completions

    private var instruction: Binding<String> {
        Binding {
            step.instruction
        } set: { text in
            guard text != step.instruction else { return }
            caret = RecipeStepCompletion.caret(from: step.instruction, to: text)
            step.instruction = text
        }
    }

    @ViewBuilder private var suggestions: some View {
        let items = model.suggestions(for: step, caret: caret ?? step.instruction.count)
        if !items.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(items) { suggestion($0) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    @ViewBuilder private func suggestion(_ item: RecipeEditorModel.Available) -> some View {
        if let left = item.left {
            let half = RecipeQuantity.rounded(left / 2)
            Menu {
                Section("\(catalog.amountText(left, unit: item.unitID)) left") {
                    Button("All (\(catalog.amountText(left, unit: item.unitID)))") { take(item, left) }
                    if half > 0, half < left {
                        Button("Half (\(catalog.amountText(half, unit: item.unitID)))") { take(item, half) }
                    }
                    Button("Specific Amount") {
                        amount = ""
                        asking = item
                    }
                }
            } label: {
                Text(item.name)
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .fixedSize()
        } else {
            Button(item.name) { take(item, nil) }
        }
    }

    private func isValid(_ text: String, of item: RecipeEditorModel.Available) -> Bool {
        guard let value = RecipeQuantity.parse(text), value > 0 else { return false }
        return item.left.map { value <= $0 } ?? true
    }

    private func take(_ item: RecipeEditorModel.Available, _ amount: Decimal?) {
        let completed = RecipeStepCompletion.completing(
            step.instruction, caret: caret ?? step.instruction.count, with: item.name)
        step.instruction = completed.text
        caret = completed.caret
        withAnimation(Motion.change) { model.take(item.id, amount: amount, in: step.id) }
        instructionFocused = true
    }

    @ViewBuilder private var programEditor: some View {
        LabeledContent("Program") {
            RecipeRowPicker(title: "Program",
                            value: RecipeProgram.title(of: step.programType) ?? String(localized: "Free text"),
                            selection: $step.programType) {
                Text("Free text").tag("")
                ForEach(RecipeProgram.allCases) { Text($0.title).tag($0.rawValue) }
            }
        }
        if let program = step.program {
            if program.uses(.temperature) { RecipeIntField(title: "Temperature (°C)", value: $step.temperature) }
            if program.uses(.durationSeconds) { RecipeIntField(title: "Duration (s)", value: $step.durationSeconds) }
            if program.uses(.speed) { RecipeIntField(title: "Speed", value: $step.speed) }
            if program.uses(.weightGrams) { RecipeIntField(title: "Weight (g)", value: $step.weightGrams) }
            if program.uses(.direction) {
                LabeledContent("Direction") {
                    RecipeRowPicker(title: "Direction", value: directionText, selection: $step.direction) {
                        Text("—").tag("")
                        Text("Left").tag("LEFT")
                        Text("Right").tag("RIGHT")
                    }
                }
            }
            if program.uses(.turbo) { Toggle("Turbo", isOn: $step.turbo) }
            if let error = step.programErrors.first {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
    }

    private var directionText: String {
        switch step.direction {
        case "LEFT": String(localized: "Left")
        case "RIGHT": String(localized: "Right")
        default: "—"
        }
    }

    @ViewBuilder private var sharesEditor: some View {
        ForEach($step.shares) { $share in
            HStack(spacing: 8) {
                Image(systemName: "arrow.turn.down.right").foregroundStyle(.secondary)
                let row = model.ingredients.first { $0.id == share.ingredientRowID }
                Text(row.map(name(of:)) ?? "")
                    .frame(maxWidth: .infinity, alignment: .leading)
                TextField("Qty", text: $share.quantity)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 64)
                    #if os(iOS)
                    .keyboardType(.decimalPad)
                    #endif
                Text(row.map { catalog.unitText($0.unitID) } ?? "")
                    .foregroundStyle(.secondary)
                Button {
                    withAnimation(Motion.change) { step.shares.removeAll { $0.id == share.id } }
                } label: {
                    Image(systemName: "minus.circle").iconHitTarget()
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove")
            }
        }
    }

    private func name(of row: RecipeEditorModel.IngredientRow) -> String {
        if !row.name.isEmpty { return row.name }
        if let id = row.ingredientID, let item = catalog.ingredients.first(where: { $0.id == id }) { return item.name }
        return String(localized: "Unnamed ingredient")
    }
}

/// A whole-number setting, or nothing.
private struct RecipeIntField: View {
    let title: LocalizedStringKey
    @Binding var value: Int?

    var body: some View {
        LabeledContent(title) {
            TextField(title, value: $value, format: .number, prompt: Text("—"))
                .multilineTextAlignment(.trailing)
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
                .frame(maxWidth: 100)
                .labelsHidden()
        }
    }
}

/// A tag being created or renamed: its category and its names. One name is enough; the server
/// wants both, so the other language gets the same.
struct RecipeNewTag: Equatable {
    var category: RecipeTagCategory = .cuisine
    var nameEn = ""
    var nameDe = ""

    static let oneNameHint: LocalizedStringKey = "One name is enough: it’s used for both languages."

    var isValid: Bool { !body.nameEn.isEmpty }

    var body: RecipeTagInput {
        let en = nameEn.trimmingCharacters(in: .whitespaces), de = nameDe.trimmingCharacters(in: .whitespaces)
        return RecipeTagInput(category: category.rawValue, nameEn: en.isEmpty ? de : en, nameDe: de.isEmpty ? en : de)
    }
}

struct RecipeNewTagFields: View {
    @Binding var tag: RecipeNewTag
    var showsCategory = true

    var body: some View {
        if showsCategory {
            Picker("Category", selection: $tag.category) {
                ForEach(RecipeTagCategory.allCases) { Text($0.title).tag($0) }
            }
        }
        TextField("Name (English)", text: $tag.nameEn)
        TextField("Name (German)", text: $tag.nameDe)
    }
}
