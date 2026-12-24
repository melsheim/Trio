import CoreData
import LoopKitUI
import SwiftUI
import Swinject

extension Treatments {
    struct RootView: BaseView {
        enum FocusedField {
            case carbs
            case fat
            case protein
            case bolus
        }

        @FocusState private var focusedField: FocusedField?

        let resolver: Resolver

        @State var state = StateModel()

        @State private var showPresetSheet = false
        @State private var autofocus: Bool = true
        @State private var calculatorDetent = PresentationDetent.large
        @State private var pushed: Bool = false
        @State private var debounce: DispatchWorkItem?
        @State private var showFatProteinOrderBanner = false
        // BRIAN_UI_TREATMENTS_CUSTOMIZATION
        // Collapsed by default so Time, notes, meal toggles, reminders, and external insulin stay one tap away.
        @State private var showTreatmentOptions = false
        /// True once Brian edits the bolus field. Stops the live recommendation from overwriting that override.
        @State private var bolusManuallyEdited = false
        /// Set while copying the recommendation into the bolus field so that write is not treated as a manual edit.
        @State private var isStagingRecommendation = false

        /// Check whether the on-screen keyboard is currently up.
        @State private var isKeyboardVisible = false

        /// Que scroll target
        @State private var pendingScrollTarget: FocusedField?

        /// Press-and-hold delivery. Nothing is sent until the hold finishes.
        private let holdDuration: TimeInterval = 1.5
        @State private var isHolding = false
        @State private var holdFinished = false
        @State private var holdRejected = false
        @State private var holdProgress: CGFloat = 0
        @State private var holdButtonWidth: CGFloat = 0
        @State private var holdTask: Task<Void, Never>?
        /// Latches once a hold has already called Trio's enact path, so a second hold cannot start it again.
        @State private var deliveryRequested = false

        private enum Config {
            static let dividerHeight: CGFloat = 2
            static let spacing: CGFloat = 3
            static let keyboardToolbarClearance: CGFloat = 58
        }

        @Environment(\.colorScheme) var colorScheme
        @Environment(AppState.self) var appState

        private var formatter: NumberFormatter {
            let formatter = NumberFormatter()
            formatter.numberStyle = .decimal
            formatter.maximumIntegerDigits = 2
            formatter.maximumFractionDigits = 3
            return formatter
        }

        private var bolusProgressFormatter: NumberFormatter {
            // settingsManager is injected in .onAppear; never force-unwrap it during the first render.
            let bolusIncrement = state.settingsManager?.preferences.bolusIncrement ?? 0.1
            let fractionDigits: Int = switch bolusIncrement {
            case 0.1: 1
            case 0.025: 3
            default: 2
            }

            let formatter = NumberFormatter()
            formatter.numberStyle = .decimal
            formatter.minimum = 0
            formatter.maximumFractionDigits = fractionDigits
            formatter.minimumFractionDigits = fractionDigits
            formatter.allowsFloats = true
            formatter.roundingIncrement = Double(bolusIncrement) as NSNumber
            return formatter
        }

        private var mealFormatter: NumberFormatter {
            let formatter = NumberFormatter()
            formatter.numberStyle = .decimal
            formatter.maximumIntegerDigits = 3
            formatter.maximumFractionDigits = 0
            return formatter
        }

        /// Handles macro input (carb, fat, protein) in a debounced fashion.
        func handleDebouncedInput() {
            debounce?.cancel()
            debounce = DispatchWorkItem { [self] in
                Task {
                    await state.updateForecasts()
                    let calculated = await state.calculateInsulin()
                    state.insulinCalculated = calculated
                    stageRecommendedBolus(calculated)
                }
            }
            if let debounce = debounce {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: debounce)
            }
        }

        /// Stages Trio's unchanged recommendation into the bolus field once carbs are entered.
        /// Clearing carbs removes a staged dose. A manual bolus edit is left alone until Brian
        /// taps the recommendation again.
        private func stageRecommendedBolus(_ recommendation: Decimal) {
            guard !bolusManuallyEdited else { return }
            let staged: Decimal = state.carbs > 0 ? recommendation : 0
            guard state.amount != staged else { return }
            isStagingRecommendation = true
            state.amount = staged
        }

