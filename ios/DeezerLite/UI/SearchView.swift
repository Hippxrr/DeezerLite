import SwiftUI

/// Glisser verticalement n'importe où baisse le clavier. Le geste est posé sur la fenêtre et ne prend aucun appui : il
/// marche aussi sur une page vide (où la liste ne défile pas et ne reçoit rien), et les boutons restent utilisables.
private struct KeyboardDrag: UIViewRepresentable {
    let active: Bool
    let onDrag: () -> Void

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        let pan = UIPanGestureRecognizer()
        var onDrag: () -> Void = {}

        override init() {
            super.init()
            pan.addTarget(self, action: #selector(moved(_:)))
            pan.cancelsTouchesInView = false
            pan.delegate = self
        }

        @objc private func moved(_ pan: UIPanGestureRecognizer) {
            guard pan.state == .changed else { return }
            let t = pan.translation(in: pan.view)
            if abs(t.y) > 12 && abs(t.y) > abs(t.x) { onDrag() }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }

    final class Probe: UIView {
        var pan: UIPanGestureRecognizer?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let pan else { return }
            pan.view?.removeGestureRecognizer(pan)
            window?.addGestureRecognizer(pan)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.pan = context.coordinator.pan
        return probe
    }

    func updateUIView(_ uiView: Probe, context: Context) {
        context.coordinator.onDrag = onDrag
        context.coordinator.pan.isEnabled = active
    }
}

struct SearchView: View {
    @Environment(Player.self) private var player
    @State private var query = ""
    @State private var results: SearchResults?
    /// Recherche qui a donné `results` : l'artiste en tête est choisi d'après elle (pas d'après ce qui est en train d'être
    /// tapé, sinon sa carte clignotait à chaque lettre avant l'arrivée des nouveaux résultats).
    @State private var resultsQuery = ""
    @State private var searching = false
    /// Recherche en attente pendant la frappe (remplacée à chaque lettre).
    @State private var pending: Task<Void, Never>?
    @State private var failed = false
    /// Pourquoi la recherche a échoué.
    @State private var why = ""
    /// Dernières recherches (10 min) : une lettre effacée ou une recherche de l'historique s'affiche tout de suite, sans rien
    /// redemander à Deezer.
    @State private var kept: [String: (at: Date, found: SearchResults)] = [:]
    /// Recherche récente qui vient d'être touchée (voir `run`).
    @State private var tapped: String?
    /// Clavier ouvert sur le champ de recherche.
    @FocusState private var typing: Bool
    /// Recherche en cours de saisie : titre replié et « Annuler » visible, du premier appui sur le champ jusqu'à « Annuler ».
    /// Baisser le clavier en glissant ne la ferme pas, comme la recherche d'iOS. Avant, le titre revenait pendant que le doigt
    /// glissait encore la page : la liste sautait vers le bas puis remontait.
    @State private var active = false
    /// Cherche dans la Bibliothèque (téléchargements compris) au lieu de Deezer, choisi sous le champ, comme dans Musique d'Apple.
    @State private var inLibrary = false
    /// Change à chaque nouvel appui sur l'onglet Recherche déjà ouvert : ouvre le clavier.
    var focusRequest = 0

    /// Largeur du mot « Annuler » dans la langue choisie.
    private var cancelWidth: CGFloat {
        let text = tr("Annuler") as NSString
        return text.size(withAttributes: [.font: UIFont.preferredFont(forTextStyle: .body)]).width.rounded(.up) + 2
    }

