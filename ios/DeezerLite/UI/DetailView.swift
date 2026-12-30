import SwiftUI

/// Tri d'une liste de titres (mémorisé par type de page : playlist, album, titres aimés…).
enum TrackSort: String, CaseIterable {
    case standard, added, release, title, artist, album, duration

    var label: String {
        switch self {
        case .standard: tr("Ordre d'origine")
        case .added: tr("Date d'ajout")
        case .release: tr("Date de sortie")
        case .title: tr("Titre")
        case .artist: tr("Artiste")
        case .album: tr("Album")
        case .duration: tr("Durée")
        }
    }

    /// Les deux sens proposés pour ce critère ; le premier est celui par défaut.
    var directions: (String, String) {
        switch self {
        case .standard: (tr("Ordre normal"), tr("Ordre inversé"))
        case .added: (tr("Ajoutés récemment d'abord"), tr("Ajoutés il y a longtemps d'abord"))
        case .release: (tr("Plus récents d'abord"), tr("Plus anciens d'abord"))
        case .title, .artist, .album: (tr("De A à Z"), tr("De Z à A"))
        case .duration: (tr("Plus courts d'abord"), tr("Plus longs d'abord"))
        }
    }

    /// `reversed` : le second sens de `directions`.
    func apply(_ tracks: [Track], reversed: Bool) -> [Track] {
        if self == .added { return Self.byDate(tracks, reversed) { $0.addedAt } }
        if self == .release { return Self.byDate(tracks, reversed) { $0.releaseDate == "" ? nil : $0.releaseDate } }
        let sorted: [Track] = switch self {
        case .standard, .added, .release: tracks
        case .title: tracks.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .artist: tracks.sorted { $0.artist.localizedStandardCompare($1.artist) == .orderedAscending }
        case .album: tracks.sorted { $0.album.localizedStandardCompare($1.album) == .orderedAscending }
        case .duration: tracks.sorted { $0.durationS < $1.durationS }
        }
        return reversed ? Array(sorted.reversed()) : sorted
    }

    /// Du plus récent au plus ancien, ou l'inverse. Sans date (MP3 importés…) : à la fin dans les deux sens. Avant, « Plus anciens
    /// d'abord » commençait par eux.
    private static func byDate<D: Comparable>(_ tracks: [Track], _ reversed: Bool, _ date: (Track) -> D?) -> [Track] {
        var known: [(track: Track, date: D)] = []
        var unknown: [Track] = []
        for track in tracks {
            if let d = date(track) { known.append((track, d)) } else { unknown.append(track) }
        }
        known.sort { $0.date > $1.date }
        if reversed { known.reverse() }
        return known.map { $0.track } + unknown
    }
}

/// Dernier tri calculé d'une page : refait seulement si la liste, le critère ou le sens changent
/// (trier 3 000 titres par nom prend plusieurs dizaines de millisecondes ; la page se redessine bien plus souvent).
final class SortedTracks {
    private var key = ""
    private var source: [Track] = []
    private var value: [Track] = []
    private var revision = 0

    /// `source` : les titres d'où vient le résultat, comparés en entier (immédiat tant que c'est la même liste en mémoire).
    /// Avant, seuls leurs numéros comptaient : un MP3 renommé gardait son ancien nom, et un titre sorti depuis restait grisé.
    func get(_ key: String, from source: [Track], _ make: () -> [Track]) -> [Track] {
        if key != self.key || source != self.source {
            value = make()
            self.key = key
            revision += 1
        }
        self.source = source
        return value
    }

    /// Clé du dernier résultat (sert à garder aussi le filtrage de la recherche, voir `DetailView.shown`).
    var lastKey: String { "\(key)|\(revision)" }
}