        @ViewBuilder private func proteinAndFat() -> some View {
            HStack {
                HStack {
                    Text("Fat")
                    TextFieldWithToolBar(
                        text: $state.fat,
                        placeholder: "0",
                        keyboardType: .numberPad,
                        numberFormatter: mealFormatter,
                        showArrows: true,
                        previousTextField: { focusedField = previousField(from: .fat) },
                        nextTextField: { focusedField = nextField(from: .fat) },
                        unitsText: String(localized: "g", comment: "Units for carbs")
                    )
                    .focused($focusedField, equals: .fat)
                }

                Divider().foregroundStyle(.primary).fontWeight(.bold).frame(width: 10)

                HStack {
                    Text("Protein")
                    TextFieldWithToolBar(
                        text: $state.protein,
                        placeholder: "0",
                        keyboardType: .numberPad,
                        numberFormatter: mealFormatter,
                        showArrows: true,
                        previousTextField: { focusedField = previousField(from: .protein) },
                        nextTextField: { focusedField = nextField(from: .protein) },
                        unitsText: String(localized: "g", comment: "Units for carbs")
                    )
                    .focused($focusedField, equals: .protein)
                }
            }
        }

        private var reminderMinutesBinding: Binding<Int> {
            Binding(
                get: { min(max(Int(state.mealTimeReminderMinutes), 0), 60) },
                set: { state.mealTimeReminderMinutes = Decimal($0) }
            )
        }

        /// Checking the box arms the reminder at the first preset; unchecking it is the "off"
        /// state (minutes = 0), which all the downstream scheduling logic keys off.
        private var remindMeToEatBinding: Binding<Bool> {
            Binding(
                get: { state.mealTimeReminderMinutes > 0 },
                set: { isOn in
                    if isOn, state.mealTimeReminderMinutes <= 0 {
                        state.mealTimeReminderMinutes = state.mealTimeReminderPresets.first ?? 15
                    } else if !isOn {
                        state.mealTimeReminderMinutes = 0
                    }
                }
            )
        }

        /// "Remind Me to Eat" row: a checkbox that reveals preset buttons (the values configured
        /// in settings) on the left and a minutes wheel for fine control on the right.
        /// The checkbox starts unchecked every time the calculator opens.
        @ViewBuilder private func mealTimeReminderRow() -> some View {
            HStack {
                Text("Remind Me to Eat")
                Spacer()
                Toggle("", isOn: remindMeToEatBinding).toggleStyle(CheckboxToggleStyle())
            }
            .onChange(of: state.mealTimeReminderMinutes) {
                // Ask for the alarm permission only when the user actually arms a reminder.
                if state.mealTimeReminderMinutes > 0 {
                    Task { await state.mealTimeReminderService.requestAuthorization() }
                }
            }

            if state.mealTimeReminderMinutes > 0 {
                HStack(alignment: .center, spacing: 12) {
                    VStack(spacing: 8) {
                        ForEach(state.mealTimeReminderPresets, id: \.self) { preset in
                            reminderPresetPill(
                                minutes: Int(preset),
                                label: "\(Int(preset)) " +
                                    String(localized: "min", comment: "Units for meal-time reminder lead time")
                            )
                        }
                    }

                    Picker(
                        selection: reminderMinutesBinding,
                        label: Text("Remind Me to Eat")
                    ) {
                        ForEach(1 ... 60, id: \.self) { minute in
                            Text("\(minute) " + String(localized: "min", comment: "Units for meal-time reminder lead time"))
                                .tag(minute)
                        }
                    }
                    .pickerStyle(.wheel)
                    .frame(maxWidth: .infinity)
                    .clipped()
                }
            }
        }