    /// Champ de l'app plutôt que celui d'iOS (`searchable`) : celui-ci mettait la page dans son propre conteneur, au fond
    /// noir (le fond choisi ne se voyait pas), et glisser sur la page ne baissait pas son clavier.
    private var searchField: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Titre de la page : replié pendant la frappe, pour laisser la place aux résultats.
            if !active {
                PageTitleBar(title: tr("Recherche"))
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        HStack(spacing: 0) {
            HStack(spacing: 8) {
                // Loupe et bord gauche de la bulle : comme un appui sur le champ (avant, ils ne réagissaient pas).
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    .padding(.leading, 14).frame(maxHeight: .infinity).contentShape(Rectangle())
                    .onTapGesture { typing = true }
                TextField(tr("Titre, artiste, album"), text: $query)
                    .focused($typing)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .onSubmit {
                        let q = query.trimmingCharacters(in: .whitespaces)
                        if !q.isEmpty { player.remember(.query(q)) }
                        // Résultats déjà affichés pour ce texte : pas la même recherche une seconde fois.
                        if q == resultsQuery, results != nil, !failed { return }
                        run(after: .zero)
                    }
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary).frame(width: 30, height: 40)
                    }
                    .accessibilityLabel(tr("Tout effacer"))
                } else {
                    Button {
                        typing = false
                        player.recognizing = true
                    } label: {
                        Image(systemName: "waveform.badge.magnifyingglass").foregroundStyle(Theme.accent).frame(width: 40, height: 44)
                    }
                    .accessibilityLabel(tr("Reconnaître une musique"))
                }
            }
            .padding(.trailing, 6)
            .frame(height: 44)
            // Toute la bulle ouvre le clavier : le champ ne réagit que sur la hauteur de son texte (la moitié de la bulle). Derrière
            // lui et les boutons, pour ne prendre que les appuis qu'ils ne reçoivent pas (curseur, sélection, effacer).
            .background { Color.clear.contentShape(Capsule()).onTapGesture { typing = true } }
            .surface(Capsule(), interactive: false, material: true)
            // Toujours présent, sa largeur va de 0 au mot entier : la bulle rétrécit d'autant, ils ne peuvent pas se chevaucher.
            Button(tr("Annuler")) {
                query = ""
                typing = false
                active = false
                inLibrary = false
            }
            .lineLimit(1)
            .fixedSize()
            .padding(.leading, 10)
            .frame(width: active ? cancelWidth + 10 : 0, alignment: .leading)
            .clipped()
            .opacity(active ? 1 : 0)
            .allowsHitTesting(active)
            .accessibilityHidden(!active)
        }
            if active { scopePicker.transition(.opacity) }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        // Fond de la page : ce qui défile passe dessous sans se mêler au champ.
        .background(Theme.background.ignoresSafeArea(edges: .top))
    }

    private var scopePicker: some View {
        Picker(tr("Recherche"), selection: Binding(get: { inLibrary }, set: { inLibrary = $0; run(after: .zero) })) {
            Text("Deezer").tag(false)
            Text(tr("Bibliothèque")).tag(true)
        }
        .pickerStyle(.segmented)
    }

    var body: some View {
        resultsPage
            .safeAreaInset(edge: .top, spacing: 0) { searchField }
            // Titre replié ou rouvert : la liste suit le même mouvement que le champ. Avant, l'animation était posée sur le
            // champ seul : la place réservée en haut changeait d'un coup, la liste sautait (vers le haut, ou vers le bas en
            // laissant un vide) pendant que le titre et le champ glissaient.
            .animation(.easeOut(duration: 0.2), value: active)
            .onChange(of: typing) { _, on in
                guard on else { return }
                active = true
                // Connexion prête avant la première lettre, pour la dernière sortie de l'artiste.
                Task { await player.core?.warmSearch() }
            }
            .toolbar(.hidden, for: .navigationBar)
            // Résultats au fil de la frappe : la recherche part 300 ms après la dernière lettre (pas une requête par lettre).
            // Recherche récente touchée : tout de suite, rien n'est en train d'être tapé.
            .onChange(of: query) { _, q in
                run(after: q == tapped ? .zero : .milliseconds(300))
                tapped = nil
            }
            .onChange(of: focusRequest) {
                typing = true
                // Une page était ouverte par-dessus : le champ n'est atteignable qu'une fois revenu à la recherche.
                Task {
                    try? await Task.sleep(for: .milliseconds(350))
                    typing = true
                }
            }
    }

    /// Historique ou résultats, sous le champ. À part du `body` : la chaîne de réglages reste courte pour le compilateur.
    private var resultsPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if query.trimmingCharacters(in: .whitespaces).isEmpty {
                    HistoryList {
                        tapped = $0
                        query = $0
                    }
                } else if inLibrary {
                    EmptyView()
                } else if failed {
                    VStack(spacing: 12) {
                        Label(tr("Recherche impossible : %@", why), systemImage: "exclamationmark.triangle")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Button(tr("Réessayer")) { run(after: .zero) }.buttonStyle(.bordered)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 40)
                } else if searching {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
                } else if let r = results {
                    SearchResultsList(r: r, query: resultsQuery, podcastsOn: player.podcastsOn, onOpen: remember).equatable()
                }
                // Deezer injoignable : ce qui est dans la Bibliothèque reste trouvable, sans rien avoir à choisir.
                if inLibrary || failed { LibraryResults(query: query.trimmingCharacters(in: .whitespaces), quiet: !inLibrary, onOpen: remember) }
            }
            // Toute la largeur, même vide : quand la dernière ligne de l'historique part, la colonne ne se réduit plus à rien
            // (recentrée par la page), la ligne s'efface sur place comme les autres. Avant, elle glissait vers la droite.
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 12)
            // Ici plutôt qu'avec les réactions plus bas : la chaîne de la page reste courte pour le compilateur.
            .navigationDestination(for: SearchTracksPage.self) { _ in AllTracks(tracks: results?.tracks ?? [], onOpen: remember) }
        }
        // Glisser sur la page baisse le clavier, même si elle est trop courte pour défiler (sinon le geste ne faisait rien).
        .scrollBounceBehavior(.always, axes: .vertical)
        .scrollDismissesKeyboard(.immediately)
        .modifier(ScrollWatch { _ in typing = false })
        // Page vide (rien de tapé, pas d'historique) : rien ne défile. Seulement clavier ouvert, pour ne rien gêner sinon.
        .background(KeyboardDrag(active: typing) { typing = false })
        // Autre profil : sa recherche commence vide. Podcasts montrés ou masqués : les résultats affichés suivent.
        .onChange(of: player.profileEpoch) {
            query = ""
            active = false
            inLibrary = false
        }
        .onChange(of: player.podcastsOn) { run(after: .zero) }
    }

    private func remember(_ card: Card) { player.remember(.card(card)) }


    private func run(after delay: Duration) {
        pending?.cancel()
        // Bibliothèque : cherchée sur l'iPhone (voir `LibraryResults`), rien n'est demandé à Deezer.
        guard !inLibrary else {
            failed = false
            searching = false
            return
        }
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else {
            results = nil
            failed = false
            searching = false
            return
        }
        // Pendant la frappe, « Recherche impossible » reste jusqu'au résultat suivant. Avant, chaque lettre la retirait avec ce qui est
        // trouvé dans la Bibliothèque, et tout était relu puis recalculé après chaque échec.
        if delay == .zero { failed = false }
        let key = "\(player.profileEpoch) \(player.podcastsOn) \(q)"
        if let known = kept[key], known.at.timeIntervalSinceNow > -600 {
            failed = false
            searching = false
            withAnimation(.easeOut(duration: 0.18)) {
                results = known.found
                resultsQuery = q
            }
            return
        }
        // « Réessayer » : les résultats de la recherche d'avant ne reviennent pas sous le nouveau texte en attendant.
        if delay == .zero, q != resultsQuery {
            results = nil
            searching = true
        }
        pending = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            if results == nil { searching = true }
            var found: SearchResults?
            var problem: Error?
            do { found = try await player.core?.search(query: q) } catch { problem = error }
            // Une frappe plus récente a pris le relais : ce résultat est périmé.
            guard !Task.isCancelled, q == query.trimmingCharacters(in: .whitespaces) else { return }
            if let problem { why = player.describe(problem) }
            failed = found == nil
            if let found {
                if kept.count >= 20 { kept = [:] }
                kept[key] = (at: Date(), found: found)
            }
            withAnimation(.easeOut(duration: 0.18)) {
                if let found {
                    results = found
                    resultsQuery = q
                }
            }
            searching = false
        }
    }
}

