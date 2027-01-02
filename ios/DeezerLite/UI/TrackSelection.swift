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

    /// Coche tous ces titres ; s'ils le sont déjà tous, les décoche. Pendant une recherche dans la liste, les autres titres
    /// cochés le restent (avant, ils étaient perdus).
    func toggleAll(_ all: Set<Int64>) {
        if all.isSubset(of: ids) { ids.subtract(all) } else { ids.formUnion(all) }
    }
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
                .foregroundStyle(picked ? Theme.accentText : Color.secondary)
                .transition(.move(edge: .leading).combined(with: .opacity))
                .accessibilityAddTraits(picked ? .isSelected : [])
        }
    }
}

/// Nombre de titres cochés, en haut de la page à la place de son nom. Vue à part : cocher un titre ne redessine pas la page.
struct SelectionCount: View {
    let selection: TrackSelection

    var body: some View {
        let count = selection.ids.count
        Text(count == 0 ? tr("Sélectionner") : count == 1 ? tr("1 sélectionné") : tr("%@ sélectionnés", "\(count)"))
            .font(.subheadline.bold()).lineLimit(1)
    }
}

/// Pendant la sélection, une barre d'actions remplace les onglets et le mini-lecteur, à leur image : un seul bloc de verre, le
/// nom sous chaque icône. Celle d'iOS (`bottomBar`) ne fait que des boutons séparés, sans leur nom.
struct SelectionBar: ViewModifier {
    @Environment(Player.self) private var player
    let selection: TrackSelection
    /// Toute la liste de la page, dans l'ordre affiché : les titres cochés partent dans cet ordre. Vide hors sélection.
    let tracks: [Track]
    /// Page des titres aimés : retirer, c'est ne plus aimer (pas de bouton « J'aime »).
    let loved: Bool
    /// Titres aimés ou playlist à soi : retire les titres cochés.
    let onRemove: ((Set<Int64>) -> Void)?
    /// Ce qui se confirme avant d'être fait.
    private enum Ask { case remove, unlike, erase }
    @State private var ask = Ask.remove
    @State private var asking = false
    /// Réglages › Apparence : onglets sans leur nom. Suivi ici aussi.
    @AppStorage("tabLabelsHidden") private var labelsHidden = false

    /// Titres cochés, chacun une fois (il peut être deux fois dans une playlist).
    private var picked: [Track] {
        var left = selection.ids
        return tracks.filter { left.remove($0.id) != nil }
    }

    func body(content: Content) -> some View {
        content
            .toolbar(selection.on ? .hidden : .automatic, for: .tabBar)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if selection.on {
                    HStack(spacing: 0) { actions }
                        .padding(.horizontal, 8)
                        .surface(Capsule(), interactive: false, material: true)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 2)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .alert(askTitle, isPresented: $asking) {
                Button(askButton(selection.ids.count), role: .destructive) {
                    let picked = self.picked
                    switch ask {
                    case .remove: onRemove?(selection.ids)
                    case .unlike: player.setLiked(picked, false)
                    case .erase: player.removeDownloads(picked.map(\.id))
                    }
                    stop()
                }
                Button(tr("Annuler"), role: .cancel) {}
            }
            .onChange(of: selection.on) { _, on in player.selecting = on }
            // Page quittée pendant une sélection (retour, raccourci de l'icône) : le mini-lecteur revient sur les autres pages.
            .onAppear { if selection.on { player.selecting = true } }
            .onDisappear { if selection.on { player.selecting = false } }
    }

    @ViewBuilder
    private var actions: some View {
        let picked = self.picked
        // Sélection mélangée : « Télécharger » et « J'aime » ne font que ce qui manque. Tout est déjà téléchargé (ou aimé) : le
        // bouton fait l'inverse, comme dans le menu d'un titre.
        let allSaved = !picked.isEmpty && picked.allSatisfy { player.downloadedIds.contains($0.id) }
        let allLiked = !picked.isEmpty && picked.allSatisfy { player.lovedIds.contains($0.id) }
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
        if onRemove != nil {
            item(tr("Retirer"), "minus.circle", tint: .red) { confirm(.remove) }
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

    private func item(_ title: String, _ icon: String, tint: Color? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 20, weight: .medium)).foregroundStyle(tint ?? Theme.accentText).frame(height: 24)
                if !labelsHidden {
                    Text(title).font(.caption2.weight(.medium)).foregroundStyle(tint ?? Color.primary).lineLimit(1).minimumScaleFactor(0.7)
                }
            }
            .padding(.horizontal, 2)
            .frame(maxWidth: .infinity)
            .frame(height: labelsHidden ? 50 : 60)
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(title)
        .disabled(selection.ids.isEmpty)
        .opacity(selection.ids.isEmpty ? 0.4 : 1)
    }
}
