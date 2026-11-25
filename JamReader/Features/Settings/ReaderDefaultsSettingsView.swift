import SwiftUI

struct ReaderDefaultsSettingsView: View {
    let preferencesStore: ReaderLayoutPreferencesStore

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// `readingDirection` holds the value for all other types.
    @State private var layout: ReaderDisplayLayout
    @State private var mangaReadingDirection: ReaderReadingDirection
    @State private var suppressNextSave = false

    private var isVerticalContinuous: Bool {
        layout.pagingMode == .verticalContinuous
    }

    init(preferencesStore: ReaderLayoutPreferencesStore) {
        self.preferencesStore = preferencesStore
        _layout = State(
            initialValue: preferencesStore.loadLayout()
        )
        _mangaReadingDirection = State(
            initialValue: preferencesStore.loadReadingDirection(for: .manga)
        )
    }

    var body: some View {
        Form {
            Section {
                readingModePicker

                if isVerticalContinuous {
                    LabeledContent("Fit Mode", value: layout.fitMode.title)
                } else {
                    Picker("Fit Mode", selection: $layout.fitMode) {
                        ForEach(ReaderFitMode.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .settingsPickerStyle()

                    pageLayoutPicker

                    // Same names as the reader's display panel.
                    if layout.spreadMode == .doublePage {
                        Toggle("Show First Page Alone", isOn: $layout.coverAsSinglePage)
                    }
                }

                if layout.canConfigurePageSpacing {
                    ReaderPageSpacingToggle(isEnabled: $layout.pageSpacingEnabled)
                }
            } header: {
                Text("Display")
            } footer: {
                if layout.spreadMode == .doublePage {
                    Text("If two-page artwork doesn’t line up, switch Show First Page Alone.")
                }
            }

            Section {
                readingDirectionPicker(
                    ReaderReadingDirectionGroup.manga.title,
                    selection: $mangaReadingDirection
                )
                readingDirectionPicker(
                    ReaderReadingDirectionGroup.other.title,
                    selection: $layout.readingDirection
                )
            } header: {
                Text("Reading Direction")
            } footer: {
                Text("Applies to paged reading: the page-turn direction and the order of two-page spreads. Comics without a type use All Other Types.")
            }

            Section {
                Button(action: resetToRecommendedDefaults) {
                    Label(
                        "Reset to Recommended Defaults",
                        systemImage: "arrow.counterclockwise"
                    )
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color.surfaceGrouped)
        .navigationTitle("Reading Defaults")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: layout) { oldValue, newValue in
            persistLayout(oldValue: oldValue, newValue: newValue)
        }
        .onChange(of: mangaReadingDirection) { _, newValue in
            preferencesStore.saveReadingDirection(newValue, for: .manga)
        }
    }

    private func readingDirectionPicker(
        _ title: String,
        selection: Binding<ReaderReadingDirection>
    ) -> some View {
        Picker(title, selection: selection) {
            ForEach(ReaderReadingDirection.allCases, id: \.self) { direction in
                Text(direction.title).tag(direction)
            }
        }
        .settingsPickerStyle()
    }

    @ViewBuilder
    private var readingModePicker: some View {
        if dynamicTypeSize.isAccessibilitySize {
            readingModePickerContent
                .settingsPickerStyle()
        } else {
            readingModePickerContent
                .pickerStyle(.segmented)
        }
    }

    private var readingModePickerContent: some View {
        Picker("Reading Mode", selection: $layout.pagingMode) {
            ForEach(ReaderPagingMode.allCases, id: \.self) { mode in
                Text(mode.title).tag(mode)
            }
        }
    }

    @ViewBuilder
    private var pageLayoutPicker: some View {
        if dynamicTypeSize.isAccessibilitySize {
            pageLayoutPickerContent
                .settingsPickerStyle()
        } else {
            pageLayoutPickerContent
                .pickerStyle(.segmented)
        }
    }

    private var pageLayoutPickerContent: some View {
        Picker("Page Layout", selection: $layout.spreadMode) {
            ForEach(ReaderSpreadMode.allCases, id: \.self) { mode in
                Text(mode.title).tag(mode)
            }
        }
    }

    private func persistLayout(
        oldValue _: ReaderDisplayLayout,
        newValue: ReaderDisplayLayout
    ) {
        if suppressNextSave {
            suppressNextSave = false
            return
        }

        let normalizedLayout = newValue.normalized(
            allowingDoublePageSpread: true
        )
        if normalizedLayout != newValue {
            layout = normalizedLayout
            return
        }

        preferencesStore.saveLayout(normalizedLayout)
    }

    private func resetToRecommendedDefaults() {
        let defaultLayout = ReaderDisplayLayout()
        preferencesStore.resetLayout()
        // The store already holds the default, so the save this triggers is a no-op.
        mangaReadingDirection = ReaderReadingDirectionGroup.manga.defaultDirection
        guard layout != defaultLayout else {
            return
        }

        suppressNextSave = true
        layout = defaultLayout
    }
}
