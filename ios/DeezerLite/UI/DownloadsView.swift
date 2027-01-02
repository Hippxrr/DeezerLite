import SwiftUI

struct DownloadsView: View {
    @Environment(Player.self) private var player
    @Environment(\.openRoute) private var openRoute
    @State private var confirmClear = false
    /// Appuis sur « Aléatoire » : l'icône joue son animation.
    @State private var shuffleTaps = false

    private var isEmpty: Bool {
        // Titres sans liste compris (playlist supprimée, mise à jour en cours…). Avant, « Aucun téléchargement » alors que des Go
        // étaient occupés, sans moyen de les effacer.
        player.downloadCollections.isEmpty && player.downloadedIds.isEmpty
    }

    /// Nom affiché dans la file (« de Téléchargements »).
    private var source: PlayFrom { PlayFrom(kind: "downloads", id: 0, title: tr("Téléchargements")) }

    private var storage: String {
        fileSize(player.downloadBytes)
    }

    /// Titres téléchargés un par un dans une liste d'iOS (voir `TrackList`), sous le reste de la page.
    var body: some View {
        // Tirer pour actualiser : listes des téléchargements relues.
        TrackList(key: "downloads", tracks: player.downloads, list: player.downloads,
                  onRefresh: { await player.refreshDownloadsInBackground() }) {
            content
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, player.downloads.isEmpty ? 0 : 11)
        }
        .environment(\.playFrom, source)
        .alert(tr("Effacer tous les téléchargements ?"), isPresented: $confirmClear) {
            Button(tr("Tout effacer"), role: .destructive) { player.clearDownloads() }
            Button(tr("Annuler"), role: .cancel) {}
        } message: {
            Text(tr("Les fichiers audio et leurs pochettes seront supprimés de ce téléphone."))
        }
    }

    /// Haut de la page : téléchargements en cours, puis un résumé (titres et place prise) avec ses actions, les playlists et
    /// albums en rangée de pochettes, et le titre de la liste. Avant : « Sur ce téléphone », une liste de playlists et deux
    /// gros boutons « Lecture » et « Aléatoire ».
    private var content: some View {
        VStack(alignment: .leading, spacing: 22) {
            // Parties qui suivent la progression des téléchargements : à part, seules redessinées à chaque mise à jour
            // (avant, toute la page, liste des titres téléchargés comprise, l'était plusieurs fois par seconde).
            DownloadActivity()
            if isEmpty {
                DownloadsEmptyNote()
            } else {
                summary
                if !player.downloadCollections.isEmpty { collections }
                if !player.downloads.isEmpty { tracksHeader }
            }
        }
    }

    /// Tout ce qui est sur le téléphone (titres seuls, playlists et albums) et la place prise ; tout effacer.
    private var summary: some View {
        HStack(spacing: 18) {
            VStack(alignment: .leading, spacing: 2) {
                let count = player.downloadedIds.count
                Text(count == 1 ? tr("1 titre") : tr("%@ titres", "\(count)")).font(.headline)
                Text(storage).font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button { confirmClear = true } label: {
                Image(systemName: "trash").font(.system(size: 20)).foregroundStyle(.red).frame(width: 40, height: 40).contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(tr("Effacer tous les téléchargements"))
        }
    }

    /// Titre de la liste des titres téléchargés un par un, avec aléatoire et lecture : ils jouent cette liste-là. Avant, ces
    /// boutons étaient à côté du total de la page (playlists et albums compris), qu'ils ne jouaient pas.
    private var tracksHeader: some View {
        HStack(spacing: 18) {
            Text(tr("Titres")).font(.title3.weight(.semibold))
            Spacer(minLength: 0)
            Button {
                shuffleTaps.toggle()
                if !player.shuffle { player.toggleShuffle() }
                player.play(player.downloads, at: Int.random(in: player.downloads.indices), from: source)
            } label: {
                ShuffleIcon(on: shuffleTaps).foregroundStyle(Color.primary).frame(width: 40, height: 40).contentShape(Rectangle())
            }
            .accessibilityLabel(tr("Aléatoire"))
            Button { player.play(player.downloads, at: 0, from: source) } label: {
                // Blanc et sans rond, comme l'aléatoire à côté et les icônes des playlists.
                Image(systemName: "play.fill").font(.system(size: 22)).foregroundStyle(Color.primary).frame(width: 40, height: 40).contentShape(Rectangle())
            }
            .accessibilityLabel(tr("Lecture"))
        }
        .buttonStyle(.pressable)
    }

    /// Playlists et albums téléchargés : une rangée de pochettes, avec le nombre de titres disponibles.
    private var collections: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(tr("Playlists et albums")).font(.title3.weight(.semibold))
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(player.downloadCollections, id: \.key) { collection in
                        Button { openRoute(route(collection)) } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                CardArt(card: card(collection), side: 132)
                                Text(title(collection)).font(.subheadline.weight(.semibold)).lineLimit(1)
                                Text(collection.total == 1 ? tr("%@/1 titre", "\(collection.downloaded)") : tr("%@/%@ titres", "\(collection.downloaded)", "\(collection.total)"))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            .frame(width: 132, alignment: .leading)
                        }
                        .buttonStyle(.pressable)
                        .contextMenu {
                            // Confirmé avant, comme depuis la carte de la collection (avant, supprimé dès l'appui). Poubelle
                            // rouge : iOS la teintait sinon à la couleur de l'app.
                            Button(role: .destructive) {
                                let name = title(collection)
                                player.downloadAsk = DownloadAsk(remove: true, title: name) { [player] in player.removeDownloadCollection(collection) }
                            } label: {
                                Label { Text(tr("Supprimer le téléchargement")) } icon: {
                                    Image(uiImage: (UIImage(systemName: "trash") ?? UIImage()).withTintColor(.systemRed, renderingMode: .alwaysOriginal))
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
            // Rangée bord à bord, comme celles de l'accueil.
            .padding(.horizontal, -16)
        }
    }

    /// Nom actuel dans la bibliothèque (playlist renommée sur Deezer…), sinon celui gardé au téléchargement.
    private func title(_ collection: DownloadCollection) -> String {
        if collection.kind == "loved" { return player.lovedTitle }
        let tab = collection.kind == "album" ? 1 : 0
        return player.library[tab]?.first { $0.kind == collection.kind && $0.id == collection.id }?.title ?? collection.title
    }

    private func route(_ collection: DownloadCollection) -> Route {
        if collection.kind == "loved" { return .loved }
        return .detail(kind: collection.kind, id: collection.id, title: title(collection))
    }

    private func card(_ collection: DownloadCollection) -> Card {
        Card(kind: collection.kind, id: collection.id, title: title(collection),
             subtitle: collection.subtitle, coverUrl: collection.coverUrl,
             owned: collection.owned, key: "")
    }
}

/// En-tête des téléchargements en cours, leurs lignes et les échecs : seule partie de la page qui suit la progression.
private struct DownloadActivity: View {
    @Environment(Player.self) private var player
    /// Lignes affichées au plus dans « Téléchargements en cours ».
    private static let maxActiveRows = 6

    /// Téléchargements en cours d'abord, puis échecs, dans l'ordre de la file : les lignes ne changent plus de place
    /// à chaque mise à jour, et des échecs ne cachent plus les téléchargements qui avancent.
    private var active: [DownloadUpdate] {
        let states = player.downloadStates
        let visible = states.values.filter { $0.state != .queued }
        // Rang dans la file des seules lignes visibles (quelques-unes). Avant, un dictionnaire de toute la file (des milliers
        // de titres) était refait à chaque progression, plusieurs fois par seconde.
        var wanted = Set(visible.map(\.id))
        var rank: [Int64: Int] = [:]
        for (i, id) in player.downloadQueueOrder.enumerated() {
            if wanted.remove(id) != nil { rank[id] = i }
            if wanted.isEmpty { break }
        }
        let sorted = visible.sorted { a, b in
            let pa = a.state == .downloading ? 0 : 1
            let pb = b.state == .downloading ? 0 : 1
            if pa != pb { return pa < pb }
            let ra = rank[a.id] ?? Int.max, rb = rank[b.id] ?? Int.max
            return ra != rb ? ra < rb : a.id < b.id
        }
        return Array(sorted.prefix(Self.maxActiveRows))
    }

    private var queuedCount: Int {
        player.downloadStates.values.reduce(into: 0) { count, update in
            if update.state == .queued { count += 1 }
        }
    }

    private var failedCount: Int {
        player.downloadStates.values.reduce(into: 0) { count, update in
            if update.state == .failed { count += 1 }
        }
    }

    var body: some View {
        // Calculés une fois par rendu (avant, chacun 2 à 3 fois, à chaque progression d'un téléchargement).
        let queued = queuedCount, failures = failedCount, rows = active
        let busy = queued > 0 || player.downloadStates.values.contains { $0.state == .downloading }
        if busy {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(player.downloadPause == nil ? tr("Téléchargements en cours") : tr("Téléchargements en pause")).font(.title3.weight(.semibold))
                    if queued > 0 {
                        Text(tr("%@ en attente", "\(queued)")).font(.subheadline).foregroundStyle(.secondary)
                    }
                    if let pause = player.downloadPause {
                        Text(reason(pause)).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button(role: .destructive) { player.cancelAllDownloads() } label: {
                    Label(tr("Tout arrêter"), systemImage: "stop.fill")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.bordered)
            }
        } else if failures > 0 {
            Text(tr("Téléchargements en échec")).font(.title3.weight(.semibold))
        }

        if !rows.isEmpty {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(rows, id: \.id) { update in
                    activeRow(update)
                }
            }
        }

        if failures > 0 {
            HStack {
                Text(failures == 1 ? tr("1 échec") : tr("%@ échecs", "\(failures)"))
                    .font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                Button(tr("Tout réessayer")) { retryFailed() }
                    .font(.subheadline.weight(.semibold))
                Button(tr("Effacer"), role: .destructive) { player.clearFailedDownloads() }
                    .font(.subheadline.weight(.semibold))
            }
        }

    }

    private func reason(_ pause: DownloadPause) -> String {
        switch pause {
        case .wifi: tr("Attend le Wi-Fi (réglage « Wi-Fi seulement »)")
        case .space: tr("Plus assez de place sur l'iPhone")
        case .offline: tr("Attend le retour du réseau")
        case .server: tr("Deezer ne répond pas, nouvel essai bientôt")
        }
    }

    private func retryFailed() {
        let tracks = player.downloadStates.values
            .filter { $0.state == .failed }
            .compactMap { player.downloadTracks[$0.id] }
        if !tracks.isEmpty { player.download(tracks) }
    }

    @ViewBuilder
    private func activeRow(_ update: DownloadUpdate) -> some View {
        let track = player.downloadTracks[update.id]
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(track?.title ?? tr("Titre")).font(.body.weight(.medium)).lineLimit(1)
                    Text(track?.artist ?? "").font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Text(label(update)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                if update.state == .queued || update.state == .downloading {
                    Button { player.cancelDownload(update.id) } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            // Zone d'appui de 44 points, la taille minimale recommandée par Apple (l'icône seule en faisait ~17).
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(tr("Annuler le téléchargement"))
                } else if update.state == .failed {
                    if let track {
                        Button(tr("Réessayer")) { player.download([track]) }
                            .font(.caption.weight(.semibold))
                    }
                    Button { player.cancelDownload(update.id) } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            // Zone d'appui de 44 points, la taille minimale recommandée par Apple (l'icône seule en faisait ~17).
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(tr("Retirer de la liste"))
                }
            }
            if update.state == .downloading {
                ProgressView(value: update.progress).tint(Theme.accent)
            } else if let error = update.error {
                Text(error).font(.caption).foregroundStyle(.red).lineLimit(2)
            }
        }
        .padding(12)
        .surface(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous), interactive: false)
    }

    private func label(_ update: DownloadUpdate) -> String {
        switch update.state {
        case .queued: tr("En attente")
        case .downloading: percent(Int(update.progress * 100))
        case .failed: tr("Échec")
        case .complete, .cancelled: ""
        }
    }
}

/// Page vide : rien de téléchargé (ou seulement en cours).
private struct DownloadsEmptyNote: View {
    @Environment(Player.self) private var player

    private var hasActivity: Bool {
        player.downloadStates.values.contains { $0.state == .queued || $0.state == .downloading }
    }

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "arrow.down.circle")
                .font(.system(size: 38))
                .foregroundStyle(Theme.accentText)
            Text(hasActivity ? tr("Les titres terminés apparaîtront ici") : tr("Aucun téléchargement"))
                .font(.headline)
            Text(tr("Télécharge un titre, un album ou une playlist pour les écouter sans connexion, en Wi-Fi comme en 4G/5G."))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }
}
