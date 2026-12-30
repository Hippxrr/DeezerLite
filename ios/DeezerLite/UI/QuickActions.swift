import SwiftUI

/// Raccourcis de l'icône de l'app (maintenue sur l'écran d'accueil), choisis dans Réglages › Apparence.
enum QuickAction: String, CaseIterable, Identifiable {
    case flow, loved, lastPlaylist, search, downloads, recognize

    static let storageKey = "quickActions"
    static let standard = "flow,loved,lastPlaylist"
    /// iOS n'en montre pas plus.
    static let max = 4

    var id: String { rawValue }

    @MainActor
    var title: String {
        switch self {
        case .flow: "Flow"
        case .loved: Player.shared.lovedTitle
        case .lastPlaylist: tr("Dernière playlist")
        case .search: tr("Recherche")
        case .downloads: tr("Téléchargements")
        case .recognize: tr("Reconnaître une musique")
        }
    }

    var icon: String {
        switch self {
        case .flow: "waveform"
        case .loved: "heart.fill"
        case .lastPlaylist: "music.note.list"
        case .search: "magnifyingglass"
        case .downloads: "arrow.down.circle"
        case .recognize: "waveform.badge.magnifyingglass"
        }
    }

    /// Liste gardée en texte (« flow,loved »), dans l'ordre choisi ; une action inconnue est ignorée.
    static func list(_ raw: String) -> [QuickAction] { raw.split(separator: ",").compactMap { QuickAction(rawValue: String($0)) } }

    /// Donne les raccourcis à iOS, quand l'app quitte l'écran : langue, noms et dernière playlist sont alors à jour. Aucun une
    /// fois déconnecté.
    @MainActor
    static func publish(_ player: Player) {
        let chosen = player.loggedIn == true ? list(UserDefaults.standard.string(forKey: storageKey) ?? standard) : []
        UIApplication.shared.shortcutItems = chosen.compactMap { action -> UIApplicationShortcutItem? in
            var (title, subtitle): (String, String?) = (action.title, nil)
            if action == .lastPlaylist {
                // Aucune playlist écoutée pour l'instant : pas de raccourci vers rien.
                guard let last = player.lastPlaylist else { return nil }
                (title, subtitle) = (last.title, action.title)
            }
            return UIApplicationShortcutItem(type: action.rawValue, localizedTitle: title, localizedSubtitle: subtitle,
                                             icon: UIApplicationShortcutIcon(systemImageName: action.icon), userInfo: nil)
        }
    }
}

/// Fenêtre fermée par un raccourci de l'icône. Avant, la page demandée s'ouvrait dessous.
struct ClosesForShortcut: ViewModifier {
    @Environment(Player.self) private var player
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        content.onChange(of: player.quickAction) { if player.quickAction != nil { dismiss() } }
    }
}

/// Lance le raccourci choisi sur l'icône : Flow part tout de suite, les autres ouvrent leur page.
struct QuickActionRunner: ViewModifier {
    @Environment(Player.self) private var player
    @Binding var tab: Int
    @Binding var searchFocus: Int

    func body(content: Content) -> some View {
        content.onChange(of: player.quickAction, initial: true) { _, action in
            guard let action else { return }
            // Toute autre fenêtre (réorganiser, styles de Flow…) : vue par iOS.
            let covered = player.covered || player.playlistTracks != nil || player.creditsTrack != nil
                || UIApplication.shared.topController?.presentingViewController != nil
            player.showFullPlayer = false
            player.playlistTracks = nil
            player.creditsTrack = nil
            player.importingMp3 = false
            if action != .recognize { player.recognizing = false } // sinon la page demandée s'ouvrait dessous
            if action == .search { tab = 1 }
            // Aucune page à ouvrir : tout de suite. Avant, 0,4 s plus tard, comme les autres.
            if action == .flow { Task { await player.startFlow() } }
            Task {
                // Le temps que les onglets soient en place (app tout juste lancée) et que les Réglages se ferment.
                try? await Task.sleep(for: .milliseconds(400))
                player.quickAction = nil
                switch action {
                case .flow: break // déjà lancé
                case .loved: player.requestedRoute = .loved
                case .lastPlaylist:
                    if let last = player.lastPlaylist { player.requestedRoute = .detail(kind: "playlist", id: last.id, title: last.title) }
                case .search: searchFocus += 1
                case .downloads: player.openLibrarySection = .downloads
                case .recognize:
                    // Lecteur ou fenêtre encore en train de se fermer : iOS n'ouvrirait pas une fenêtre par-dessus.
                    if covered { try? await Task.sleep(for: .milliseconds(400)) }
                    player.recognizing = true
                }
            }
        }
    }
}

/// Réglages › Apparence › Icône de l'app : raccourcis montrés en la maintenant, et leur ordre.
struct QuickActionSettingsView: View {
    @AppStorage(QuickAction.storageKey) private var raw = QuickAction.standard

    var body: some View {
        let shown = QuickAction.list(raw)
        let hidden = QuickAction.allCases.filter { !shown.contains($0) }
        List {
            Section {
                ForEach(shown) { action in
                    HStack {
                        SettingLabel(action.title, icon: action.icon)
                        Spacer()
                        // Sans style, le bouton resterait inactif dans une liste en mode édition.
                        Button { save(shown.filter { $0 != action }) } label: {
                            Image(systemName: "eye.slash").font(.body.weight(.semibold)).frame(width: 36, height: 30)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(tr("Masquer"))
                    }
                }
                .onMove { from, to in
                    var next = shown
                    next.move(fromOffsets: from, toOffset: to)
                    save(next)
                }
                if shown.isEmpty { Text(tr("Aucun")).foregroundStyle(.secondary) }
            } footer: {
                Text(tr("Maintiens l'icône de l'app sur l'écran d'accueil de l'iPhone pour les voir. %@ au plus.", "\(QuickAction.max)"))
            }
            if !hidden.isEmpty {
                Section(tr("Masqués")) {
                    ForEach(hidden) { action in
                        Button { save(shown + [action]) } label: {
                            HStack {
                                SettingLabel(action.title, icon: action.icon)
                                Spacer()
                                Image(systemName: "plus.circle.fill").foregroundStyle(.green)
                            }
                        }
                        .foregroundStyle(.primary)
                        .disabled(shown.count >= QuickAction.max)
                    }
                }
            }
        }
        .environment(\.editMode, .constant(.active))
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .sheetBackground(Theme.accent, strength: 0.3)
        .navigationTitle(tr("Raccourcis de l'icône"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func save(_ list: [QuickAction]) { raw = list.map(\.rawValue).joined(separator: ",") }
}
