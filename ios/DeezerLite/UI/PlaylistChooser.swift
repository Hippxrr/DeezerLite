import PhotosUI
import SwiftUI

/// Appui long sur un titre > « Ajouter à une playlist » : ses playlists, et « Nouvelle playlist » pour en créer une
/// qui contient déjà ce titre. Aussi pour plusieurs titres sélectionnés.
struct PlaylistChooser: View {
    @Environment(Player.self) private var player
    @Environment(\.dismiss) private var dismiss
    let adding: TracksToAdd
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
                            player.addToPlaylist(card, adding.tracks)
                            adding.done()
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                CoverView(url: player.coverURL(card), side: 44, radius: Theme.cover)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(card.title).lineLimit(1)
                                    if !card.subtitle.isEmpty {
                                        Text(trCard(card.subtitle)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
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
            .newPlaylistPrompt(isPresented: $naming, name: $name) { title, isPublic, cover in
                Task {
                    guard await player.createPlaylist(title, public: isPublic, with: adding.tracks, cover: cover) else { return }
                    adding.done()
                    dismiss()
                }
            }
        }
        .task { await player.loadLibrary(0, force: false) }
        .toastOverlay() // création refusée : avant, le message restait caché sous cette fenêtre
    }
}

/// Feuille de création d'une playlist : nom, privée ou publique, et sa pochette (facultative, envoyée chez Deezer).
private struct NewPlaylistSheet: View {
    @Environment(Player.self) private var player
    @Environment(\.dismiss) private var dismiss
    @Binding var name: String
    let create: (String, Bool, Data?) -> Void
    @State private var isPublic = false
    @FocusState private var focused: Bool
    /// Pochette choisie, déjà cadrée (JPEG), et son aperçu (décodé une fois, pas à chaque lettre tapée).
    @State private var cover: Data?
    @State private var preview: UIImage?
    @State private var photo: PhotosPickerItem?
    /// Photo en cours de lecture (elle peut venir d'iCloud) : pas de création avant. Avant, la playlist était créée sans elle.
    @State private var loadingPhoto: PhotosPickerItem?
    @State private var crop: CropRequest?

    private struct CropRequest: Identifiable {
        let id = UUID()
        let image: UIImage
    }

    private var valid: Bool { !name.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        NavigationStack {
            Form {
                TextField(tr("Nom de la playlist"), text: $name)
                    .focused($focused)
                    .submitLabel(.done)
                    .onSubmit { if valid, loadingPhoto == nil { done() } }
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
                // Comme « Changer la pochette… » d'une playlist (photo cadrée à la main) : avant, possible seulement après
                // la création.
                Section(tr("Pochette")) {
                    HStack(spacing: 14) {
                        Group {
                            if let preview {
                                Image(uiImage: preview).resizable().scaledToFill()
                            } else {
                                Image(systemName: "music.note.list")
                                    .font(.title2)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                    .background(Color.secondary.opacity(0.15))
                            }
                        }
                        .frame(width: 56, height: 56)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.cover, style: .continuous))
                        PhotosPicker(selection: $photo, matching: .images) {
                            Text(tr("Choisir la pochette…")).foregroundStyle(Theme.accentText)
                        }
                    }
                    if preview != nil {
                        Button(tr("Retirer"), role: .destructive) {
                            cover = nil
                            preview = nil
                        }
                    }
                }
            }
            .navigationTitle(tr("Nouvelle playlist"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(tr("Annuler")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button(tr("Créer")) { done() }.disabled(!valid || loadingPhoto != nil) }
            }
            .onAppear { focused = true }
        }
        .tint(Theme.accent)
        .onChange(of: photo) { _, item in
            guard let item else { return }
            photo = nil
            loadingPhoto = item
            Task {
                // Photo introuvable (iCloud sans réseau…) : dit. Avant, il ne se passait rien.
                let data = try? await item.loadTransferable(type: Data.self)
                let image = await Task.detached(priority: .userInitiated) { data.flatMap { CoverCropView.load($0) } }.value
                guard loadingPhoto == item else { return } // une autre choisie entre-temps
                loadingPhoto = nil
                guard let image else { player.showToast(tr("Image illisible : choisis une autre photo."), seconds: 4); return }
                crop = CropRequest(image: image)
            }
        }
        .fullScreenCover(item: $crop) { c in
            CoverCropView(image: c.image) { data in
                cover = data
                preview = UIImage(data: data)
            }
        }
        .toastOverlay()
    }

    private func done() {
        create(name, isPublic, cover)
        dismiss()
    }
}

/// « Renommer… » et « Supprimer la playlist » dans l'appui long sur une de ses playlists (fenêtres : voir `PlaylistRename`
/// et RootView).
struct OwnPlaylistMenu: View {
    @Environment(Player.self) private var player
    let card: Card

    var body: some View {
        if card.kind == "playlist" && card.owned {
            Button { player.renamingPlaylist = card } label: { Label(tr("Renommer…"), systemImage: "pencil") }
            Button(role: .destructive) { player.deletingPlaylist = card } label: {
                Label(tr("Supprimer la playlist"), systemImage: "trash")
            }
        }
    }
}

/// Fenêtre « Renommer » d'une de ses playlists.
struct PlaylistRename: ViewModifier {
    @Environment(Player.self) private var player
    @State private var name = ""

    func body(content: Content) -> some View {
        content
            .onChange(of: player.renamingPlaylist?.id) { if let card = player.renamingPlaylist { name = card.title } }
            .alert(tr("Renommer"), isPresented: Binding(get: { player.renamingPlaylist != nil }, set: { if !$0 { player.renamingPlaylist = nil } }),
                   presenting: player.renamingPlaylist) { card in
                TextField(card.title, text: $name)
                Button(tr("Annuler"), role: .cancel) {}
                Button("OK") { Task { await player.renamePlaylist(card, name) } }
            }
    }
}

extension View {
    /// Fenêtre « Nouvelle playlist » : un nom, puis « Créer ».
    /// Nouvelle playlist : son nom et sa visibilité (privée par défaut). Avant, une alerte avec le nom seulement (toujours
    /// privée).
    func newPlaylistPrompt(isPresented: Binding<Bool>, name: Binding<String>, create: @escaping (String, Bool, Data?) -> Void) -> some View {
        sheet(isPresented: isPresented) {
            // Grande aussi : la pochette ne tient plus dans la moitié de l'écran.
            NewPlaylistSheet(name: name, create: create)
                .presentationDetents([.medium, .large])
        }
    }
}