/// Contenu de la Bibliothèque prêt pour la recherche : textes sans accents, majuscules ni ponctuation, préparés une fois.
private struct LibraryIndex {
    struct Entry<Item> {
        let item: Item
        let title: String
        /// Titre, artiste et album : chaque mot cherché doit s'y trouver.
        let text: String
    }

    struct Found {
        let query: String
        let tracks: [Track]
        let cards: [Card]
    }

    /// Titres affichés au plus : au-delà, un mot de plus sert mieux que faire défiler.
    static let maxTracks = 200

    let tracks: [Entry<Track>]
    let cards: [Entry<Card>]

    init(cards: [Card], tracks: [Track]) {
        self.cards = cards.map { card in
            let title = Self.plain(card.title)
            // « Album · Jul » (téléchargé) ou « Jul » : l'artiste seul. Le nombre de titres ou de fans n'aide pas à chercher.
            let artist = card.kind == "album" ? card.subtitle.components(separatedBy: " · ").filter { $0 != "Album" }.joined(separator: " ") : ""
            return Entry(item: card, title: title, text: title + " " + Self.plain(artist))
        }
        // Un titre aimé et téléchargé n'y est qu'une fois.
        var seen = Set<Int64>()
        self.tracks = tracks.filter { seen.insert($0.id).inserted }.map { track in
            let title = Self.plain(track.title)
            return Entry(item: track, title: title, text: title + " " + Self.plain(track.artist + " " + track.album))
        }
    }