/// Page d'une playlist, d'un album, d'un artiste, d'un mix ou des titres aimés.
struct DetailView: View {
    @Environment(Player.self) private var player
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openRoute) private var openRoute
    let route: Route
    /// Nom de la page affiché en haut seulement une fois celui de l'en-tête passé sous la barre, comme l'app Deezer.
    /// Avant, il y était tout le temps, en double avec l'en-tête.
    @State private var titleMark = HeaderTitleMark()
    @State private var titleShown = false
    @State private var detail: Detail?
    /// Publique ou privée : changement envoyé à Deezer, réponse attendue.
    @State private var changingVisibility = false
    /// Numéro des changements de MP3 déjà pris en compte par cette page (voir le rechargement de la page MP3).
    @State private var seenMp3Revision = Player.shared.mp3Revision
    @State private var failed = false
    /// Couleur dominante de la pochette : dégradé derrière l'en-tête.
    @State private var tint: Color = .clear
    @State private var query = ""
    @State private var sorted = SortedTracks()
    @State private var filtered = SortedTracks()
    /// Champ de recherche affiché seulement après un appui sur la loupe.
    @State private var searching = false
    /// Position dans la liste complète (hors recherche tapée), remise à l'ouverture et à la fermeture de la loupe (qui
    /// recréent la liste). Gardée hors de l'état de la vue : rien n'est redessiné pendant le défilement.
    @State private var scrollMemory = TrackListPosition()
    /// Confirmation avant de supprimer le téléchargement de la collection (bouton de téléchargement de l'en-tête).
    @State private var confirmRemoveDownload = false
    /// Confirmation avant de la télécharger, avec la place que ça prendra.
    @State private var confirmDownload = false
    /// Son texte (nombre de titres, taille), calculé à l'appui. Avant, à chaque affichage de la page, qui se redessinait donc à
    /// chaque titre téléchargé.
    @State private var downloadText = ""
    /// Change à chaque appui sur « Aléatoire » : l'icône joue son animation.
    @State private var shuffleTaps = false
    /// Boutons du haut (épingler, rechercher, trier ; épingler seul sur un artiste) dépliés par « … » : repliés à chaque
    /// ouverture de la page, ils ne servent pas à chaque visite. Repliés aussi en faisant défiler la liste au doigt, en
    /// ouvrant la recherche ou en changeant le tri. Télécharger et partager sont sous l'en-tête (voir `actions`).
    @State private var toolsOpen = false
    /// Plusieurs titres à la fois : mode ouvert par « … » › Sélectionner.
    @State private var selection = TrackSelection()
    /// Fenêtre « Réorganiser les titres » (ses playlists), et nouvel ordre envoyé à Deezer, réponse attendue.
    @State private var reordering = false
    @State private var sendingOrder = false
    /// Titres aimés : ceux enlevés de la page en perdant leur cœur, remis à leur place s'ils le retrouvent.
    @State private var unliked: [(at: Int, track: Track)] = []
    /// Chargements en cours, et titres retirés pendant ce temps : la réponse, demandée avant, les contient encore. Avant, ils
    /// revenaient dans la page.
    @State private var loads = 0
    @State private var gone: Set<Int64> = []
    @AppStorage private var sortRaw: String
    @AppStorage private var sortReversed: Bool

    init(route: Route) {
        self.route = route
        // Page récente ou copie téléchargée : affichée tout de suite, puis actualisée si Deezer répond.
        _detail = State(initialValue: Player.shared.cachedDetail(route))
        let kind: String = switch route {
        case .detail(let k, _, _): k
        case .mix: "mix"
        case .loved: "loved"
        }
        _sortRaw = AppStorage(wrappedValue: TrackSort.standard.rawValue, "sort.\(kind)")
        _sortReversed = AppStorage(wrappedValue: false, "sortReversed.\(kind)")
    }

    private var sort: TrackSort { TrackSort(rawValue: sortRaw) ?? .standard }

    /// Pochette affichée : la perso du téléphone si elle existe.
    private func coverURL(_ d: Detail) -> String? {
        player.coverURL(kind: d.kind, id: d.id, fallback: d.coverUrl)
    }

    /// La page sous forme de carte pour le menu de pochette (playlists et titres aimés seulement).
    private func coverCard(_ d: Detail) -> Card? {
        guard CustomCovers.key(kind: d.kind, id: d.id) != nil else { return nil }
        return Card(kind: d.kind, id: d.id, title: d.title, subtitle: d.subtitle, coverUrl: d.coverUrl, owned: d.owned, key: "")
    }

    /// La page sous forme de carte, pour l'épingler sur l'accueil (pas les titres aimés, déjà sur l'accueil).
    private var pinCard: Card? {
        guard let d = detail else { return nil }
        switch route {
        // Comme depuis la Bibliothèque : avant, avec le nombre de titres du moment, qui restait figé sur l'accueil.
        case .detail("mp3", _, _): return player.mp3MenuCard
        case .detail(let kind, let id, _):
            return Card(kind: kind, id: id, title: d.title, subtitle: d.subtitle, coverUrl: d.coverUrl, owned: d.owned, key: "")
        case .mix(let key, _):
            return Card(kind: "mix", id: 0, title: d.title, subtitle: d.subtitle, coverUrl: d.coverUrl, owned: false, key: key)
        case .loved:
            return nil
        }
    }

    /// Titres affichés : filtrés par la recherche, puis triés. « Lecture » joue cette liste-là.
    private func shown(_ d: Detail) -> [Track] {
        let q = query.trimmingCharacters(in: .whitespaces)
        // La liste déjà triée est filtrée telle quelle : pas de nouveau tri à chaque lettre.
        let list = full(d)
        guard !q.isEmpty else { return list }
        // Filtrage gardé tant que la liste et le texte ne changent pas : avant, refait à chaque redessin de la page
        // (3 comparaisons par titre, des milliers de titres), la frappe ralentissait dans une longue playlist.
        return filtered.get(q, from: list) {
            list.filter {
                $0.title.localizedStandardContains(q) || $0.artist.localizedStandardContains(q) || $0.album.localizedStandardContains(q)
            }
        }
    }

    /// Toute la liste dans l'ordre choisi (gardée en mémoire, voir `SortedTracks`).
    private func full(_ d: Detail) -> [Track] {
        sorted.get("\(d.kind)|\(d.id)|\(sortRaw)|\(sortReversed)", from: d.tracks) {
            sort.apply(d.tracks, reversed: sortReversed)
        }
    }

    /// Tris qui ont un sens pour cette page.
    private func sorts(_ d: Detail) -> [TrackSort] {
        TrackSort.allCases.filter { s in
            switch s {
            case .added: d.tracks.contains { $0.addedAt != nil }
            case .release: d.tracks.contains { $0.releaseDate != nil }
            case .album: d.kind != "album"
            default: true
            }
        }
    }

    /// Titres aimés et page MP3 : le nom choisi sur ce téléphone. Avant, la page MP3 chargée reprenait « MP3 » (le nom
    /// donné par le cœur) dans la barre, le bouton retour et les questions de téléchargement.
    private var pageTitle: String {
        route == .loved ? player.lovedTitle : route.isMp3 ? player.mp3Title : detail?.title ?? title
    }

    /// D'où partent les lectures de la page (voir `playFrom`) ; titres aimés : leur playlist Deezer. Pour les autres pages
    /// (mix, MP3), seul le nom sert, dans la file (le cœur ne retient qu'album, playlist et artiste).
    private var playFrom: PlayFrom? {
        guard let d = detail else { return nil }
        if d.kind == "loved" { return PlayFrom(kind: "playlist", id: player.account?.lovedPlaylistId ?? 0, title: pageTitle) }
        return PlayFrom(kind: d.kind, id: d.id, title: pageTitle)
    }

    /// Contenu de la page (à part de `body` : tout au même endroit dépassait ce que le compilateur sait vérifier).
    private var pageContent: some View {
        Group {
            if let d = detail, d.kind != "artist" {
                trackPage(d)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        if let d = detail {
                            artistHeader(d)
                            artistBody(d)
                        } else if failed {
                            RetryNote { failed = false; await load(force: true) }.padding(.top, 20)
                        } else {
                            skeletonHeader
                            SkeletonRows()
                        }
                    }
                    .padding(.bottom, 12)
                }
                // Artiste : sa photo commence tout en haut de l'écran, sous la barre (comme l'app Deezer).
                .ignoresSafeArea(.container, edges: detail?.kind == "artist" ? .top : [])
                .scrollDismissesKeyboard(.interactively)
                // Liste reprise au doigt : les boutons dépliés se replient (voir `toolsOpen`).
                .modifier(ScrollWatch { dragging in
                    if dragging, toolsOpen { withAnimation(.snappy) { toolsOpen = false } }
                })
                .refreshable { await load(force: true) }
            }
        }
        .animation(.easeOut(duration: 0.25), value: detail == nil)
        .onChange(of: player.editedPlaylist) { _, edited in
            guard let edited, let d = detail, d.kind == "playlist", d.id == edited.id else { return }
            // Titres ajoutés depuis le lecteur ou une autre page : relue. Avant, ils manquaient jusqu'à la visite suivante.
            if let title = edited.title { detail?.title = title } else { Task { await load(force: true) } }
        }
        .onChange(of: lovedIds) { old, new in followHearts(old, new) }
        .sheet(isPresented: $reordering) {
            PlaylistOrderView(tracks: detail?.tracks ?? [], onDone: { reorder($0) }).modifier(ClosesForShortcut()).environment(player)
        }
    }

    /// Playlist, album, mix, titres aimés, MP3 : l'en-tête puis les titres, dans une liste d'iOS (voir `TrackList`).
    private func trackPage(_ d: Detail) -> some View {
        // Toute la playlist dans l'ordre choisi : c'est elle qui part en lecture, même pendant une recherche (lancer un titre
        // trouvé enchaîne avec la suite de la playlist, pas seulement les résultats).
        let ordered = full(d)
        let tracks = shown(d)
        let q = query.trimmingCharacters(in: .whitespaces)
        // Numéros de piste seulement dans l'ordre de l'album.
        let numbered = d.kind == "album" && sort == .standard && !sortReversed && query.isEmpty
        let message: String? = tracks.isEmpty && !query.isEmpty ? tr("Aucun titre ne correspond à « %@ ».", query)
            : d.kind == "mp3" && d.tracks.isEmpty ? tr("Aucun MP3 pour l'instant : appuie sur + pour en importer un.") : nil
        // Cœur sur chaque titre, sauf dans les titres aimés (tous aimés : aucun cœur).
        return TrackList(key: "\(sorted.lastKey)|\(q)|\(numbered)|\(message ?? "")", tracks: tracks, list: ordered,
                         numbered: numbered, filtered: !q.isEmpty, message: message,
                         likeButton: ["album", "playlist", "mix"].contains(d.kind), hideLiked: d.kind == "loved",
                         onRemove: d.kind == "playlist" && d.owned ? { (t: Track) in remove([t.id]) } : nil,
                         selection: selection,
                         position: scrollMemory, onRefresh: { await load(force: true) },
                         onDrag: { if toolsOpen { withAnimation(.snappy) { toolsOpen = false } } },
                         titleMark: titleMark,
                         // Tout ce que l'en-tête affiche : titres et ordre (lastKey), noms, pochette, état de l'aléatoire, langue,
                         // visibilité et copie hors ligne (bouton « Copier le lien »). Avant, sans ces deux-là : passée en publique, la
                         // playlist restait sans lien jusqu'au rechargement de la page. Compte aussi : connu après l'ouverture de
                         // la page, les titres aimés restaient sans ce bouton.
                         headerKey: "\(sorted.lastKey)|\(d.title)|\(d.subtitle)|\(d.artists.map(\.id))|\(d.owned)|\(coverURL(d) ?? "")|\(player.lovedTitle)|"
                             + "\(player.mp3Title)|\(shuffleTaps)|\(LanguageStore.shared.current.rawValue)|\(d.isPublic)|\(d.offline)|\(d.releaseDate ?? "")|\(player.account?.lovedPlaylistId ?? 0)") {
            header(d, tracks: ordered).padding(.bottom, 17)
        }
    }

    /// Barre des actions, pendant une sélection.
    private var selectionBar: SelectionBar {
        let d = selection.on ? detail : nil
        return SelectionBar(selection: selection, tracks: d.map(full) ?? [], loved: d?.kind == "loved", onRemove: d.flatMap(removeSelected))
    }

    private func removeSelected(_ d: Detail) -> ((Set<Int64>) -> Void)? {
        if d.kind == "loved" {
            return { ids in
                let sent = player.setLiked(d.tracks.filter { ids.contains($0.id) }, false)
                detail?.tracks.removeAll { ids.contains($0.id) }
                Task {
                    await sent.value
                    // Deezer a refusé (réseau coupé…) : ceux encore aimés reviennent dans la page, à leur place. Avant, seulement en la
                    // relisant : sans réseau, ils y manquaient alors qu'ils étaient toujours aimés.
                    let kept = ids.intersection(player.lovedIds)
                    guard !kept.isEmpty else { return }
                    if var tracks = detail?.tracks {
                        let shown = Set(tracks.map(\.id))
                        for (at, track) in d.tracks.enumerated() where kept.contains(track.id) && !shown.contains(track.id) {
                            tracks.insert(track, at: min(at, tracks.count))
                        }
                        detail?.tracks = tracks
                    }
                    await load(force: true)
                }
            }
        }
        return d.kind == "playlist" && d.owned ? { (ids: Set<Int64>) in remove(ids) } : nil
    }

    /// Pendant une sélection : tout cocher (ou décocher), et terminer.
    @ToolbarContentBuilder
    private var selectionTools: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button(tr("Tout")) {
                guard let d = detail else { return }
                selection.toggleAll(Set(shown(d).filter { !player.blocked($0) }.map(\.id)))
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button("OK") { withAnimation(.snappy) { selection.stop() } }.fontWeight(.semibold)
        }
    }

    @ToolbarContentBuilder
    private var pageToolbar: some ToolbarContent {
        // Artiste : son nom est en grand sur sa photo, rien en haut. Posé dès l'ouverture (page encore en chargement) : le
        // nom n'apparaît pas un instant en haut avant l'en-tête.
        if detail?.kind != "artist" {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 1) {
                    if selection.on {
                        SelectionCount(selection: selection)
                    } else {
                        Text(pageTitle).font(.subheadline.bold()).lineLimit(1)
                        if let d = detail, d.kind == "album", !d.artists.isEmpty {
                            Text(d.artists.map(\.title).joined(separator: ", ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                // Page en échec : pas d'en-tête, le nom reste en haut (avant, la barre restait vide).
                .opacity(titleShown || failed || selection.on ? 1 : 0)
                .animation(.easeOut(duration: 0.2), value: titleShown)
            }
        }
        if selection.on { selectionTools } else { pageButtons }
    }

    @ToolbarContentBuilder
    private var pageButtons: some ToolbarContent {
        if detail?.kind == "mp3" {
            ToolbarItem(placement: .topBarTrailing) {
                Button { player.importingMp3 = true } label: { Image(systemName: "plus") }
                    .accessibilityLabel(tr("Importer un MP3"))
            }
        }
        // Collection téléchargée : vérifié dans le bouton lui-même. Lu ici, il faisait recalculer toute la page à chaque
        // relecture des listes de téléchargements (plusieurs fois pendant le téléchargement d'une collection).
        // Masqué pendant que les boutons sont dépliés : il en ferait un de trop pour la barre (voir `toolsOpen`).
        if let d = detail, !d.offline, !toolsOpen {
            ToolbarItem(placement: .topBarTrailing) { DownloadRestButton(detail: d) }
        }
        if detail != nil, !toolsOpen {
            ToolbarItem(placement: .topBarTrailing) {
                // Teinte de la barre remplacée : avant, iOS la gardait à la couleur du thème malgré la couleur de l'icône.
                Button { withAnimation(.snappy) { toolsOpen = true } } label: { Image(systemName: "ellipsis").foregroundStyle(Color.primary) }
                    .tint(Color.primary)
                    .accessibilityLabel(tr("Plus d'actions"))
            }
        }
        if toolsOpen { pageTools }
    }

    /// Boutons dépliés par « … » : publique ou privée (ses playlists), épingler, rechercher et trier (voir `toolsOpen`).
    @ToolbarContentBuilder
    private var pageTools: some ToolbarContent {
        if let d = detail, d.kind == "playlist", d.owned, !d.offline {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker(tr("Visibilité"), selection: Binding(get: { d.isPublic }, set: { setPublic($0) })) {
                        Label(tr("Publique"), systemImage: "globe").tag(true)
                        Label(tr("Privée"), systemImage: "lock").tag(false)
                    }
                    // Changement en cours : pas d'autre avant sa réponse (deux envois pouvaient arriver dans le désordre).
                    .disabled(changingVisibility)
                } label: { Image(systemName: d.isPublic ? "globe" : "lock") }
                .accessibilityLabel(tr("Visibilité"))
            }
        }
        if let card = pinCard {
            ToolbarItem(placement: .topBarTrailing) {
                let pinned = player.isPinned(card)
                Button { withAnimation { player.togglePin(card) } } label: {
                    Image(systemName: pinned ? "pin.fill" : "pin")
                }
                .accessibilityLabel(pinned ? tr("Épinglé sur l'accueil") : tr("Épingler sur l'accueil"))
                .accessibilityAddTraits(pinned ? .isSelected : [])
            }
        }
        if let d = detail, d.kind != "artist", !d.tracks.isEmpty {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    withAnimation(.snappy) { selection.start(); toolsOpen = false }
                } label: { Image(systemName: "checklist") } // pas une coche ronde : c'est celle des titres téléchargés
                .accessibilityLabel(tr("Sélectionner"))
            }
        }
        if let d = detail, d.kind != "artist", d.tracks.count > 1 {
            // Ses playlists et la page MP3 ont déjà 4 boutons, autant que la barre peut en montrer : leur loupe reste sous l'en-tête.
            if !(d.kind == "playlist" && d.owned && !d.offline), d.kind != "mp3" {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        withAnimation { searching = true; toolsOpen = false }
                    } label: { Image(systemName: "magnifyingglass") }
                    .accessibilityLabel(tr("Rechercher dans la liste"))
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    // Changer de critère repart dans son sens par défaut.
                    Picker(tr("Trier par"), selection: Binding(get: { sortRaw }, set: { sortRaw = $0; sortReversed = false })) {
                        ForEach(sorts(d), id: \.self) { s in Text(s.label).tag(s.rawValue) }
                    }
                    Picker(tr("Ordre"), selection: $sortReversed) {
                        Text(sort.directions.0).tag(false)
                        Text(sort.directions.1).tag(true)
                    }
                    if canReorder(d) {
                        Button { reordering = true; toolsOpen = false } label: { Label(tr("Réorganiser les titres"), systemImage: "line.3.horizontal") }
                            .disabled(sendingOrder)
                    }
                } label: {
                    Image(systemName: sort == .standard && !sortReversed ? "arrow.up.arrow.down" : "arrow.up.arrow.down.circle.fill")
                }
                .accessibilityLabel(tr("Trier par"))
            }
        }
    }

    var body: some View {
        pageContent
        .environment(\.playFrom, playFrom)
        .background(alignment: .top) { tintGradient }
        // Artiste : son nom est déjà en grand sur sa photo.
        .navigationTitle(detail?.kind == "artist" ? "" : pageTitle)
        .navigationBarTitleDisplayMode(.inline)
        // Barre de sélection après la recherche : ouvrir celle-ci recrée la page, et le mini-lecteur serait revenu.
        .modifier(ListSearch(active: searching, text: $query, presented: $searching).concat(selectionBar))
        .toolbar { pageToolbar }
        .onChange(of: "\(sortRaw)|\(sortReversed)") { if toolsOpen { withAnimation(.snappy) { toolsOpen = false } } }
        // Alertes, au centre : une bulle accrochée à la page montrait un titre au hasard (voir `MainTabs`).
        .alert(tr("Télécharger « %@ » ?", pageTitle), isPresented: $confirmDownload) {
            Button(tr("Télécharger")) { if let d = detail { player.download(d) } }
            Button(tr("Annuler"), role: .cancel) {}
        } message: {
            Text(downloadText)
        }
        .alert(tr("Supprimer le téléchargement ?"), isPresented: $confirmRemoveDownload) {
            Button(tr("Supprimer"), role: .destructive) { removeDownload() }
            Button(tr("Annuler"), role: .cancel) {}
        } message: {
            Text(tr("Les titres de « %@ » seront supprimés de ce téléphone, sauf ceux qui font aussi partie d'une autre playlist ou d'un autre album téléchargé.", pageTitle))
        }
        .task { await load(force: false) }
        .onAppear { titleMark.onPassed = { titleShown = $0 } }
        // Page MP3 : rechargée après un import, une modification ou une suppression.
        // Seulement si le numéro a changé depuis : `task(id:)` part aussi à l'ouverture, et la page MP3 se chargeait deux fois.
        .task(id: player.mp3Revision) {
            guard player.mp3Revision != seenMp3Revision else { return }
            seenMp3Revision = player.mp3Revision
            // Autre page où il y a des MP3 : relue si la copie gardée a été oubliée (MP3 supprimé), sinon reprise avec le nouveau nom.
            // Avant, le MP3 supprimé ou renommé y restait tel quel.
            if detail?.kind == "mp3" {
                await load(force: true)
            } else if detail?.offline == false, detail?.tracks.contains(where: { $0.id < 0 }) == true {
                await load(force: false)
            }
        }
        // Copie hors ligne : un titre supprimé de ce téléphone disparaît aussi de la page.
        .onChange(of: offlineIds) { _, ids in
            guard let ids, detail?.offline == true else { return }
            detail?.tracks.removeAll { !ids.contains($0.id) }
        }
        .task(id: detail.flatMap(coverURL) ?? "") {
            guard let d = detail, let url = coverURL(d) else {
                if detail?.kind == "loved" { tint = Theme.accent }
                return
            }
            if let c = await CoverLoader.shared.color(url: url), !Task.isCancelled { tint = Color(uiColor: c) }
        }
    }

    // Sortis du `body`, comme `removeDownload` : sa longue chaîne approchait de ce que le compilateur sait vérifier à temps.
    private var tintGradient: some View {
        LinearGradient(colors: [tint.opacity(colorScheme == .dark ? 0.75 : 0.3), .clear], startPoint: .top, endPoint: .bottom)
            .frame(height: 460)
            .ignoresSafeArea()
            .animation(.easeInOut(duration: 0.5), value: tint)
    }

    private func removeDownload() {
        // Relu au moment de l'appui : la collection a pu être supprimée ailleurs entre-temps.
        guard let d = detail, let collection = player.downloadedCollection(kind: d.kind, id: d.id) else { return }
        let removal = player.removeDownloadCollection(collection)
        // Copie hors ligne affichée : ses titres n'existent plus. Rechargée depuis Deezer, ou page fermée sans réseau
        // (avant, elle restait affichée et « Lecture » échouait).
        guard d.offline else { return }
        detail = nil
        Task {
            // Après la suppression (sinon la copie, pas encore effacée, était relue : page vide ouverte).
            await removal?.value
            await load(force: true)
            if detail == nil { dismiss() }
        }
    }

    /// Titres du téléphone, suivis seulement sur une copie hors ligne : sur les autres pages, chaque titre téléchargé
    /// redessinait toute la page (des milliers de fois pendant la synchro d'une grosse playlist).
    private var offlineIds: Set<Int64>? { detail?.offline == true ? player.downloadedIds : nil }

    private var title: String {
        switch route {
        case .detail("mp3", _, _): player.mp3Title
        case .detail(_, _, let t), .mix(_, let t): t
        case .loved: player.lovedTitle
        }
    }

    private func load(force: Bool) async {
        loads += 1
        var result = await player.detail(route, force: force)
        loads -= 1
        // Titres aimés : `lovedIds` a le dernier mot (réaimé entre-temps, autre profil).
        if !gone.isEmpty { result?.tracks.removeAll { gone.contains($0.id) && !lovedIds.contains($0.id) } }
        if loads == 0 { gone = [] }
        if result != nil || detail == nil { detail = result }
        failed = detail == nil
    }

    private var skeletonHeader: some View {
        VStack(spacing: 14) {
            RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Theme.card).frame(width: 220, height: 220)
            RoundedRectangle(cornerRadius: 6).fill(Theme.card).frame(width: 200, height: 22)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 12)
    }

    @ViewBuilder
    private func header(_ d: Detail, tracks: [Track]) -> some View {
        VStack(spacing: 16) {
            Group {
                if let url = coverURL(d) {
                    CoverView(url: url, side: 220, radius: 20, round: d.kind == "artist")
                        // Nom du mix sur sa pochette, comme sur sa carte de l'accueil. Avant, la bande du haut restait vide.
                        .overlay(alignment: .topLeading) { if MixTitle.wanted(kind: d.kind, url) { MixTitle(title: d.title, side: 220) } }
                } else if d.kind == "loved" {
                    LovedArt(side: 220, radius: 20)
                } else if d.kind == "mp3" {
                    Mp3Art(side: 220, radius: 20)
                } else {
                    CoverView(url: nil, side: 220, radius: 20, round: d.kind == "artist")
                }
            }
            .shadow(color: .black.opacity(0.45), radius: 20, y: 10)
            // Nommée pour VoiceOver, qui y trouve aussi le menu (renommer, changer la pochette) : avant, elle était muette.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(tr("Pochette"))
            .accessibilityAddTraits(.isImage)
            // Appui long sur la pochette : la changer sur ce téléphone (playlists et titres aimés), renommer les titres aimés.
            .contextMenu {
                if d.kind == "loved" { RenameLovedMenu() }
                if d.kind == "playlist", d.owned, !d.offline {
                    Button { player.renamingPlaylist = coverCard(d) } label: { Label(tr("Renommer…"), systemImage: "pencil") }
                }
                if d.kind == "mp3" {
                    Button { player.renamingMp3 = true } label: { Label(tr("Renommer…"), systemImage: "pencil") }
                }
                if let card = coverCard(d) { CoverMenu(card: card) }
            }
            VStack(spacing: 4) {
                // Un seul titre explicite suffit, comme chez Deezer.
                if d.kind == "album" { ExplicitBadge(d.tracks.contains { $0.explicit }, .word).padding(.bottom, 4) }
                Text(d.kind == "loved" ? player.lovedTitle : d.kind == "mp3" ? player.mp3Title : d.title)
                    .font(.title2.bold()).multilineTextAlignment(.center)
                    // Son bas : passé sous la barre du haut, le nom s'y affiche (voir `titleShown`).
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("pageHeader")).maxY } action: { titleMark.bottom = $0 }
                // Album : le nom de ses artistes, à la couleur du thème comme dans Apple Music ; un appui ouvre la page de
                // l'artiste, ou propose le choix s'ils sont plusieurs (album en commun).
                if d.kind == "album", !d.artists.isEmpty {
                    let names = Text(d.artists.map(\.title).joined(separator: ", "))
                        .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.accent).multilineTextAlignment(.center)
                    if d.artists.count == 1 {
                        Button { openArtist(d.artists[0]) } label: { names }
                            .buttonStyle(.pressable)
                    } else {
                        // Plusieurs : le menu d'iOS s'ouvre sur les noms. Avant, une question posée sur la page s'ouvrait en
                        // bas de l'écran, loin des noms.
                        Menu {
                            ForEach(d.artists, id: \.id) { a in
                                Button(a.title) { openArtist(a) }
                            }
                        } label: { names }
                    }
                // Titres aimés et MP3 : leur sous-titre ne donnait que le nombre de titres, écrit aussi juste en dessous.
                } else if !d.subtitle.isEmpty, d.kind != "loved", d.kind != "mp3" {
                    Text(trCard(d.subtitle)).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                // Date de sortie (albums), nombre de titres et durée totale (playlists, albums, titres aimés, mixes).
                if d.kind != "artist", !d.tracks.isEmpty {
                    Text([d.releaseDate.map(formatDay), Self.summary(d.tracks)].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.tertiary)
                }
            }
            if !tracks.isEmpty { actions(d, tracks: tracks) }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .coordinateSpace(.named("pageHeader"))
    }

    private func openArtist(_ artist: Card) {
        if let route = Route(artist) { openRoute(route) }
    }

    /// Sous l'en-tête, comme dans l'app Deezer : cœur (album), recherche dans la liste, copier le lien, télécharger, et
    /// l'aléatoire en grand à droite. Avant, deux gros boutons « Lecture » et « Aléatoire ».
    private func actions(_ d: Detail, tracks: [Track]) -> some View {
        HStack(spacing: 18) {
            if d.kind == "album" { FavoriteButton(card: favoriteCard(d)) }
            if d.tracks.count > 1 {
                actionIcon("magnifyingglass", label: tr("Rechercher dans la liste")) { withAnimation { searching = true } }
            }
            // Titres aimés : leur playlist Deezer a aussi un lien. Ses playlists privées : pas de lien (il ne s'ouvrirait pour
            // personne d'autre) ; il apparaît dès qu'elle devient publique.
            // Copie hors ligne : statut inconnu (pas lu), le lien reste comme avant.
            if !(d.kind == "playlist" && d.owned && !d.isPublic && !d.offline),
               let url = d.kind == "loved" ? player.lovedLink : deezerLink(kind: d.kind, id: d.id) {
                actionIcon("square.and.arrow.up", label: tr("Copier le lien")) { player.copyLink(url) }
            }
            if ["album", "playlist", "loved"].contains(d.kind) {
                HeaderDownloadButton(detail: d) { downloaded in
                    if downloaded { confirmRemoveDownload = true; return }
                    downloadText = player.downloadEstimate(d.tracks)
                    confirmDownload = true
                }
            }
            Spacer(minLength: 0)
            // L'icône Aléatoire de l'app, petite et blanche, sans rond : elle joue son animation à l'appui (sans changer de
            // couleur). Avant, un grand rond à la couleur du thème.
            Button {
                shuffleTaps.toggle()
                if !player.shuffle { player.toggleShuffle() }
                player.play(tracks, at: Int.random(in: 0..<tracks.count), from: playFrom)
            } label: {
                ShuffleIcon(on: shuffleTaps)
                    .foregroundStyle(Color.primary)
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(tr("Aléatoire"))
        }
        .padding(.top, 4)
    }

    /// Publique ou privée : affiché tout de suite, remis comme avant si Deezer refuse.
    private func setPublic(_ isPublic: Bool) {
        guard let d = detail, d.isPublic != isPublic, !changingVisibility else { return }
        detail?.isPublic = isPublic
        changingVisibility = true
        Task {
            if await !player.setPlaylistPublic(d.id, isPublic), detail?.id == d.id { detail?.isPublic = d.isPublic }
            changingVisibility = false
        }
    }

    /// Ses playlists seulement : ni les titres aimés (une playlist aussi chez Deezer, rangée par date), ni une copie hors ligne.
    private func canReorder(_ d: Detail) -> Bool {
        d.kind == "playlist" && d.owned && !d.offline && d.id != player.account?.lovedPlaylistId
    }

    /// Nouvel ordre affiché tout de suite, remis comme avant si Deezer refuse.
    private func reorder(_ order: [Track]) {
        guard let d = detail, !sendingOrder else { return }
        // Page rechargée pendant que la fenêtre était ouverte : titres ajoutés ou retirés depuis un autre appareil respectés.
        let (there, moved) = (Set(d.tracks.map(\.id)), Set(order.map(\.id)))
        let tracks = order.filter { there.contains($0.id) } + d.tracks.filter { !moved.contains($0.id) }
        detail?.tracks = tracks
        // Dans un autre tri, le nouvel ordre ne se verrait pas. Avant, le bouton était grisé, sans dire pourquoi.
        sortRaw = TrackSort.standard.rawValue
        sortReversed = false
        sendingOrder = true
        Task {
            if await !player.reorderPlaylist(d.id, tracks), detail?.tracks.map(\.id) == tracks.map(\.id) { detail?.tracks = d.tracks }
            sendingOrder = false
        }
    }

    private func actionIcon(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 22))
                .foregroundStyle(.primary)
                .frame(width: 40, height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(label)
    }

    /// La page sous forme de carte, pour les favoris (album, artiste). Sous-titre comme Deezer les donne : le nom de l'artiste,
    /// ou « Artiste ». Avant, celui de la page (« Album · … », nombre de fans) jusqu'à la relecture de la liste.
    private func favoriteCard(_ d: Detail) -> Card {
        let subtitle = d.kind == "artist" ? "Artiste" : d.subtitle.replacingOccurrences(of: "Album · ", with: "")
        return Card(kind: d.kind, id: d.id, title: d.title, subtitle: subtitle, coverUrl: d.coverUrl, owned: false, key: "")
    }

    /// Page d'un artiste, comme dans l'app Deezer : sa photo sur toute la largeur en haut de l'écran, son nom en grand
    /// dessus, puis le cœur (artiste suivi) et copier le lien. Avant, une photo ronde et « Lecture » / « Aléatoire ».
    private func artistHeader(_ d: Detail) -> some View {
        let side = UIScreen.main.bounds.width
        return VStack(alignment: .leading, spacing: 12) {
            ZStack(alignment: .bottomLeading) {
                CoverView(url: coverURL(d), side: side, radius: 0)
                LinearGradient(colors: [.clear, Theme.background.opacity(0.85)], startPoint: .center, endPoint: .bottom)
                VStack(alignment: .leading, spacing: 4) {
                    Text(d.title).font(.system(size: 40, weight: .heavy)).lineLimit(2).minimumScaleFactor(0.6)
                    let fans = trCard(d.subtitle.replacingOccurrences(of: "Artiste · ", with: ""))
                    if !fans.isEmpty { Text(fans).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary) }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
            }
            .frame(width: side, height: side)
            .clipped()
            .accessibilityElement(children: .combine)
            HStack(spacing: 18) {
                FavoriteButton(card: favoriteCard(d))
                if let url = deezerLink(kind: d.kind, id: d.id) {
                    actionIcon("square.and.arrow.up", label: tr("Copier le lien")) { player.copyLink(url) }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
        }
    }

    /// Titres populaires d'un artiste (10 au plus : pas besoin de la liste d'iOS des autres pages).
    private func topTracks(_ top: [Track]) -> some View {
        LazyVStack(spacing: 14) {
            ForEach(top.indices, id: \.self) { i in TrackRow(track: top[i], list: top, index: i) }
        }
        .padding(.horizontal, 16)
    }

    /// « 12 titres · 47 min » ou « 230 titres · 14 h 05 min ».
    static func summary(_ tracks: [Track]) -> String {
        summary(count: tracks.count, seconds: tracks.reduce(0) { $0 + Int($1.durationS) })
    }

    static func summary(count: Int, seconds: Int) -> String {
        let hours = seconds / 3600, minutes = (seconds % 3600) / 60
        let length = hours > 0 ? "\(hours) h \(String(format: "%02d", minutes)) min" : "\(max(minutes, seconds > 0 ? 1 : 0)) min"
        return "\(trackCount(count)) · \(length)"
    }

    /// « 1 titre », « 4 titres » (sans durée : la ligne MP3 de la Bibliothèque, comme les playlists).
    static func trackCount(_ count: Int) -> String {
        count == 1 ? tr("1 titre") : tr("%@ titres", number(count))
    }

    /// Cœurs suivis par la page Titres aimés seulement.
    private var lovedIds: Set<Int64> { route == .loved ? player.lovedIds : [] }

    /// Titre plus aimé (menu, lecteur) : il quitte la page tout de suite, et revient si Deezer refuse ou s'il est réaimé.
    /// Avant, il y restait et repartait en lecture avec la liste.
    private func followHearts(_ old: Set<Int64>, _ new: Set<Int64>) {
        let left = old.subtracting(new)
        // Tous d'un coup : changement de profil, pas des titres retirés.
        if loads > 0, !new.isEmpty { gone.formUnion(left) }
        guard var tracks = detail?.tracks else { return }
        for (at, track) in unliked.reversed() where new.contains(track.id) && !tracks.contains(where: { $0.id == track.id }) {
            tracks.insert(track, at: min(at, tracks.count))
        }
        unliked.removeAll { new.contains($0.track.id) }
        // Aimé pendant que la page est ouverte (lecteur, recherche…) : en tête, comme chez Deezer. Avant, il n'y apparaissait
        // qu'une fois la page rouverte.
        for id in new.subtracting(old) where !tracks.contains(where: { $0.id == id }) {
            if let track = player.justLoved[id] { tracks.insert(track, at: 0) }
        }
        // Du dernier au premier : remis dans l'ordre inverse, chacun retrouve sa place.
        for at in tracks.indices.reversed() where left.contains(tracks[at].id) {
            unliked.append((at: at, track: tracks.remove(at: at)))
        }
        if tracks != detail?.tracks { detail?.tracks = tracks }
    }

    /// Retirés de l'écran tout de suite (la ligne s'efface, voir `TrackList`) ; remis à leur place si Deezer refuse. Toutes ses
    /// places : Deezer ne reçoit que le titre, et la copie gardée par l'app le retire aussi partout (voir
    /// `Player.removeFromPlaylist`). Avant, seule sa première place : retirer le second exemplaire effaçait la ligne du dessus.
    private func remove(_ ids: Set<Int64>) {
        guard let d = detail else { return }
        let removed = d.tracks.enumerated().filter { ids.contains($0.element.id) }
        guard !removed.isEmpty else { return }
        detail?.tracks.removeAll { ids.contains($0.id) }
        // Page relue pendant l'envoi : Deezer peut encore donner ces titres. Avant, ils revenaient.
        gone.formUnion(ids)
        Task {
            let accepted = await player.removeFromPlaylist(d.id, ids)
            if !accepted || loads == 0 { gone.subtract(ids) }
            guard !accepted else { return }
            if detail?.tracks.contains(where: { ids.contains($0.id) }) == false {
                for (at, track) in removed { detail?.tracks.insert(track, at: min(at, detail?.tracks.count ?? 0)) }
            }
        }
    }

    @ViewBuilder
    private func artistBody(_ d: Detail) -> some View {
        if !d.tracks.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text(tr("Populaires")).font(.title3.bold()).padding(.horizontal, 16)
                topTracks(Array(d.tracks.prefix(10)))
            }
        }
        if let latest = d.latest { ShelfRow(title: tr("Dernière sortie"), cards: [latest]) }
        // Son titre ouvre toute la liste (inutile quand la rangée tient à l'écran).
        if !d.albums.isEmpty { ShelfRow(title: tr("Discographie"), cards: d.albums, all: d.albums.count > 2 ? DiscographyPage(artist: route) : nil) }
        if !d.appearsOn.isEmpty { ShelfRow(title: tr("Apparaît dans"), cards: d.appearsOn) }
        if !d.related.isEmpty { ShelfRow(title: tr("Artistes similaires"), cards: d.related) }
    }
}

