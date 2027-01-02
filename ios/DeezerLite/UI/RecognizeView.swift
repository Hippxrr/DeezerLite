import SwiftUI

/// Fenêtre « Reconnaître une musique », ouverte depuis la Recherche ou un raccourci de l'icône.
struct RecognizeSheet: ViewModifier {
    @Environment(Player.self) private var player
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: Binding(get: { player.recognizing }, set: { player.recognizing = $0 })) {
                RecognizeView().environment(player).presentationDetents([.fraction(0.75), .large])
            }
            // Lu ici : iOS ne transmet pas la phase à ce qu'il présente. App quittée : le micro ne reste pas allumé.
            .onChange(of: phase) { _, now in if now == .background { Microphone.stop() } }
    }
}

/// Écoute la musique jouée autour du téléphone et la retrouve sur Deezer. Essais après 4, 8 et 12 s : trois demandes au plus
/// (Shazam refuse les rafales). Le son ne quitte pas le téléphone, seule son empreinte est envoyée (voir `recognize.rs`).
private struct RecognizeView: View {
    private enum Step {
        case listening
        case found(Track)
        /// Reconnue, mais pas trouvée (ou plus disponible) chez Deezer.
        case named(title: String, artist: String)
        case nothing
        case failed(String)
        case denied
    }

    @Environment(Player.self) private var player
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var step = Step.listening
    /// Change : nouvelle écoute.
    @State private var round = 0
    /// Musique mise en pause pour écouter : relancée à la fermeture, sauf si autre chose a été lancé.
    @State private var paused = false
    /// Fenêtre des playlists posée sur celle-ci : celle de l'app resterait cachée dessous.
    @State private var adding: TracksToAdd?
    /// Titre absent de Deezer : son image est enregistrée dans Photos, ou en train de l'être (une seule fois par écoute).
    @State private var saved = false

    private static let pieceBytes = 4 * 16_000 * 2 // 4 s de son
    private static let tries = 3

    var body: some View {
        NavigationStack {
            content
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .sheetBackground()
                .navigationTitle(tr("Reconnaître une musique"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button(tr("Fermer")) { dismiss() } }
                }
        }
        .tint(Theme.accent)
        .toastOverlay()
        .sheet(item: $adding) { PlaylistChooser(adding: $0).environment(player).presentationDetents([.medium, .large]) }
        .task(id: round) { await listen() }
        .onDisappear {
            Microphone.stop()
            // Session Deezer expirée entre-temps : plus rien à relancer (le son d'une autre app serait coupé pour rien).
            if paused, player.hasTrack, !player.isPlaying, !player.loading { player.resume() }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch step {
        case .listening:
            VStack(spacing: 24) {
                Image(systemName: "waveform")
                    .font(.system(size: 64, weight: .semibold))
                    .foregroundStyle(Theme.accentText)
                    .symbolEffect(.variableColor.iterative, options: .repeating)
                    .frame(width: 150, height: 150)
                    .surface(Circle(), interactive: false)
                Text(tr("J'écoute…")).font(.title3.weight(.semibold))
                Text(tr("Approche l'iPhone de la musique. Fredonner ne marche pas."))
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        case .found(let track):
            RecognizedTrack(track: track, onPlay: {
                paused = false
                player.play([track], at: 0, thenMix: true)
                dismiss()
            }, onAdd: { adding = TracksToAdd(tracks: [track]) }, onAlbum: {
                dismiss()
                player.requestedRoute = track.albumRoute
            }, onRetry: { round += 1 })
        case .named(let title, let artist):
            VStack(spacing: 20) {
                label("music.note", title, "\(artist)\n\n\(tr("Introuvable sur Deezer."))")
                // Gardé nulle part ailleurs : fenêtre fermée, son nom serait perdu.
                Button { save(title, artist) } label: {
                    Label(saved ? tr("Enregistré") : tr("Enregistrer dans Photos"), systemImage: saved ? "checkmark" : "square.and.arrow.down")
                }
                .buttonStyle(.borderedProminent)
                .disabled(saved)
                Button(tr("Écouter encore")) { round += 1 }.font(.subheadline).tint(Theme.accentText)
            }
        case .nothing:
            message("questionmark", tr("Musique non reconnue"), tr("Rapproche l'iPhone du son, ou essaie à un autre moment du morceau."))
        case .failed(let text):
            message("exclamationmark.triangle", tr("Impossible de reconnaître"), text)
        case .denied:
            VStack(spacing: 20) {
                label("mic.slash", tr("Micro non autorisé"), tr("Autorise le micro pour Deezer dans les réglages de l'iPhone."))
                Button(tr("Ouvrir les réglages")) {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
                .buttonStyle(.bordered).tint(Theme.accentText)
            }
        }
    }

    private func label(_ icon: String, _ title: String, _ text: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 44)).foregroundStyle(.secondary)
            Text(title).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
            Text(text).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
    }

    private func message(_ icon: String, _ title: String, _ text: String) -> some View {
        VStack(spacing: 20) {
            label(icon, title, text)
            Button(tr("Réessayer")) { round += 1 }.buttonStyle(.bordered).tint(Theme.accentText)
        }
    }

    private func save(_ title: String, _ artist: String) {
        let renderer = ImageRenderer(content: UnknownSongCard(title: title, artist: artist, accent: Theme.accent))
        renderer.scale = 3
        guard let image = renderer.uiImage else { return player.showToast(tr("Enregistrement impossible"), seconds: 3) }
        saved = true
        let mine = round
        Task {
            let done = await player.saveToPhotos(image, done: tr("Enregistré dans Photos"))
            if round == mine { saved = done } // refusé : le bouton revient
        }
    }

    private func listen() async {
        step = .listening
        saved = false
        guard let core = player.core else { return }
        if player.isPlaying || player.loading {
            paused = true
            player.pause()
        }
        do {
            let sound = try await Microphone.listen()
            // Annulée : la fenêtre a déjà coupé le micro, et une nouvelle écoute l'utilise peut-être.
            defer { if !Task.isCancelled { Microphone.stop() } }
            var heard = Data()
            var done = 0
            for await piece in sound {
                heard.append(piece)
                guard heard.count >= (done + 1) * Self.pieceBytes else { continue }
                // App quittée ou musique relancée pendant l'écoute : plus personne n'attend la réponse, rien n'est demandé.
                if player.isPlaying || player.loading || UIApplication.shared.applicationState == .background { break }
                done += 1
                let last = done == Self.tries
                if last { Microphone.stop() } // plus rien à écouter pendant la réponse
                let found = try await core.recognize(pcm: heard, last: last)
                guard !Task.isCancelled else { return }
                if let found {
                    show(found)
                    return
                }
                if last { break }
            }
            if !Task.isCancelled { step = .nothing }
        } catch {
            guard !Task.isCancelled else { return }
            switch error {
            case Microphone.Failure.denied: step = .denied
            case Microphone.Failure.unavailable: step = .failed(tr("Le micro est déjà utilisé, par un appel peut-être."))
            case CoreError.SessionExpired: step = .failed(player.describe(error)) // ramène à l'écran de connexion
            case CoreError.Busy: step = .failed(tr("Trop de recherches à la suite. Réessaie dans quelques minutes."))
            default: step = .failed(player.describe(error))
            }
        }
    }

    private func show(_ found: Recognized) {
        withAnimation(.easeOut(duration: 0.2)) {
            // Au catalogue mais retiré, et pas téléchargé : comme absent. Avant, « Lecture » restait grisé, sans rien à enregistrer.
            if let track = found.track, !player.blocked(track) {
                step = .found(track)
                player.remember(.track(track)) // retrouvée plus tard dans les récents de la Recherche
            } else {
                step = .named(title: found.title, artist: found.artist)
            }
        }
    }
}

/// Image d'un titre reconnu mais absent de Deezer, pour le retrouver plus tard : 1080 × 1080.
private struct UnknownSongCard: View {
    let title: String
    let artist: String
    let accent: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: "music.note").font(.system(size: 44, weight: .semibold)).foregroundStyle(accent)
            Spacer(minLength: 12)
            Text(title).font(.system(size: 34, weight: .bold)).lineLimit(4).minimumScaleFactor(0.5)
            Text(artist).font(.system(size: 21, weight: .semibold)).opacity(0.8).lineLimit(2).minimumScaleFactor(0.6)
            Spacer(minLength: 12)
            Text(tr("Reconnue le %@", Date().formatted(.dateTime.day().month(.wide).year().locale(LanguageStore.shared.locale))))
            Text(tr("Introuvable sur Deezer."))
        }
        .font(.system(size: 14, weight: .medium))
        .foregroundStyle(.white)
        .padding(30)
        .frame(width: 360, height: 360, alignment: .topLeading)
        .background(Color(white: 0.07))
        .environment(\.colorScheme, .dark) // fond toujours sombre : la couleur du thème aussi dans sa version sombre
    }
}