    static func plain(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "œ", with: "oe")
            .split { !$0.isLetter && !$0.isNumber }
            .joined(separator: " ")
    }

    func find(_ query: String) -> Found {
        let whole = Self.plain(query)
        let words = whole.split(separator: " ").map(String.init)
        return Found(query: query, tracks: Array(Self.best(tracks, whole, words).prefix(Self.maxTracks)), cards: Self.best(cards, whole, words))
    }

    /// Ce qui contient tous les mots : d'abord les noms qui commencent par la recherche, puis ceux qui la contiennent, puis le reste
    /// (artiste, album) ; à égalité, l'ordre de la Bibliothèque.
    private static func best<Item>(_ entries: [Entry<Item>], _ whole: String, _ words: [String]) -> [Item] {
        guard !words.isEmpty else { return [] }
        var ranked: [[Item]] = [[], [], []]
        for entry in entries where words.allSatisfy({ entry.text.contains($0) }) {
            ranked[entry.title.hasPrefix(whole) ? 0 : entry.title.contains(whole) ? 1 : 2].append(entry.item)
        }
        return ranked.flatMap { $0 }
    }
}

/// Recherche dans toute la Bibliothèque : playlists, albums, artistes, titres aimés, MP3 et tous les titres téléchargés. Faite sur
/// l'iPhone, donc aussi sans réseau.
private struct LibraryResults: View {
    @Environment(Player.self) private var player
    let query: String
    /// Sous « Recherche impossible » : seulement ce qui est trouvé, sans second message.
    let quiet: Bool
    let onOpen: (Card) -> Void
    @State private var loved: [Track] = []
    @State private var mp3: [Track] = []
    /// Change quand les titres aimés et les MP3 ont été lus.
    @State private var reads = 0
    @State private var index: LibraryIndex?
    /// Change quand `index` est refait : la recherche affichée est refaite avec.
    @State private var builds = 0
    @State private var found: LibraryIndex.Found?
    /// L'index, puis les résultats affichés, tiennent compte des titres aimés et des MP3.
    @State private var indexedAll = false
    @State private var foundInAll = false
    /// Playlists, albums et artistes lus.
    @State private var listed = false

    /// Tout ce dont l'index dépend : il est refait quand l'un d'eux change.
    private struct Source: Equatable {
        let library: [Int: [Card]]
        let downloads: Int
        let collections: Int
        let reads: Int
    }