/// Recherche dans la liste : le champ n'existe qu'une fois ouvert par la loupe ; « Annuler » le referme et vide la recherche.
private struct ListSearch: ViewModifier {
    let active: Bool
    @Binding var text: String
    @Binding var presented: Bool

    func body(content: Content) -> some View {
        if active {
            content
                .searchable(text: $text, isPresented: $presented, placement: .navigationBarDrawer(displayMode: .always), prompt: tr("Rechercher dans la liste"))
                .onChange(of: presented) { _, open in if !open { text = "" } }
        } else {
            content
        }
    }
}

/// « Télécharger le reste » : collection téléchargée dont des titres manquent sans être en cours (« Tout arrêter »,
/// annulés). Vue à part : elle seule suit la progression des téléchargements (avant, toute la page de la playlist était
/// redessinée à chaque progression).
/// Télécharger la collection, ou la supprimer des téléchargements (toujours après confirmation). Téléchargée : la même
/// icône, pleine et à la couleur du thème (avant, une corbeille rouge). Vue à part : seule elle suit les listes de
/// téléchargements, pas toute la page.
private struct HeaderDownloadButton: View {
    @Environment(Player.self) private var player
    let detail: Detail
    let onTap: (Bool) -> Void

    var body: some View {
        let downloaded = player.downloadedCollection(kind: detail.kind, id: detail.id) != nil
        Button { onTap(downloaded) } label: {
            Image(systemName: downloaded ? "arrow.down.circle.fill" : "arrow.down.circle")
                .font(.system(size: 22))
                .foregroundStyle(downloaded ? Theme.accent : Color.primary)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 40, height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(downloaded ? tr("Supprimer des téléchargements") : tr("Télécharger la collection"))
    }
}

private struct DownloadRestButton: View {
    @Environment(Player.self) private var player
    let detail: Detail

    var body: some View {
        // Lus une fois : avant, deux lectures suivies par titre, à chaque avancée d'un téléchargement.
        let (ids, states) = (player.downloadedIds, player.downloadStates)
        let missing = { (t: Track) in !t.unavailable && !ids.contains(t.id) && states[t.id] == nil }
        if player.downloadedCollection(kind: detail.kind, id: detail.id) != nil, detail.tracks.contains(where: missing) {
            Button { player.downloadRest(detail.tracks.filter(missing), of: detail) } label: { Image(systemName: "arrow.down.circle") }
                .accessibilityLabel(tr("Télécharger le reste"))
        }
    }
}
