import SwiftUI

/// Sélection de plusieurs titres d'une page (« … » › Sélectionner). Lue par les lignes elles-mêmes : cocher un titre ne refait
/// pas la liste.
@Observable
final class TrackSelection {
    private(set) var on = false
    private(set) var ids: Set<Int64> = []

    func start() { on = true }

    func stop() {
        on = false
        ids = []
    }

    func toggle(_ id: Int64) {
        if ids.remove(id) == nil { ids.insert(id) }
    }

    /// Tous ces titres ; s'ils le sont déjà tous, plus aucun.
    func toggleAll(_ all: Set<Int64>) { ids = all.isSubset(of: ids) ? [] : all }
}

/// Rond à cocher devant un titre, pendant la sélection.
struct SelectionMark: View {
    let selection: TrackSelection
    let id: Int64

    var body: some View {
        if selection.on {
            let picked = selection.ids.contains(id)
            Image(systemName: picked ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(picked ? Theme.accent : Color.secondary)
                .transition(.move(edge: .leading).combined(with: .opacity))
                .accessibilityAddTraits(picked ? .isSelected : [])
        }
    }
}

/// Barre du bas pendant la sélection : le nombre de titres cochés et ce qu'on peut en faire.
struct SelectionBar: View {
    @Environment(Player.self) private var player
    let selection: TrackSelection
    /// Toute la liste de la page, dans l'ordre affiché : les titres cochés partent dans cet ordre.
    let tracks: [Track]
    /// Page des titres aimés : retirer, c'est ne plus aimer (pas de bouton « J'aime »).
    let loved: Bool
    /// Titres aimés ou playlist à soi : retire les titres cochés.
    let onRemove: ((Set<Int64>) -> Void)?
    /// Ce qui se confirme avant d'être fait.
    private enum Ask { case remove, unlike, erase }
    @State private var ask = Ask.remove
    @State private var asking = false

    /// Titres cochés, chacun une fois (il peut être deux fois dans une playlist).
    private var picked: [Track] {
        var left = selection.ids
        return tracks.filter { left.remove($0.id) != nil }
    }

    var body: some View {
        let count = selection.ids.count
        let picked = self.picked
        // Sélection mélangée : « Télécharger » et « J'aime » ne font que ce qui manque. Tout est déjà téléchargé (ou aimé) : le
        // bouton fait l'inverse, comme dans le menu d'un titre.
        let allSaved = !picked.isEmpty && picked.allSatisfy { player.downloadedIds.contains($0.id) }
        let allLiked = !picked.isEmpty && picked.allSatisfy { player.lovedIds.contains($0.id) }
        VStack(spacing: 10) {
            Text(count == 0 ? tr("Touche les titres à sélectionner")
                 : count == 1 ? tr("1 titre sélectionné") : tr("%@ titres sélectionnés", "\(count)"))
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 0) {
                item(tr("Lire ensuite"), "text.line.first.and.arrowtriangle.forward") {
                    player.queueAdd(picked, next: true)
                    stop()
                }
                // Sélection gardée si la fenêtre est fermée sans choisir de playlist.
                item(tr("Playlist"), "text.badge.plus") { player.playlistTracks = TracksToAdd(tracks: picked, done: { stop() }) }
                if allSaved {
                    item(tr("Supprimer"), "trash", tint: .red) { confirm(.erase) }
                } else {
                    item(tr("Télécharger"), "arrow.down.circle") {
                        player.download(picked, alone: true)
                        stop()
                    }
                }
                if !loved {
                    if allLiked {
                        item(tr("Je n'aime plus"), "heart.slash") { confirm(.unlike) }
                    } else {
                        item(tr("J'aime"), "heart") {
                            player.setLiked(picked, true)
                            stop()
                        }
                    }
                }
                if onRemove != nil { item(tr("Retirer"), "minus.circle", tint: .red) { confirm(.remove) } }
            }
            .disabled(count == 0)
            .opacity(count == 0 ? 0.4 : 1)
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 6)
        .surface(RoundedRectangle(cornerRadius: 22, style: .continuous), interactive: false, material: true)
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .confirmationDialog(askTitle, isPresented: $asking, titleVisibility: .visible) {
            Button(askButton(count), role: .destructive) {
                switch ask {
                case .remove: onRemove?(selection.ids)
                case .unlike: player.setLiked(picked, false)
                case .erase: player.removeDownloads(picked.map(\.id))
                }
                stop()
            }
        }
    }

    private var askTitle: String {
        switch ask {
        case .remove: loved ? tr("Retirer des titres aimés") : tr("Retirer de la playlist")
        case .unlike: tr("Retirer des titres aimés")
        case .erase: tr("Supprimer le téléchargement ?")
        }
    }

    private func askButton(_ count: Int) -> String {
        if ask == .erase { return count == 1 ? tr("Supprimer 1 téléchargement") : tr("Supprimer %@ téléchargements", "\(count)") }
        return count == 1 ? tr("Retirer 1 titre") : tr("Retirer %@ titres", "\(count)")
    }

    private func confirm(_ what: Ask) {
        ask = what
        asking = true
    }

    private func stop() { withAnimation(.snappy) { selection.stop() } }

    private func item(_ title: String, _ icon: String, tint: Color = .primary, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 20)).frame(height: 24)
                Text(title).font(.caption2).lineLimit(1).minimumScaleFactor(0.7)
            }
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
    }
}