    private var source: Source {
        Source(library: player.library, downloads: player.downloadedIds.count, collections: player.downloadCollections.count, reads: reads)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            if !query.isEmpty {
                if let found { results(found) } else if !quiet { ProgressView().frame(maxWidth: .infinity).padding(.top, 40) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.playFrom, PlayFrom(kind: "library", id: 0, title: tr("Bibliothèque")))
        .task(id: "\(player.profileEpoch)|\(player.lovedIds.count)|\(player.mp3Revision)") { await read() }
        .task(id: source) { await build() }
        .task(id: "\(builds)|\(query)") { await search() }
    }

    @ViewBuilder
    private func results(_ found: LibraryIndex.Found) -> some View {
        let (tracks, cards) = (found.tracks, found.cards)
        if tracks.isEmpty, cards.isEmpty, !quiet {
            // Titres aimés, MP3 ou listes pas encore lus : on ne sait pas encore. Avant, « Aucun résultat. » puis le titre apparaissait.
            Group {
                if foundInAll, listed { Text(tr("Aucun résultat.")).foregroundStyle(.secondary) } else { ProgressView() }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 40)
        }
        // `.id` : une nouvelle recherche repart au début de la rangée.
        if !cards.isEmpty { ShelfRow(title: tr("Artistes, albums et playlists"), cards: cards, onOpen: onOpen).id(found.query) }
        if !tracks.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text(tr("Titres")).font(.title3.bold())
                LazyVStack(spacing: 14) {
                    // Les résultats jouent à la suite (pas de mix comme pour Deezer : il faut du réseau).
                    ForEach(Array(tracks.enumerated()), id: \.element.id) { i, track in
                        TrackRow(track: track, list: tracks, index: i, onPlay: { player.remember(.track(track)) }, onOpen: onOpen)
                    }
                }
            }
            .padding(.horizontal, 16)
        }
    }

    /// Bibliothèque pas encore ouverte depuis le lancement : ses listes sont demandées ici.
    private func read() async {
        async let playlists: Void = player.loadLibrary(0, force: false)
        async let albums: Void = player.loadLibrary(1, force: false)
        async let artists: Void = player.loadLibrary(2, force: false)
        if let page = await player.detail(.loved, force: false, quiet: true) { loved = page.tracks }
        // Copie en mémoire si elle existe : la page MP3, elle, est toujours redemandée.
        var mp3Page = player.cachedDetail(LibraryView.mp3Route)
        if mp3Page == nil { mp3Page = await player.detail(LibraryView.mp3Route, force: false, quiet: true) }
        if let mp3Page { mp3 = mp3Page.tracks }
        guard !Task.isCancelled else { return }
        reads += 1
        _ = await (playlists, albums, artists)
        listed = true
    }

    private func build() async {
        // Titres téléchargés à la suite : l'index n'est pas refait à chacun.
        if index != nil { try? await Task.sleep(for: .milliseconds(300)) }
        guard !Task.isCancelled, let core = player.core else { return }
        let (cards, own, all) = (allCards, loved + mp3, reads > 0)
        let made = await Task.detached(priority: .userInitiated) { LibraryIndex(cards: cards, tracks: own + core.allDownloads()) }.value
        guard !Task.isCancelled else { return }
        index = made
        indexedAll = all
        builds += 1
    }

    private func search() async {
        guard let index, !query.isEmpty else { return }
        let (wanted, all) = (query, indexedAll)
        let result = await Task.detached(priority: .userInitiated) { index.find(wanted) }.value
        guard !Task.isCancelled else { return }
        found = result
        foundInAll = all
    }

    /// Artistes, albums et playlists de la Bibliothèque, puis ceux qui ne sont que téléchargés.
    private var allCards: [Card] {
        var cards = [2, 1, 0].flatMap { player.library[$0] ?? [] }
        // Titres aimés : sous le nom choisi sur ce téléphone.
        for i in cards.indices where cards[i].kind == "loved" { cards[i].title = player.lovedTitle }
        let known = Set(cards.map { "\($0.kind)-\($0.id)" })
        return cards + player.downloadCollections.filter { $0.kind != "loved" && !known.contains("\($0.kind)-\($0.id)") }.map {
            Card(kind: $0.kind, id: $0.id, title: $0.title, subtitle: $0.subtitle, coverUrl: $0.coverUrl, owned: $0.owned, key: "")
        }
    }
}

/// Résultats affichés, refaits seulement quand ils changent. Avant, chaque lettre tapée refaisait tous les titres et toutes les
/// rangées à l'écran, alors que les nouveaux résultats n'arrivent que 300 ms après la dernière.
private struct SearchResultsList: View, Equatable {
    let r: SearchResults
    /// Recherche qui a donné ces résultats.
    let query: String
    let podcastsOn: Bool
    let onOpen: (Card) -> Void

