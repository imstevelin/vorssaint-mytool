// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

struct DisplayWindowMemorySettings: View {
    @ObservedObject private var l10n = L10n.shared
    @AppStorage(DefaultsKey.windowRememberSizes) private var rememberSizes = false
    @AppStorage(DefaultsKey.windowRestoreDisplayLayout) private var restoreDisplayLayout = false

    var body: some View {
        let strings = DisplayWindowMemoryStrings.localized(l10n.language)
        return Section(strings.section) {
            Toggle(strings.rememberSize, isOn: $rememberSizes)
                .onChange(of: rememberSizes) { _, _ in
                    DisplayWindowMemoryService.shared.syncWithPreferences()
                }
            Text(strings.rememberSizeCaption)
                .font(.caption)
                .foregroundStyle(.secondary)
            Toggle(strings.restoreLayout, isOn: $restoreDisplayLayout)
                .onChange(of: restoreDisplayLayout) { _, _ in
                    DisplayWindowMemoryService.shared.syncWithPreferences()
                }
            Text(strings.restoreLayoutCaption)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