/// Titre reconnu : pochette, lecture, et les actions habituelles.
private struct RecognizedTrack: View {
    @Environment(Player.self) private var player
    let track: Track
    let onPlay: () -> Void
    let onAdd: () -> Void
    let onAlbum: () -> Void
    let onRetry: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            CoverView(url: track.coverUrl, side: 190, radius: Theme.radius)
            VStack(spacing: 4) {
                Text(track.title).font(.title3.weight(.semibold)).lineLimit(2).multilineTextAlignment(.center)
                Text(track.artist).foregroundStyle(.secondary).lineLimit(1)
            }
            Button(action: onPlay) {
                Label(tr("Lecture"), systemImage: "play.fill")
                    .font(.headline)
                    .foregroundStyle(Theme.onAccent)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(Theme.accent, in: RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
            }
            .buttonStyle(.pressable)
            .disabled(player.blocked(track))
            .opacity(player.blocked(track) ? 0.4 : 1)
            actions
            Button(tr("Écouter encore"), action: onRetry).font(.subheadline)
        }
    }

    private var actions: some View {
        let liked = player.lovedIds.contains(track.id)
        let downloaded = player.downloadedIds.contains(track.id)
        let state = player.downloadStates[track.id]?.state
        let waiting = state == .queued || state == .downloading
        return HStack(alignment: .top, spacing: 0) {
            item(liked ? tr("Aimé") : tr("J'aime"), liked ? "heart.fill" : "heart") { player.setLiked(track, !liked) }
            item(tr("Playlist"), "text.badge.plus", action: onAdd)
            item(downloaded ? tr("Téléchargé") : waiting ? tr("En attente") : tr("Télécharger"),
                 downloaded ? "checkmark.circle.fill" : "arrow.down.circle") { player.download([track], alone: true) }
                .disabled(downloaded || waiting || track.unavailable)
            if track.albumId != 0 { item(tr("Album"), "square.stack", action: onAlbum) }
        }
    }

    private func item(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 20)).frame(height: 24)
                Text(title).font(.caption2).lineLimit(1).minimumScaleFactor(0.7)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .foregroundStyle(.primary)
    }
}