        private func reminderPresetPill(minutes: Int, label: String) -> some View {
            let isSelected = Int(state.mealTimeReminderMinutes) == minutes

            return Button {
                state.mealTimeReminderMinutes = Decimal(minutes)
            } label: {
                Text(label)
                    .font(.headline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .padding(.vertical, 8)
                    .padding(.horizontal, 12)
                    .frame(minWidth: 72, minHeight: 36)
                    .background(isSelected ? Color.accentColor : Color(.secondarySystemFill))
                    .foregroundStyle(isSelected ? Color.white : Color.primary)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay {
                        if isSelected {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(Color.accentColor, lineWidth: 2)
                        }
                    }
            }
            .buttonStyle(.plain)
            .animation(.easeInOut(duration: 0.15), value: isSelected)
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        }

        @ViewBuilder private func carbsTextField() -> some View {
            HStack {
                Text("Carbs")
                Spacer()
                TextFieldWithToolBar(
                    text: $state.carbs,
                    placeholder: "0",
                    keyboardType: .numberPad,
                    numberFormatter: mealFormatter,
                    showArrows: true,
                    previousTextField: { focusedField = previousField(from: .carbs) },
                    nextTextField: { focusedField = nextField(from: .carbs) },
                    unitsText: String(localized: "g", comment: "Units for carbs")
                )
                .focused($focusedField, equals: .carbs)
                .onChange(of: state.carbs) {
                    handleDebouncedInput()
                }
            }
        }

        /// Determines the next field to focus on based on the current focused field.
        private func nextField(from current: FocusedField) -> FocusedField? {
            // If fat/protein fields are hidden, skip them in navigation
            let showFPU = state.useFPUconversion

            switch current {
            case .fat:
                return .protein
            case .protein:
                return .bolus
            case .carbs:
                return showFPU ? .fat : .bolus
            case .bolus:
                return .carbs
            }
        }

        /// Determines the previous field to focus on based on the current focused field.
        private func previousField(from current: FocusedField) -> FocusedField? {
            let showFPU = state.useFPUconversion

            switch current {
            case .fat:
                return .carbs
            case .protein:
                return .fat
            case .carbs:
                return .bolus
            case .bolus:
                return showFPU ? .protein : .carbs
            }
        }

        /// Scrolls the currently focused input row so it stays visible above the on-screen keyboard.
        private func scrollFocusedFieldIntoView(_ field: FocusedField?, proxy: ScrollViewProxy) {
            guard let field else {
                // drop any queued target so it can't be acted on later by an unrelated keyboard appearance.
                pendingScrollTarget = nil
                return
            }

            // Fat and Protein share a single row, which is tagged with `.fat`.
            let targetID: FocusedField = (field == .protein) ? .fat : field

            // Carbs stays at the top so the recommendation directly under it remains on screen.
            let anchor: UnitPoint = targetID == .carbs ? .top : .center

            if isKeyboardVisible {
                // The keyboard is already on screen (e.g. the user is tabbing between fields with the
                // arrow buttons) - there's no animation to wait for, so scroll right away.
                withAnimation {
                    proxy.scrollTo(targetID, anchor: anchor)
                }
            } else {
                // Queue the target
                pendingScrollTarget = targetID
            }
        }

        /// Performs the scroll queued by `scrollFocusedFieldIntoView`
        private func handleKeyboardWillShow(_ notification: Notification, proxy: ScrollViewProxy) {
            isKeyboardVisible = true

            guard let target = pendingScrollTarget else { return }
            pendingScrollTarget = nil

            // Confirm queued target is still in focus
            let currentTarget: FocusedField? = focusedField.map { $0 == .protein ? .fat : $0 }
            guard currentTarget == target else { return }

            let duration = (notification.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
            let anchor: UnitPoint = target == .carbs ? .top : .center
            withAnimation(.easeInOut(duration: duration)) {
                proxy.scrollTo(target, anchor: anchor)
            }
        }

        /// Live recommendation, directly under Carbs. Tapping it copies Trio's amount and resumes auto-staging.
        @ViewBuilder private var recommendationRow: some View {
            HStack {
                HStack {
                    Text("Recommendation")
                    Button(action: {
                        state.showInfo.toggle()
                    }, label: {
                        Image(systemName: "info.circle")
                    })
                        .foregroundStyle(.blue)
                        .buttonStyle(PlainButtonStyle())
                        .accessibilityLabel(Text("About the recommendation"))
                }
                Spacer()
                Button {
                    bolusManuallyEdited = false
                    isStagingRecommendation = true
                    state.amount = state.insulinCalculated
                } label: {
                    HStack {
                        Text(state.insulinCalculated.formatted(.insulin))

                        Text(
                            String(
                                localized:
                                " U",
                                comment: "Unit in number of units delivered (keep the space character!)"
                            )
                        ).foregroundColor(.secondary)
                    }
                }
                .disabled(state.insulinCalculated == 0 || state.amount == state.insulinCalculated)
                .buttonStyle(.bordered).padding(.trailing, -10)
                .accessibilityLabel(Text(
                    "Use recommended bolus, "
                        + state.insulinCalculated.formatted(.insulin)
                        + " " + String(localized: "units", comment: "Insulin units, spoken")
                ))
                .accessibilityHint(Text("Copies the recommended amount into the bolus field"))
            }
        }

        @ViewBuilder private var bolusAmountRow: some View {
            HStack {
                Text("Bolus")
                Spacer()
                TextFieldWithToolBar(
                    text: $state.amount,
                    placeholder: "0",
                    textColor: colorScheme == .dark ? .white : .blue,
                    maxLength: 5,
                    numberFormatter: formatter,
                    showArrows: true,
                    previousTextField: { focusedField = previousField(from: .bolus) },
                    nextTextField: { focusedField = nextField(from: .bolus) },
                    unitsText: String(localized: "U", comment: "Units for bolus amount")
                ).focused($focusedField, equals: .bolus)
                    .onChange(of: state.amount) {
                        Task {
                            await state.updateForecasts()
                        }
                    }
            }
            .id(FocusedField.bolus)
        }

        /// Reduced Bolus / Super Bolus. Same calculation triggers as the stock screen.
        @ViewBuilder private var mealAdjustmentToggles: some View {
            if state.fattyMeals || state.sweetMeals {
                HStack(spacing: 10) {
                    if state.fattyMeals {
                        Toggle(isOn: $state.useFattyMealCorrectionFactor) {
                            Text("Reduced Bolus")
                        }
                        .toggleStyle(RadioButtonToggleStyle())
                        .font(.footnote)
                        .onChange(of: state.useFattyMealCorrectionFactor) {
                            Task {
                                state.insulinCalculated = await state.calculateInsulin()
                                if state.useFattyMealCorrectionFactor {
                                    state.useSuperBolus = false
                                }
                            }
                        }
                    }
                    if state.sweetMeals {
                        Toggle(isOn: $state.useSuperBolus) {
                            Text("Super Bolus")
                        }
                        .toggleStyle(RadioButtonToggleStyle())
                        .font(.footnote)
                        .onChange(of: state.useSuperBolus) {
                            Task {
                                state.insulinCalculated = await state.calculateInsulin()
                                if state.useSuperBolus {
                                    state.useFattyMealCorrectionFactor = false
                                }
                            }
                        }
                    }
                }
            }
        }

        var body: some View {
            ZStack(alignment: .center) {
                VStack {
                    ScrollViewReader { proxy in
                        List {
                            Section {
                                carbsTextField()
                                    .id(FocusedField.carbs)

                                recommendationRow

                                bolusAmountRow

                                if state.useFPUconversion {
                                    proteinAndFat()
                                        .id(FocusedField.fat)

                                    if showFatProteinOrderBanner {
                                        HStack {
                                            Image(systemName: "arrow.left.arrow.right")
                                            Text("The order of Fat and Protein inputs has changed.").font(.callout)
                                            Spacer()
                                            Button {
                                                PropertyPersistentFlags.shared.hasSeenFatProteinOrderChange = true
                                                withAnimation { showFatProteinOrderBanner = false }
                                            } label: {
                                                Image(systemName: "xmark.circle.fill")
                                            }
                                            .buttonStyle(.plain)
                                            .accessibilityLabel(Text("Dismiss"))
                                        }
                                        .listRowBackground(Color.orange.opacity(0.75))
                                        .transition(.opacity)
                                    }
                                }

                                DisclosureGroup("Options", isExpanded: $showTreatmentOptions) {
                                    // Time defaults to Now; expand only when backdating is needed.
                                    HStack {
                                        Image(systemName: "clock")
                                        Spacer()
                                        if !pushed {
                                            Button {
                                                pushed = true
                                            } label: { Text("Now") }.buttonStyle(.borderless).foregroundColor(.secondary)
                                                .padding(.trailing, 5)
                                        } else {
                                            Button { state.date = state.date.addingTimeInterval(-15.minutes.timeInterval) }
                                            label: { Image(systemName: "minus.circle") }.tint(.blue).buttonStyle(.borderless)
                                                .accessibilityLabel(Text("15 minutes earlier"))

                                            DatePicker(
                                                "Time",
                                                selection: $state.date,
                                                displayedComponents: [.hourAndMinute]
                                            ).controlSize(.mini)
                                                .labelsHidden()
                                                .onChange(of: state.date) { _, _ in
                                                    // Backdated carbs need a new forecast before the bolus recommendation updates.
                                                    // `updateForecasts()` publishes `simulatedDetermination` on the main thread
                                                    // so its COB can feed the bolus calculator.
                                                    Task {
                                                        await state.updateForecasts()
                                                        state.insulinCalculated = await state.calculateInsulin()
                                                    }
                                                }
                                            Button {
                                                state.date = state.date.addingTimeInterval(15.minutes.timeInterval)
                                            }
                                            label: { Image(systemName: "plus.circle") }.tint(.blue).buttonStyle(.borderless)
                                                .accessibilityLabel(Text("15 minutes later"))
                                        }
                                    }

                                    HStack {
                                        Image(systemName: "square.and.pencil")
                                        TextFieldWithToolBarString(
                                            text: $state.note,
                                            placeholder: String(localized: "Note..."),
                                            maxLength: 25
                                        )
                                    }

                                    mealAdjustmentToggles

                                    if state.mealTimeReminderEnabled {
                                        mealTimeReminderRow()
                                    }

                                    HStack {
                                        Text("External Insulin")
                                        Spacer()
                                        Toggle("", isOn: $state.externalInsulin).toggleStyle(CheckboxToggleStyle())
                                    }
                                }
                            }.listRowBackground(Color.chart)
                        }
                        .listSectionSpacing(sectionSpacing)
                        // iOS's default on iPhone; iPhone Duo defaults to 0, which put the first row under the sheet's bar
                        .contentMargins(.top, 35, for: .scrollContent)
                        .onChange(of: focusedField) { _, newValue in
                            scrollFocusedFieldIntoView(newValue, proxy: proxy)
                        }
                        .onReceive(
                            Foundation.NotificationCenter.default
                                .publisher(for: UIResponder.keyboardWillShowNotification)
                        ) { notification in
                            handleKeyboardWillShow(notification, proxy: proxy)
                        }
                        .onReceive(
                            Foundation.NotificationCenter.default
                                .publisher(for: UIResponder.keyboardWillHideNotification)
                        ) { _ in
                            isKeyboardVisible = false
                            // Belt-and-suspenders alongside the staleness check in handleKeyboardWillShow:
                            // if the keyboard went away before a queued target was ever consumed, drop it.
                            pendingScrollTarget = nil
                        }
                    }
                }
                .blur(radius: state.isAwaitingDeterminationResult ? 5 : 0)

                if state.isAwaitingDeterminationResult {
                    CustomProgressView(text: progressText.displayName)
                }
            }
            .padding(.top)
            .ignoresSafeArea(edges: .top)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                holdToDeliverBar
            }
            .scrollContentBackground(.hidden).background(appState.trioBackgroundColor(for: colorScheme))
            .blur(radius: state.showInfo ? 3 : 0)
            .navigationTitle("Treatments")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(content: {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        state.hideModal()
                    } label: {
                        Text("Close")
                    }
                }
                if state.displayPresets {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(action: {
                            showPresetSheet = true
                        }, label: {
                            HStack {
                                Text("Presets")
                                Image(systemName: "plus")
                            }
                        })
                    }
                }
            })
            .onChange(of: state.insulinCalculated) { _, newValue in
                stageRecommendedBolus(newValue)
            }
            .onChange(of: state.carbs) { _, newValue in
                if newValue <= 0 {
                    stageRecommendedBolus(state.insulinCalculated)
                }
            }
            .onChange(of: state.amount) { _, newValue in
                if isStagingRecommendation {
                    isStagingRecommendation = false
                } else {
                    bolusManuallyEdited = newValue != state.insulinCalculated
                }
                if isHolding, !canHoldToDeliver {
                    cancelHold()
                }
            }
            .onAppear {
                configureView {
                    state.isActive = true
                    Task { @MainActor in
                        state.insulinCalculated = await state.calculateInsulin()
                    }

                    if PropertyPersistentFlags.shared.hasSeenFatProteinOrderChange != true {
                        showFatProteinOrderBanner = true
                    }

                    // Open ready for carb entry, after the sheet transition, when autofocus is on.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        if autofocus {
                            focusedField = .carbs
                        }
                    }
                }
            }
            .onDisappear {
                cancelHold()
                state.isActive = false
                state.addButtonPressed = false

                // Cancel all Combine subscriptions and unregister State from broadcaster
                state.cleanupTreatmentState()
            }
            .sheet(isPresented: $state.showInfo) {
                PopupView(state: state)
            }
            .sheet(isPresented: $showPresetSheet, onDismiss: {
                showPresetSheet = false
            }) {
                MealPresetView(state: state)
            }
            .alert("Error while processing Treatment", isPresented: $state.showDeterminationFailureAlert) {
                Button("OK", role: .cancel) {
                    state.hideModal()
                }
            } message: {
                Text("\(state.determinationFailureMessage)")
            }
        }

        var progressText: ProgressText {
            switch (state.amount > 0, state.carbs > 0) {
            case (true, true):
                return .updatingIOBandCOB
            case (false, true):
                return .updatingCOB
            case (true, false):
                return .updatingIOB
            default:
                return .updatingTreatments
            }
        }

        @State private var showConfirmDialogForBolusing = false

        private var bolusWarning: (shouldConfirm: Bool, warningMessage: String, color: Color) {
            let isGlucoseVeryLow = state.currentBG < 54
            let isForecastVeryLow = state.minPredBG < 54

            // Only warn when enacting a bolus via pump
            guard !state.externalInsulin, state.amount > 0 else {
                return (false, "", .primary)
            }

            let warningMessage = isGlucoseVeryLow ? String(localized: "Glucose is very low.") :
                isForecastVeryLow ? String(localized: "Glucose forecast is very low.") :
                ""

            let warningColor: Color = isGlucoseVeryLow ? .red : colorScheme == .dark ? .orange : .accentColor

            let shouldConfirm = state.confirmBolus && (isGlucoseVeryLow || isForecastVeryLow)

            return (shouldConfirm, warningMessage, warningColor)
        }

        /// Pinned above the keyboard. A completed hold uses Trio's normal enact path, including
        /// the low-glucose confirmation and Face ID inside `invokeTreatmentsTask()`.
        private var holdToDeliverBar: some View {
            VStack(spacing: 0) {
                Divider()
                VStack(spacing: 8) {
                    if !bolusWarning.warningMessage.isEmpty {
                        Text(bolusWarning.warningMessage)
                            .font(.subheadline)
                            .foregroundColor(bolusWarning.color)
                            .frame(maxWidth: .infinity, alignment: .center)
                    }

                    if bolusInProgressForEntry {
                        bolusInProgressView
                    } else {
                        holdToDeliverButton
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, isKeyboardVisible ? Config.keyboardToolbarClearance : 8)
            }
            .background {
                appState.trioBackgroundColor(for: colorScheme)
                    .ignoresSafeArea(edges: .bottom)
            }
            .glassActionSheet(
                Text(bolusWarning.warningMessage + " Bolus \(state.amount.formatted(.insulin)) U?"),
                isPresented: $showConfirmDialogForBolusing,
                actions: [
                    GlassSheetAction(
                        verbatim: bolusWarning.warningMessage
                            .isEmpty ? String(localized: "Enact Bolus") :
                            String(localized: "Ignore Warning and Enact Bolus"),
                        role: bolusWarning.warningMessage.isEmpty ? nil : .destructive
                    ) {
                        deliveryRequested = true
                        state.invokeTreatmentsTask()
                    }
                ]
            )
        }

        private var holdToDeliverButton: some View {
            holdButtonTitle
                .font(.headline)
                .foregroundStyle(Color.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .background(holdButtonColor)
                .overlay(alignment: .leading) {
                    GeometryReader { geo in
                        Rectangle()
                            .fill(Color.white.opacity(canHoldToDeliver ? 0.32 : 0))
                            .frame(width: max(0, geo.size.width * holdProgress))
                    }
                    .allowsHitTesting(false)
                }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .shadow(color: Color.black.opacity(canHoldToDeliver ? 0.18 : 0), radius: 3, y: 1)
                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .background {
                    GeometryReader { proxy in
                        Color.clear
                            .onAppear { holdButtonWidth = proxy.size.width }
                            .onChange(of: proxy.size.width) { _, newValue in
                                holdButtonWidth = newValue
                            }
                    }
                }
                .gesture(holdGesture)
                .allowsHitTesting(canHoldToDeliver)
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(holdButtonTitle)
                .accessibilityHint(Text("Press and hold for one and a half seconds"))
                .accessibilityAction(named: Text("Confirm treatment")) {
                    guard canHoldToDeliver else { return }
                    enactHeldTreatment()
                }
        }

        private var holdGesture: some Gesture {
            DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .onChanged { value in
                    guard !holdRejected else { return }
                    guard canHoldToDeliver else {
                        cancelHold()
                        return
                    }
                    let outsideVertical = value.location.y < -8 || value.location.y > 60
                    let outsideHorizontal = value.location.x < -8 ||
                        (holdButtonWidth > 0 && value.location.x > holdButtonWidth + 8)
                    if outsideVertical || outsideHorizontal {
                        holdRejected = true
                        cancelHold()
                        return
                    }
                    if !isHolding, !holdFinished {
                        beginHold()
                    }
                }
                .onEnded { _ in
                    holdRejected = false
                    if holdFinished {
                        holdFinished = false
                        withAnimation(.easeOut(duration: 0.2)) {
                            holdProgress = 0
                        }
                    } else {
                        cancelHold()
                    }
                }
        }

        private func beginHold() {
            guard canHoldToDeliver, !isHolding else { return }
            isHolding = true
            holdFinished = false
            holdProgress = 0

            let startHaptic = UIImpactFeedbackGenerator(style: .light)
            startHaptic.prepare()
            startHaptic.impactOccurred(intensity: 0.55)
            let midpointHaptic = UIImpactFeedbackGenerator(style: .light)
            midpointHaptic.prepare()

            holdTask?.cancel()
            holdTask = Task { @MainActor in
                let start = Date()
                var didMidpointTick = false
                while !Task.isCancelled, isHolding {
                    let elapsed = Date().timeIntervalSince(start)
                    holdProgress = CGFloat(min(1, elapsed / holdDuration))
                    if !didMidpointTick, elapsed >= holdDuration * 0.5 {
                        didMidpointTick = true
                        midpointHaptic.impactOccurred(intensity: 0.4)
                    }
                    if elapsed >= holdDuration {
                        completeHold()
                        return
                    }
                    try? await Task.sleep(nanoseconds: 16_000_000)
                }
            }
        }

        private func completeHold() {
            guard isHolding else { return }
            isHolding = false
            holdFinished = true
            holdProgress = 1
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            enactHeldTreatment()
        }

        private func cancelHold() {
            let wasHolding = isHolding
            isHolding = false
            holdTask?.cancel()
            holdTask = nil
            guard wasHolding || holdProgress > 0 else { return }
            withAnimation(.easeOut(duration: 0.18)) {
                holdProgress = 0
            }
        }

        /// Finished hold. Confirmation and Face ID stay on Trio's existing path.
        private func enactHeldTreatment() {
            guard canHoldToDeliver else { return }
            if bolusWarning.shouldConfirm {
                showConfirmDialogForBolusing = true
            } else {
                deliveryRequested = true
                state.invokeTreatmentsTask()
            }
        }

        private var holdButtonColor: Color {
            if limitExceeded {
                return Color(.systemRed)
            }
            if !canHoldToDeliver {
                return Color(.systemGray)
            }
            return Color(.systemBlue)
        }

        /// Card-style in-progress visualizer matching Home's `bolusView` look:
        /// insulin-tinted background, cross.vial.fill icon, "Bolusing" + "X of Y U" text,
        /// xmark.app cancel, gradient progress bar overlaid at the bottom.
        @ViewBuilder private var bolusInProgressView: some View {
            let progress = state.bolusProgress ?? 0
            let bolusTotal = state.lastPumpBolus?.bolus?.amount as Decimal?
            let bolusFraction = (bolusTotal ?? 0) * progress
            let bolusString: String = {
                guard let bolusTotal = bolusTotal else { return String(localized: "Bolus In Progress...") }
                return (bolusProgressFormatter.string(from: bolusFraction as NSNumber) ?? "0")
                    + String(localized: " of ", comment: "Bolus string partial message: 'x U of y U' in home view")
                    + bolusTotal.formatted(.insulin)
                    + String(localized: " U", comment: "Insulin unit")
            }()
            let bolusLabel = state.bolusStatus == .inProgress ? String(localized: "Bolusing") : String(localized: "Initiating…")

            ZStack {
                // background card
                RoundedRectangle(cornerRadius: 15)
                    .fill(
                        colorScheme == .dark
                            ? Color(red: 0.03921568627, green: 0.133333333, blue: 0.2156862745)
                            : Color.insulin.opacity(0.2)
                    )
                    .frame(height: 56)
                    .shadow(
                        color: colorScheme == .dark
                            ? Color(red: 0.02745098039, green: 0.1098039216, blue: 0.1411764706)
                            : Color.black.opacity(0.33),
                        radius: 3
                    )

                // bolus content
                HStack {
                    Image(systemName: "cross.vial.fill")
                        .font(.system(size: 25))

                    Spacer()

                    VStack {
                        Text(bolusLabel)
                            .font(.subheadline)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(bolusString)
                            .font(.caption)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.leading, 5)

                    Spacer()

                    if state.bolusStatus == .inProgress {
                        Button { state.cancelBolus() } label: {
                            Image(systemName: "xmark.app")
                                .font(.system(size: 25))
                        }.tint(Color.tabBar)
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Cancel bolus")
                    } else if state.bolusStatus == .initiating {
                        ProgressView()
                    }
                }
                .padding(.horizontal, 10)
                .padding(.trailing, 8)
            }
            .padding(.horizontal, 10)
            .overlay(alignment: .bottom) {
                BolusProgressBar(progress: progress)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 1)
            }
            .clipShape(RoundedRectangle(cornerRadius: 15))
        }

        private var holdButtonTitle: Text {
            if pumpBolusLimitExceeded {
                return Text("Max Bolus of \(state.maxBolus.formatted(.insulin)) U Exceeded")
            } else if externalBolusLimitExceeded {
                return Text("Max External Bolus of \(state.maxExternal.formatted(.insulin)) U Exceeded")
            } else if carbLimitExceeded {
                return Text("Max Carbs of \(state.maxCarbs.description) g Exceeded")
            } else if fatLimitExceeded {
                return Text("Max Fat of \(state.maxFat.description) g Exceeded")
            } else if proteinLimitExceeded {
                return Text("Max Protein of \(state.maxProtein.description) g Exceeded")
            }

            let insulinText = state.amount.formatted(.insulin)
            let carbText = mealFormatter.string(from: state.carbs as NSNumber) ?? "\(state.carbs)"

            if state.amount > 0, state.carbs > 0 {
                return Text("Hold to Deliver • \(insulinText) U • \(carbText) g")
            }
            if state.amount > 0 {
                return Text("Hold to Deliver • \(insulinText) U")
            }
            if state.carbs > 0 {
                return Text("Hold to Save • \(carbText) g")
            }
            if state.fat > 0 || state.protein > 0 {
                return Text("Hold to Save Meal")
            }
            if state.mealTimeReminderMinutes > 0 {
                return Text("Hold to Start Reminder")
            }
            return Text("Hold to Deliver")
        }

        private var hasActionableTreatment: Bool {
            state.amount > 0 || state.carbs > 0 || state.fat > 0 || state.protein > 0 || state.mealTimeReminderMinutes > 0
        }

        private var canHoldToDeliver: Bool {
            hasActionableTreatment && !disableTaskButton && !showConfirmDialogForBolusing && !deliveryRequested
        }

        private var pumpBolusLimitExceeded: Bool {
            !state.externalInsulin && state.amount > state.maxBolus
        }

        private var externalBolusLimitExceeded: Bool {
            state.externalInsulin && state.amount > state.maxExternal
        }

        private var carbLimitExceeded: Bool {
            state.carbs > state.maxCarbs
        }

        private var fatLimitExceeded: Bool {
            state.fat > state.maxFat
        }

        private var proteinLimitExceeded: Bool {
            state.protein > state.maxProtein
        }

        private var limitExceeded: Bool {
            pumpBolusLimitExceeded || externalBolusLimitExceeded || carbLimitExceeded || fatLimitExceeded || proteinLimitExceeded
        }

        private var bolusInProgressForEntry: Bool {
            // .initiating covers pumps that take a few seconds before reporting progress
            (state.bolusProgress != nil || state.bolusStatus == .initiating) &&
                state.amount > 0 && !state.externalInsulin
        }

        private var disableTaskButton: Bool {
            bolusInProgressForEntry || state.addButtonPressed || limitExceeded
        }
    }

    struct DividerDouble: View {
        var body: some View {
            VStack(spacing: 2) {
                Rectangle()
                    .frame(height: 1)
                    .foregroundColor(.gray.opacity(0.65))
                Rectangle()
                    .frame(height: 1)
                    .foregroundColor(.gray.opacity(0.65))
            }
            .frame(height: 4)
            .padding(.vertical)
        }
    }

    struct DividerCustom: View {
        var body: some View {
            Rectangle()
                .frame(height: 1)
                .foregroundColor(.gray.opacity(0.65))
                .padding(.vertical)
        }
    }
}