    nonisolated static func == (a: SearchResultsList, b: SearchResultsList) -> Bool {
        a.query == b.query && a.podcastsOn == b.podcastsOn && a.r == b.r
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            if r.tracks.isEmpty && r.albums.isEmpty && r.artists.isEmpty && r.playlists.isEmpty && (!podcastsOn || r.podcasts.isEmpty) {
                Text(tr("Aucun résultat.")).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.top, 40)
            }
            // Un artiste recherché : sa fiche en tête (photo, dernière sortie), puis ses titres et albums.
            // Choisi par le cœur : nom sans tirets ni accents, petites fautes tolérées, le plus suivi parmi les noms
            // proches (« booskap » donne Booska-P). Rien pour un titre de chanson.
            let top = r.topArtist
            if let top { TopArtist(card: top, found: r.latest, onOpen: onOpen) }
            // Nouveaux résultats : une nouvelle grille apparaît en fondu, à partir du début. Avec la même grille, le
            // nombre de lignes changeait et les titres glissaient d'une colonne à l'autre, vers la droite.
            if !r.tracks.isEmpty {
                TrackPages(tracks: r.tracks, onOpen: onOpen)
                    .id("\(r.tracks.first?.id ?? 0)-\(r.tracks.count)")
                    .transition(.opacity)
            }
            // `.id` : une nouvelle recherche repart au début de chaque rangée (avant : elle gardait le défilement de
            // l'ancienne, les premiers résultats étaient hors de l'écran).
            if !r.albums.isEmpty { ShelfRow(title: tr("Albums"), cards: r.albums, onOpen: onOpen).id(query) }
            if !r.playlists.isEmpty { ShelfRow(title: tr("Playlists"), cards: r.playlists, onOpen: onOpen).id(query) }
            if podcastsOn, !r.podcasts.isEmpty { ShelfRow(title: tr("Podcasts"), cards: r.podcasts, onOpen: onOpen).id(query) }
            let others = r.artists.filter { $0.id != top?.id }
            if !others.isEmpty { ShelfRow(title: tr("Artistes"), cards: others, onOpen: onOpen).id(query) }
        }
    }
}

