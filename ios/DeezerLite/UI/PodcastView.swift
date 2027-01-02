import SwiftUI

/// Page d'un podcast : pochette, description, « Suivre », puis ses épisodes du plus récent au plus ancien (50 à la fois).
/// Un appui lance l'épisode, qui reprend là où il en était ; la suite de la file, ce sont les épisodes plus anciens.
struct PodcastView: View {
    @Environment(Player.self) private var player
    let id: UInt64
    let title: String
    @State private var page: PodcastPage?
    @State private var episodes: [Track] = []
    @State private var failed = false
    @State private var loadingMore = false
    @State private var following = false
    @State private var changingFollow = false
    @State private var descriptionOpen = false
    /// Profil pour lequel la page a été chargée.
    @State private var loadedEpoch: Int?
    @State private var loadedAt = Date.distantPast

    private static let pageSize: UInt32 = 50

    var body: some View {
        ScrollView {
            if let page {
                VStack(alignment: .leading, spacing: 18) {
                    header(page)
                    LazyVStack(spacing: 4) {
                        ForEach(episodes.indices, id: \.self) { i in
                            EpisodeRow(episode: episodes[i]) { play(at: i) }
                        }
                    }
                    if episodes.count < Int(page.total) {
                        Button { Task { await loadMore() } } label: {
                            if loadingMore { ProgressView() } else { Text(tr("Plus d'épisodes")).fontWeight(.semibold) }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .disabled(loadingMore)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            } else if failed {
                RetryNote { await load() }.padding(.top, 80)
            } else {
                ProgressView().frame(maxWidth: .infinity).padding(.top, 80)
            }
        }
        .navigationTitle(page?.card.title ?? title)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .toolbar { pageToolbar }
        // Relancée par iOS à chaque retour sur la page : « Plus d'épisodes » déjà appuyé, la liste reste telle quelle. Avant,
        // elle revenait aux 50 premiers et la position dans la page était perdue. Sinon, relue après 5 min (avant : à chaque
        // retour).
        .task(id: player.profileEpoch) {
            let old = episodes.count <= Int(Self.pageSize) && Date().timeIntervalSince(loadedAt) > 300
            if loadedEpoch != player.profileEpoch || old { await load() }
        }
    }

    /// Copier le lien, épingler sur l'accueil.
    @ToolbarContentBuilder
    private var pageToolbar: some ToolbarContent {
        if let card = page?.card {
            if let url = deezerLink(kind: "podcast", id: id) {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { player.copyLink(url) } label: { Image(systemName: "square.and.arrow.up") }
                        .accessibilityLabel(tr("Copier le lien"))
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                let pinned = player.isPinned(card)
                Button { withAnimation { player.togglePin(card) } } label: { Image(systemName: pinned ? "pin.fill" : "pin") }
                    .accessibilityLabel(pinned ? tr("Épinglé sur l'accueil") : tr("Épingler sur l'accueil"))
            }
        }
    }

    private func header(_ page: PodcastPage) -> some View {
        VStack(spacing: 14) {
            CoverView(url: page.card.coverUrl, side: 200, radius: 12)
                .shadow(color: .black.opacity(0.45), radius: 20, y: 10)
            VStack(spacing: 4) {
                Text(page.card.title).font(.title2.bold()).multilineTextAlignment(.center)
                Text(page.card.subtitle).font(.subheadline).foregroundStyle(.secondary)
            }
            Button { toggleFollow(page.card) } label: {
                Label(following ? tr("Suivi") : tr("Suivre"), systemImage: following ? "checkmark" : "plus")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 9)
                    .foregroundStyle(following ? Color.primary : Theme.onAccent) // avant, blanc, même sur un accent très clair
                    .background(following ? AnyShapeStyle(Theme.card) : AnyShapeStyle(Theme.accent),
                                in: RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
            }
            .buttonStyle(.pressable)
            .sensoryFeedback(.success, trigger: following) { _, on in on }
            if !page.description.isEmpty {
                // Description repliée sur 3 lignes ; un appui la déplie.
                Text(page.description)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(descriptionOpen ? nil : 3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { withAnimation(.snappy) { descriptionOpen.toggle() } }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func load() async {
        guard let core = player.core else { return }
        failed = false
        let epoch = player.profileEpoch
        do {
            let p = try await core.podcast(id: id, start: 0, nb: Self.pageSize)
            // Profil changé pendant le chargement : la réponse de l'ancien (« Suivi » ou non) est ignorée.
            guard epoch == player.profileEpoch else { return }
            page = p
            episodes = p.episodes
            following = p.favorite
            loadedEpoch = epoch
            loadedAt = Date()
        } catch {
            if page == nil, epoch == player.profileEpoch { failed = true }
        }
    }

    private func loadMore() async {
        guard let core = player.core, !loadingMore else { return }
        loadingMore = true
        defer { loadingMore = false }
        let start = episodes.count
        do {
            let more = try await core.podcast(id: id, start: UInt32(start), nb: Self.pageSize)
            guard episodes.count == start else { return } // page rechargée entre-temps : ces épisodes laisseraient un trou
            // Épisode publié entre-temps : la liste a glissé, ceux déjà là ne sont pas répétés.
            let known = Set(episodes.map(\.id))
            episodes += more.episodes.filter { !known.contains($0.id) }
        } catch {
            player.showToast(player.describe(error), seconds: 4)
        }
    }

    private func play(at index: Int) {
        player.play(episodes, at: index, from: PlayFrom(kind: "podcast", id: id, title: page?.card.title ?? title))
    }

    /// Suivre / ne plus suivre : tout de suite à l'écran, annulé si Deezer refuse.
    private func toggleFollow(_ card: Card) {
        // Un envoi à la fois : avant, deux appuis rapides sans réseau laissaient « Suivi » sur un podcast qui ne l'est pas.
        guard let core = player.core, !changingFollow else { return }
        let on = !following
        following = on
        changingFollow = true
        Task {
            defer { changingFollow = false }
            do {
                try await core.setPodcastFavorite(id: card.id, on: on)
                player.podcastFollows += 1
                player.showToast(on ? tr("Podcast suivi") : tr("Podcast retiré"))
            } catch {
                following = !on
                player.showToast(player.describe(error), seconds: 4)
            }
        }
    }
}

/// Ligne d'un épisode : pochette (marquée s'il est en cours), titre sur deux lignes, date et durée ou ce qu'il reste à
/// écouter, ou « Écouté ». Appui long : le menu des titres, plus « Marquer comme écouté ».
struct EpisodeRow: View {
    @Environment(Player.self) private var player
    @Environment(\.openRoute) private var openRoute
    let episode: Track
    /// Listes de plusieurs podcasts (Bibliothèque) : le nom du podcast avant la date.
    var showPodcast = false
    let onPlay: () -> Void
    @State private var status = TrackDownloadStatus()

    var body: some View {
        let isCurrent = player.currentId == episode.id
        let downloaded = status.id == episode.id ? status.downloaded : player.downloadedIds.contains(episode.id)
        let update = status.id == episode.id ? status.update : player.downloadStates[episode.id]
        let blocked = episode.unavailable && !downloaded
        let progress = player.episodeProgress[episode.id]
        Button(action: onPlay) {
            HStack(spacing: 12) {
                CoverView(url: episode.coverUrl, side: 56, radius: Theme.cover)
                    .overlay {
                        if isCurrent {
                            RoundedRectangle(cornerRadius: Theme.cover, style: .continuous).fill(.black.opacity(0.5))
                            PlayingBars(playing: player.isPlaying && !player.showFullPlayer)
                        }
                    }
                VStack(alignment: .leading, spacing: 3) {
                    Text(episode.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                        .foregroundStyle(isCurrent ? Theme.accentText : Color.primary)
                    detail(progress).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                if !blocked { downloadButton(downloaded: downloaded, update: update) }
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .disabled(blocked)
        .opacity(blocked ? 0.45 : 1)
        .task(id: episode.id) { player.observeDownloads(status, for: episode.id) }
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
        .contextMenu {
            TrackMenu(track: episode, downloaded: downloaded, downloadState: update?.state, liked: false, canRemove: false,
                      onRemove: {}, onOpenAlbum: { openRoute(episode.albumRoute) }, onOpenArtist: { _ in })
                .equatable()
            Divider()
            if progress == -1 {
                Button { player.markEpisode(episode, played: false) } label: { Label(tr("Marquer comme non écouté"), systemImage: "circle") }
            } else {
                Button { player.markEpisode(episode, played: true) } label: { Label(tr("Marquer comme écouté"), systemImage: "checkmark.circle") }
            }
        } preview: {
            TrackMenuPreview(cover: episode.coverUrl, title: episode.title, subtitle: episode.artist)
        }
    }

    /// Télécharger l'épisode, suivre son téléchargement (un appui l'arrête), ou coche une fois sur le téléphone (un appui
    /// propose de le supprimer).
    private func downloadButton(downloaded: Bool, update: DownloadUpdate?) -> some View {
        let busy = update?.state == .queued || update?.state == .downloading
        let failed = update?.state == .failed
        let look: (icon: String, label: String, color: Color)
        if busy {
            look = ("stop.circle", tr("Annuler le téléchargement"), Theme.accentText)
        } else if failed {
            look = ("exclamationmark.circle", tr("Réessayer"), .red)
        } else if downloaded {
            look = ("checkmark.circle.fill", tr("Téléchargé"), Theme.accent)
        } else {
            look = ("arrow.down.circle", tr("Télécharger"), .secondary)
        }
        return Button {
            if busy {
                player.cancelDownload(episode.id)
            } else if downloaded, !failed {
                player.removingDownload = episode
            } else {
                player.download([episode], alone: true)
            }
        } label: {
            VStack(spacing: 2) {
                Image(systemName: look.icon).font(.system(size: 20)).foregroundStyle(look.color)
                if busy, let update { Text(percent(Int(update.progress * 100))).font(.caption2.monospacedDigit()).foregroundStyle(.secondary) }
            }
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(look.label)
    }

    /// « 9 déc. 2026 · 17 min », « 9 déc. 2026 · Reste 12 min » ou « 9 déc. 2026 · Écouté ».
    private func detail(_ progress: Int?) -> Text {
        let date = episode.releaseDate.map(formatDay) ?? ""
        let minutes = { (s: Int) in max(1, Int((Double(s) / 60).rounded())) }
        let total = Int(episode.durationS)
        let state: String
        if episode.unavailable, !player.downloadedIds.contains(episode.id) {
            state = tr("Indisponible")
        } else if progress == -1 {
            state = tr("Écouté")
        } else if let ms = progress, ms >= 10_000, total > 0 {
            state = tr("Reste %@ min", "\(minutes(total - ms / 1000))")
        } else {
            state = total > 0 ? tr("%@ min", "\(minutes(total))") : ""
        }
        return Text([showPodcast ? episode.album : "", date, state].filter { !$0.isEmpty }.joined(separator: " · "))
    }
}

/// Bibliothèque › Podcasts, comme sur Deezer : épisodes en cours, derniers épisodes des podcasts suivis, puis ces podcasts.
struct PodcastsLibraryView: View {
    @Environment(Player.self) private var player
    @State private var podcasts: [Card]?
    @State private var ongoing: [Track] = []
    @State private var latest: [Track] = []
    @State private var failed = false
    /// Ce qui était affiché au dernier chargement réussi, et son heure.
    @State private var loaded: (key: String, at: Date)?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                episodes(tr("En cours"), ongoing)
                episodes(tr("Derniers épisodes"), latest)
                if let podcasts {
                    if !ongoing.isEmpty || !latest.isEmpty, !podcasts.isEmpty {
                        Text(tr("Podcasts suivis")).font(.title3.weight(.semibold)).padding(.top, 6)
                    }
                    if podcasts.isEmpty {
                        Text(tr("Aucun podcast suivi. Ouvre un podcast et appuie sur « Suivre »."))
                            .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity).padding(.top, 40)
                    }
                    VStack(spacing: 0) { ForEach(podcasts, id: \.id) { CardRow(card: $0) } }
                } else if failed {
                    RetryNote { await load() }.padding(.top, 40)
                } else {
                    SkeletonRows()
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .refreshable {
            await player.syncEpisodes()
            await load()
        }
        // La page s'affiche sans attendre les positions des autres appareils ; elle se recharge si l'une d'elles arrive.
        .onAppear { player.syncEpisodesSoon(ifOlderThan: 5) }
        // Au retour sur la page : relu si un podcast a été suivi ou retiré, si les épisodes en cours ont changé, ou après 5 min.
        // Avant, 3 requêtes à chaque retour, même sans rien de nouveau.
        .task(id: "\(player.profileEpoch)|\(player.episodesMoved)") {
            if let loaded, loaded.key == contentKey, Date().timeIntervalSince(loaded.at) < 300 { return }
            await load()
        }
    }

    @ViewBuilder
    private func episodes(_ title: String, _ list: [Track]) -> some View {
        if !list.isEmpty {
            Text(title).font(.title3.weight(.semibold)).padding(.top, 6)
            ForEach(list.indices, id: \.self) { i in
                EpisodeRow(episode: list[i], showPodcast: true) { player.play(list, at: i) }
            }
        }
    }

    private var contentKey: String { "\(player.profileEpoch)|\(player.podcastFollows)|\(player.ongoingEpisodeIds)" }

    private func load() async {
        guard let core = player.core else { return }
        failed = false
        let epoch = player.profileEpoch
        let key = contentKey
        // Les trois en même temps ; une rangée d'épisodes qui échoue garde ce qu'elle montrait.
        let ids = player.ongoingEpisodeIds
        async let mine = core.myPodcasts()
        async let news = core.latestEpisodes()
        async let started = core.episodes(ids: ids)
        let startedList = try? await started
        let newsList = try? await news
        let mineList = try? await mine
        // Profil changé pendant le chargement : la réponse de l'ancien est ignorée (le nouveau profil relance la page).
        guard epoch == player.profileEpoch else { return }
        if let startedList { ongoing = startedList.filter { (player.episodeProgress[$0.id] ?? 0) >= 10_000 } }
        if let newsList { latest = Array(newsList.prefix(10)) }
        if let mineList { podcasts = mineList } else if podcasts == nil { failed = true }
        if startedList != nil, newsList != nil, mineList != nil { loaded = (key, Date()) }
    }
}
