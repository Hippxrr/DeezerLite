import SwiftUI

/// Appui long sur un titre > « Ajouter à une playlist » : ses playlists, et « Nouvelle playlist » pour en créer une
/// qui contient déjà ce titre.
struct PlaylistChooser: View {
    @Environment(Player.self) private var player
    @Environment(\.dismiss) private var dismiss
    let track: Track
    @State private var naming = false
    @State private var name = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button { name = ""; naming = true } label: {
                        Label(tr("Nouvelle playlist"), systemImage: "plus")
                    }
                }
                Section(tr("Mes playlists")) {
                    if player.library[0] == nil, player.loadFailed.contains("library0") {
                        Button(tr("Réessayer")) { Task { await player.loadLibrary(0, force: true) } }
                    } else if player.library[0] == nil {
                        ProgressView().frame(maxWidth: .infinity)
                    } else if player.ownedPlaylists.isEmpty {
                        Text(tr("Tu n'as pas encore créé de playlist.")).foregroundStyle(.secondary)
                    }
                    ForEach(player.ownedPlaylists, id: \.id) { card in
                        Button {
                            player.addToPlaylist(card, track)
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                CoverView(url: player.coverURL(card), side: 44, radius: 6)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(card.title).lineLimit(1)
                                    if !card.subtitle.isEmpty {
                                        Text(card.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                }
            }
            .navigationTitle(tr("Ajouter à une playlist"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(tr("Annuler")) { dismiss() } }
            }
            .newPlaylistPrompt(isPresented: $naming, name: $name) { title, isPublic in
                Task { if await player.createPlaylist(title, public: isPublic, with: [track]) { dismiss() } }
            }
        }
        .task { await player.loadLibrary(0, force: false) }
    }
}

/// Feuille de création d'une playlist : nom, puis privée ou publique.
private struct NewPlaylistSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var name: String
    let create: (String, Bool) -> Void
    @State private var isPublic = false
    @FocusState private var focused: Bool

    private var valid: Bool { !name.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        NavigationStack {
            Form {
                TextField(tr("Nom de la playlist"), text: $name)
                    .focused($focused)
                    .submitLabel(.done)
                    .onSubmit { if valid { done() } }
                Section {
                    Picker(tr("Visibilité"), selection: $isPublic) {
                        Label(tr("Privée"), systemImage: "lock").tag(false)
                        Label(tr("Publique"), systemImage: "globe").tag(true)
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } footer: {
                    Text(isPublic ? tr("Tout le monde peut l'ouvrir avec son lien.") : tr("Visible par toi seulement."))
                }
            }
            .navigationTitle(tr("Nouvelle playlist"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(tr("Annuler")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button(tr("Créer")) { done() }.disabled(!valid) }
            }
            .onAppear { focused = true }
        }
        .tint(Theme.accent)
    }

    private func done() {
        create(name, isPublic)
        dismiss()
    }
}

/// « Supprimer la playlist » dans l'appui long sur une de ses playlists (confirmation demandée ensuite, voir RootView).
struct DeletePlaylistMenu: View {
    @Environment(Player.self) private var player
    let card: Card

    var body: some View {
        if card.kind == "playlist" && card.owned {
            Button(role: .destructive) { player.deletingPlaylist = card } label: {
                Label(tr("Supprimer la playlist"), systemImage: "trash")
            }
        }
    }
}

extension View {
    /// Fenêtre « Nouvelle playlist » : un nom, puis « Créer ».
    /// Nouvelle playlist : son nom et sa visibilité (privée par défaut). Avant, une alerte avec le nom seulement (toujours
    /// privée).
    func newPlaylistPrompt(isPresented: Binding<Bool>, name: Binding<String>, create: @escaping (String, Bool) -> Void) -> some View {
        sheet(isPresented: isPresented) {
            NewPlaylistSheet(name: name, create: create)
                .presentationDetents([.medium])
        }
    }
}