/// Fiche de l'artiste recherché : sa photo (appui = sa page), puis sa dernière sortie.
private struct TopArtist: View {
    @Environment(Player.self) private var player
    @Environment(\.openRoute) private var openRoute
    let card: Card
    /// Dernière sortie arrivée avec les résultats : affichée en même temps qu'eux.
    let found: Card?
    let onOpen: (Card) -> Void
    /// Sinon, demandée d'ici.
    @State private var latest: Card?
    /// Artiste dont `latest` est la sortie.
    @State private var latestOf: UInt64?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button { open(card) } label: {
                HStack(spacing: 16) {
                    CoverView(url: card.coverUrl, side: 76, round: true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(card.title).font(.title3.bold()).lineLimit(1)
                        Text(card.subtitle.isEmpty ? tr("Artiste") : trCard(card.subtitle)).font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            if let latest = found ?? (latestOf == card.id ? latest : nil) {
                Divider()
                Button {
                    // Dans les récents, l'artiste (« Album · Jul »), comme les albums de la recherche. Avant, « Album · Album · 2026 ».
                    var album = latest
                    album.subtitle = card.title
                    open(album)
                } label: {
                    HStack(spacing: 14) {
                        CoverView(url: latest.coverUrl, side: 84, radius: 6)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(tr("Dernière sortie"))
                                .font(.caption.weight(.bold))
                                .foregroundStyle(Color(uiColor: .systemBackground))
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(.primary, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(latest.title).font(.headline).lineLimit(2)
                                ExplicitBadge(latest.explicit, .filled).font(.subheadline).foregroundStyle(.secondary)
                            }
                            if !latest.subtitle.isEmpty {
                                Text(trCard(latest.subtitle)).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .transition(.opacity)
            }
        }
        .padding(14)
        .surface(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .padding(.horizontal, 16)
        // Dernière sortie : demandée par le cœur pendant la recherche, dès que l'artiste est connu ; pas encore arrivée avec les
        // résultats, la même demande est attendue ici. Avant, demandée une fois les résultats affichés. La page de l'artiste est
        // demandée en même temps : gardée en mémoire pour son ouverture, et sa mise en avant sert de repli (hors ligne, ou
        // requête refusée).
        .task(id: card.id) {
            // Relancé par iOS à chaque retour sur la recherche : déjà là. Avant, elle disparaissait puis revenait (les résultats
            // sautaient), et était redemandée à Deezer.
            guard latestOf != card.id else { return }
            latest = nil
            latestOf = nil // autre artiste entre-temps : redemandée. Avant, revenu au premier, sa sortie ne s'affichait plus
            async let page = player.detail(.detail(kind: "artist", id: card.id, title: card.title), force: false)
            if let given = self.found {
                // Gardée : la recherche suivante peut donner le même artiste sans elle (la tâche n'est alors pas relancée).
                latest = given
                latestOf = card.id
                _ = await page
                return
            }
            let found = await player.artistLatest(card.id)
            guard !Task.isCancelled else { return } // un autre artiste entre-temps
            if let found {
                latestOf = card.id
                withAnimation(.easeOut(duration: 0.2)) { latest = found }
            }
            let fallback = await page?.latest
            guard !Task.isCancelled, latest == nil, let fallback else { return }
            latestOf = card.id
            withAnimation(.easeOut(duration: 0.2)) { latest = fallback }
        }
    }

    private func open(_ c: Card) {
        onOpen(c)
        if let route = Route(c) { openRoute(route) }
    }
}

/// Titres trouvés en colonnes de 3, qu'on fait défiler sur le côté ; « Titres › » ouvre la liste complète.
private struct TrackPages: View {
    @Environment(Player.self) private var player
    let tracks: [Track]
    let onOpen: (Card) -> Void

    var body: some View {
        let shown = Array(tracks.prefix(18))
        VStack(alignment: .leading, spacing: 10) {
            // Par la pile de l'onglet (une valeur, pas une vue) : avant, « Aller à l'album » depuis la liste la retirait au lieu
            // de s'ouvrir par-dessus, et un nouvel appui sur l'onglet Recherche ne la refermait pas.
            NavigationLink(value: SearchTracksPage()) {
                HStack(spacing: 6) {
                    Text(tr("Titres")).font(.title3.bold())
                    Image(systemName: "chevron.right").font(.subheadline.weight(.bold)).foregroundStyle(.secondary)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHGrid(rows: Array(repeating: GridItem(.fixed(52), spacing: 12), count: min(3, shown.count)), spacing: 16) {
                    ForEach(shown.indices, id: \.self) { i in
                        // Lancé seul, suivi de son mix (voir `Player.followWithMix`).
                        TrackRow(track: shown[i], list: [shown[i]], index: 0,
                                 onPlay: { player.remember(.track(shown[i])) }, thenMix: true,
                                 onOpen: onOpen,
                                 swipeToQueue: false)
                            // Colonne un peu plus étroite que l'écran : la suivante dépasse, on voit qu'on peut glisser.
                            .containerRelativeFrame(.horizontal) { width, _ in width - 56 }
                    }
                }
                .padding(.horizontal, 16)
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned)
        }
    }
}

/// Page « Titres » de la recherche : ses titres sont ceux des résultats affichés.
private struct SearchTracksPage: Hashable {}

/// Tous les titres trouvés, en liste.
private struct AllTracks: View {
    @Environment(Player.self) private var player
    let tracks: [Track]
    let onOpen: (Card) -> Void

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                ForEach(tracks.indices, id: \.self) { i in
                    TrackRow(track: tracks[i], list: [tracks[i]], index: 0,
                             onPlay: { player.remember(.track(tracks[i])) }, thenMix: true,
                             onOpen: onOpen)
                }
            }
            .padding(16)
        }
        .navigationTitle(tr("Titres"))
        .navigationBarTitleDisplayMode(.inline)
        .pageBackground() // comme les autres pages ouvertes (avant : fond noir du système)
        .miniPlayerSpace()
    }
}

/// Menu d'un titre de l'historique. À part : lui seul suit le téléchargement de son titre (avant, tout l'historique était refait
/// à chaque avancée de n'importe quel téléchargement).
private struct HistoryTrackMenu: ViewModifier {
    @Environment(Player.self) private var player
    @Environment(\.openRoute) private var openRoute
    @State private var status = TrackDownloadStatus()
    let track: Track
    let cover: String?

    func body(content: Content) -> some View {
        // Suivi posé juste après l'apparition : d'ici là, l'état du lecteur (voir `TrackDownloadStatus.id`).
        let followed = status.id == track.id
        let downloaded = followed ? status.downloaded : player.downloadedIds.contains(track.id)
        let update = followed ? status.update : player.downloadStates[track.id]
        let liked = followed ? status.liked : player.lovedIds.contains(track.id)
        content
            .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contextMenu {
                TrackMenu(track: track,
                          downloaded: downloaded,
                          downloadState: update?.state,
                          liked: liked,
                          canRemove: false,
                          onRemove: {},
                          onOpenAlbum: { openRoute(track.albumRoute) },
                          onOpenArtist: { openRoute(.detail(kind: "artist", id: $0.id, title: $0.name)) })
                    .equatable()
            } preview: {
                TrackMenuPreview(cover: cover, title: track.title, subtitle: track.artist, album: track.album)
            }
            .task(id: track.id) { player.observeDownloads(status, for: track.id) }
    }
}

/// Recherches et éléments récents (champ vide), comme sur la version bureau.
private struct HistoryList: View {
    @Environment(Player.self) private var player
    @Environment(\.openRoute) private var openRoute
    let search: (String) -> Void

    var body: some View {
        // Podcast cherché avant, option éteinte : pas affiché (gardé pour quand elle sera rallumée).
        let shown = player.podcastsOn ? player.history : player.history.filter { $0.card?.kind != "podcast" }
        if !shown.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(tr("Récents")).font(.title3.bold())
                    Spacer()
                    Button(tr("Tout effacer")) { clearAll() }
                        .font(.subheadline)
                        .foregroundStyle(Theme.accent)
                }
                .padding(.bottom, 6)
                ForEach(shown, id: \.key) { entry in
                    HStack(spacing: 12) {
                        entryButton(entry)
                        Button { withAnimation { player.forget(entry) } } label: {
                            Image(systemName: "xmark").font(.caption.weight(.semibold)).foregroundStyle(.secondary).frame(width: 44, height: 44)
                        }
                        .buttonStyle(.pressable)
                        .accessibilityLabel(tr("Retirer de l'historique"))
                    }
                    // Disparition sur place, en fondu, pour chaque ligne.
                    .transition(.opacity)
                }
            }
            .padding(.horizontal, 16)
            // Dernière ligne retirée : le bloc entier s'efface lui aussi sur place, toute la largeur gardée (la colonne aussi,
            // voir `resultsPage`).
            .frame(maxWidth: .infinity, alignment: .leading)
            .transition(.opacity)
        }
    }

