//
//  HotkeysPage.swift
//  Wallwright
//

import SwiftUI

private struct HotkeyRow: View {
    let title: String
    @Binding var hotkey: Hotkey?
    let others: [(hotkey: Hotkey?, label: String)]

    private var conflictLabel: String? {
        guard let hotkey else { return nil }
        for other in others {
            if let otherHotkey = other.hotkey, hotkey.clashes(with: otherHotkey) {
                return other.label
            }
        }
        return ReservedShortcuts.conflict(character: hotkey.characters, modifiers: hotkey.nsModifierFlags)
    }

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            if let conflictLabel {
                Label(String(format: String(localized: "Already used by \"%@\""), conflictLabel), systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.caption)
            }
            HotkeyRecorderView(hotkey: $hotkey)
                .frame(width: 150, height: 22)
            Button {
                hotkey = nil
            } label: {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.borderless)
            .disabled(hotkey == nil)
            .accessibilityLabel("Clear hotkey")
            .help("Clear hotkey")
        }
    }
}

struct HotkeysPage: SettingsPage {
    @ObservedObject var viewModel: GlobalSettingsViewModel

    init(globalSettings viewModel: GlobalSettingsViewModel) {
        self.viewModel = viewModel
    }

    /// Every hotkey, in the order shown.
    private var rows: [(id: String, title: String, hotkey: Binding<Hotkey?>)] {
        [
            ("pauseHotkeyRow", String(localized: "Play/Pause Wallpaper"), $viewModel.settings.pauseHotkey),
            ("muteHotkeyRow", String(localized: "Mute/Unmute Wallpaper"), $viewModel.settings.muteHotkey),
            ("clockHotkeyRow", String(localized: "Show/Hide Clock Overlay"), $viewModel.settings.clockHotkey),
            // Advances the active playlist when one's running; otherwise cycles to the next
            // wallpaper in the library: same hotkey either way, so it's always useful. See
            // AppDelegate.skipToNextPlaylistItem() for the actual fallback logic. No plain
            // "previous" counterpart for the non-playlist case, only Next.
            ("playlistNextHotkeyRow", String(localized: "Next Wallpaper"), $viewModel.settings.playlistNextHotkey),
            ("playlistPreviousHotkeyRow", String(localized: "Previous Playlist Item"), $viewModel.settings.playlistPreviousHotkey),
            ("quickSwitcherHotkeyRow", String(localized: "Quick Switcher"), $viewModel.settings.quickSwitcherHotkey),
        ]
    }

    var body: some View {
        Form {
            Section {
                // Explicit, stable ids on every row — without them, Form's row-reuse on macOS can
                // hand a row's HotkeyRecorderView another row's underlying NSView instance
                // (confirmed live: the mute field rendered the pause field's combo).
                ForEach(rows, id: \.id) { row in
                    HotkeyRow(
                        title: row.title,
                        hotkey: row.hotkey,
                        others: rows.filter { $0.id != row.id }.map { ($0.hotkey.wrappedValue, $0.title) }
                    )
                }
            } header: {
                Label("Hotkeys", systemImage: "keyboard")
            } footer: {
                Text("These work from anywhere — the app doesn't need to be frontmost. Click a field and press a key combo to change it; a combo needs at least one modifier key.")
            }
        }
        .formStyle(.grouped)
    }
}
