import SwiftUI

/// Action du menu de l'appui long sur un titre, que l'on peut placer (Réglages › Apparence › Menu des titres).
enum TrackMenuAction: String, CaseIterable, Identifiable {
    case playNext, playFrom, playlist, download, like, credits, share, album, artist

    var id: String { rawValue }

    /// Nom dans les Réglages (dans le menu, certains changent selon le titre : « Supprimer le téléchargement »…).
    var title: String {
        switch self {
        case .playNext: tr("Lire ensuite")
        case .playFrom: tr("Lire à partir de")
        case .playlist: tr("Ajouter à une playlist")
        case .download: tr("Télécharger")
        case .like: tr("J'aime")
        case .credits: tr("Voir les crédits")
        case .share: tr("Copier le lien")
        case .album: tr("Aller à l'album")
        case .artist: tr("Aller à l'artiste")
        }
    }

    var icon: String {
        switch self {
        case .playNext: "text.line.first.and.arrowtriangle.forward"
        case .playFrom: "text.line.last.and.arrowtriangle.forward"
        case .playlist: "text.badge.plus"
        case .download: "arrow.down.circle"
        case .like: "heart"
        case .credits: "person.2"
        case .share: "link"
        case .album: "square.stack"
        case .artist: "music.mic"
        }
    }

    /// « Aller à l'artiste » ouvre une liste quand le titre a plusieurs artistes : il reste dans le menu.
    var fitsTop: Bool { self != .artist }
}

/// Ordre du menu : jusqu'à 3 boutons en haut (côte à côte, comme dans Musique), puis la liste, coupée de traits (`nil`).
/// Ce qui n'y est pas est masqué.
struct TrackMenuLayout: Equatable {
    static let maxTop = 3
    static let storageKey = "trackMenuLayout"

    var top: [TrackMenuAction]
    var list: [TrackMenuAction?]

    static let standard = TrackMenuLayout(top: [.download, .like, .share],
                                          list: [.playNext, .playFrom, nil, .playlist, nil, .credits, nil, .album, .artist])

    /// Gardé en texte : « download,like,share|playNext,playFrom,-,playlist… ». Une action inconnue (version plus récente) ou
    /// en double est ignorée.
    init(raw: String) {
        let parts = raw.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 2 else { self = .standard; return }
        var seen = Set<TrackMenuAction>()
        let pick: (Substring) -> TrackMenuAction? = { name in
            guard let a = TrackMenuAction(rawValue: String(name)), !seen.contains(a) else { return nil }
            seen.insert(a)
            return a
        }
        top = parts[0].split(separator: ",").compactMap(pick).filter(\.fitsTop).prefix(Self.maxTop).map { $0 }
        list = parts[1].split(separator: ",").compactMap { name -> TrackMenuAction?? in
            if name == "-" { return .some(nil) }
            return pick(name).map { .some($0) }
        }
    }

    init(top: [TrackMenuAction], list: [TrackMenuAction?]) {
        self.top = top
        self.list = list
    }

    var raw: String {
        top.map(\.rawValue).joined(separator: ",") + "|" + list.map { $0?.rawValue ?? "-" }.joined(separator: ",")
    }

    var hidden: [TrackMenuAction] {
        TrackMenuAction.allCases.filter { !top.contains($0) && !list.contains($0) }
    }

    /// Liste à afficher pour un titre : actions possibles seulement, sans trait au début, à la fin ni deux de suite.
    func shownList(_ visible: (TrackMenuAction) -> Bool) -> [TrackMenuAction?] {
        var out: [TrackMenuAction?] = []
        for entry in list {
            if let action = entry {
                if visible(action) { out.append(action) }
            } else if let last = out.last, last != nil {
                out.append(nil)
            }
        }
        if out.last == .some(nil) { out.removeLast() }
        return out
    }
}

/// Réglages › Apparence › Menu des titres : boutons du haut, ordre de la liste, traits, actions masquées.
struct TrackMenuSettingsView: View {
    @AppStorage(TrackMenuLayout.storageKey) private var raw = TrackMenuLayout.standard.raw

    private var layout: TrackMenuLayout { TrackMenuLayout(raw: raw) }

    private func update(_ change: (inout TrackMenuLayout) -> Void) {
        var next = layout
        change(&next)
        raw = next.raw
    }

    var body: some View {
        let layout = layout
        List {
            Section {
                ForEach(layout.top) { action in
                    HStack {
                        SettingLabel(action.title, icon: action.icon)
                        Spacer()
                        rowButton("arrow.down.to.line", tr("Mettre dans la liste")) {
                            update { $0.top.removeAll { $0 == action }; $0.list.insert(action, at: 0) }
                        }
                    }
                }
                .onMove { from, to in update { $0.top.move(fromOffsets: from, toOffset: to) } }
                if layout.top.isEmpty {
                    Text(tr("Aucun")).foregroundStyle(.secondary)
                }
            } header: {
                Text(tr("Boutons du haut"))
            } footer: {
                Text(tr("Côte à côte en haut du menu, %@ au plus.", "\(TrackMenuLayout.maxTop)"))
            }
            Section {
                ForEach(layout.list.indices, id: \.self) { i in
                    if let action = layout.list[i] {
                        HStack {
                            SettingLabel(action.title, icon: action.icon)
                            Spacer()
                            if action.fitsTop {
                                rowButton("arrow.up.to.line", tr("Mettre en haut")) {
                                    update { $0.list.remove(at: i); $0.top.append(action) }
                                }
                                .disabled(layout.top.count >= TrackMenuLayout.maxTop)
                            }
                            rowButton("eye.slash", tr("Masquer")) { update { $0.list.remove(at: i) } }
                        }
                    } else {
                        HStack {
                            Capsule().fill(.secondary.opacity(0.5)).frame(height: 2)
                            rowButton("minus.circle", tr("Retirer le trait")) { update { $0.list.remove(at: i) } }
                        }
                    }
                }
                .onMove { from, to in update { $0.list.move(fromOffsets: from, toOffset: to) } }
                Button { update { $0.list.append(nil) } } label: {
                    SettingLabel(tr("Ajouter un trait"), icon: "plus")
                }
            } header: {
                Text(tr("Menu"))
            } footer: {
                Text(tr("Fais glisser pour changer l'ordre. Les traits séparent les groupes d'actions."))
            }
            if !layout.hidden.isEmpty {
                Section(tr("Masqués")) {
                    ForEach(layout.hidden) { action in
                        Button { update { $0.list.append(action) } } label: {
                            HStack {
                                SettingLabel(action.title, icon: action.icon)
                                Spacer()
                                Image(systemName: "plus.circle.fill").foregroundStyle(.green)
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                }
            }
            Section {
                Button(tr("Rétablir le menu d'origine")) { raw = TrackMenuLayout.standard.raw }
                    .disabled(layout == .standard)
            }
        }
        .environment(\.editMode, .constant(.active))
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .sheetBackground(Theme.accent, strength: 0.3)
        .navigationTitle(tr("Menu des titres"))
        .navigationBarTitleDisplayMode(.inline)
    }

    /// Bouton d'une ligne : sans style, il resterait inactif dans une liste en mode édition.
    private func rowButton(_ icon: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).font(.body.weight(.semibold)).frame(width: 36, height: 30) }
            .buttonStyle(.borderless)
            .accessibilityLabel(label)
    }
}