    /// « Tout effacer » : les lignes partent l'une après l'autre, très vite, avec la même animation que la croix d'une ligne.
    /// Avant, tout le bloc disparaissait d'un coup.
    private func clearAll() {
        let entries = player.history
        Task { @MainActor in
            for (i, entry) in entries.enumerated() {
                if i > 0 { try? await Task.sleep(for: .milliseconds(40)) }
                withAnimation { player.forget(entry) }
            }
            // Ce qui resterait (ajouté entre-temps) : effacé aussi.
            withAnimation { player.clearHistory() }
        }
    }

    /// Ligne de l'historique ; un titre a aussi le menu de l'appui long des listes (« Lire ensuite » ne lance que lui, sans
    /// son mix).
    @ViewBuilder
    private func entryButton(_ entry: HistoryEntry) -> some View {
        let button = Button { open(entry) } label: {
            HStack(spacing: 12) {
                thumb(entry)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.label).lineLimit(1)
                    if !entry.detail.isEmpty {
                        Text(entry.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        if let track = entry.track {
            button.modifier(HistoryTrackMenu(track: track, cover: trackCover(entry)))
        } else {
            button
        }
    }

    /// Pochette d'un titre : celle choisie sur ce téléphone pour un MP3 importé, sinon la sienne.
    private func trackCover(_ entry: HistoryEntry) -> String? {
        entry.trackId.flatMap { $0 < 0 ? player.customCovers["mp3\($0)"] : nil } ?? entry.coverUrl
    }

    @ViewBuilder
    private func thumb(_ entry: HistoryEntry) -> some View {
        switch entry.kind {
        case .query:
            Image(systemName: "clock.arrow.circlepath").font(.title3).foregroundStyle(.secondary).frame(width: 44, height: 44)
        // Pochettes choisies sur ce téléphone (MP3, playlists, Titres aimés), comme partout ailleurs. Titre en cours : marqué
        // sur sa pochette, comme dans les listes.
        case .track:
            CoverView(url: trackCover(entry), side: 44, radius: 4)
                .overlay {
                    if let id = entry.trackId, player.currentId == id {
                        RoundedRectangle(cornerRadius: 4, style: .continuous).fill(.black.opacity(0.5))
                        PlayingBars(playing: player.isPlaying && !player.showFullPlayer)
                    }
                }
        case .card:
            CoverView(url: entry.card.flatMap { player.coverURL(kind: $0.kind, id: $0.id, fallback: $0.coverUrl) },
                      side: 44, radius: 4, round: entry.card?.kind == "artist")
        }
    }

    private func open(_ entry: HistoryEntry) {
        switch entry.kind {
        case .query:
            player.remember(entry) // remonte en tête, comme les titres et les pages
            search(entry.query ?? "")
        case .track:
            player.remember(entry)
            player.playHistoryTrack(entry)
        case .card:
            guard let card = entry.card?.card, let route = Route(card) else { return }
            player.remember(entry)
            openRoute(route)
        }
    }
}
