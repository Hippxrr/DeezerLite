import SwiftUI

/// Ordre des titres d'une de ses playlists (« … » › Trier par › Réorganiser les titres) : une liste avec des poignées, comme
/// pour l'accueil. Rien ne part chez Deezer avant « OK ».
struct PlaylistOrderView: View {
    /// Un titre et sa place de départ, qui l'identifie : un même titre peut être deux fois dans une playlist.
    private struct Entry: Identifiable {
        let id: Int
        let track: Track
    }

    @Environment(\.dismiss) private var dismiss
    let onDone: ([Track]) -> Void
    /// Copie faite à l'ouverture : la page peut se recharger derrière.
    @State private var entries: [Entry]
    @State private var moved = false

    init(tracks: [Track], onDone: @escaping ([Track]) -> Void) {
        self.onDone = onDone
        _entries = State(initialValue: tracks.enumerated().map { Entry(id: $0.offset, track: $0.element) })
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(entries) { row($0.track) }
                        .onMove { from, to in
                            entries.move(fromOffsets: from, toOffset: to)
                            moved = entries.enumerated().contains { $0.offset != $0.element.id }
                        }
                } header: {
                    Text(tr("Ordre d'origine de la playlist. Fais glisser avec les poignées à droite.")).textCase(nil)
                }
            }
            .environment(\.editMode, .constant(.active))
            .scrollContentBackground(.hidden)
            .sheetBackground(Theme.accent, strength: 0.3)
            .navigationTitle(tr("Réorganiser les titres"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button(tr("Annuler")) { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("OK") {
                        if moved { onDone(entries.map(\.track)) }
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .tint(Theme.accent)
        // Titres déjà déplacés : un glissement vers le bas ne ferme pas la fenêtre en perdant le nouvel ordre.
        .interactiveDismissDisabled(moved)
    }

    private func row(_ track: Track) -> some View {
        HStack(spacing: 12) {
            CoverView(url: track.coverUrl, side: 40, radius: 6)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title).lineLimit(1)
                Text(track.artist).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}
