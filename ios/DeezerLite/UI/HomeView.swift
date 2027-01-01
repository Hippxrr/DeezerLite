import SwiftUI

struct HomeView: View {
    @Environment(Player.self) private var player
    @Environment(\.openRoute) private var openRoute
    @State private var reordering = false
    /// Réglages › Accueil : Flow, titres aimés et épinglés en grille (pochette et nom), au lieu de lignes ; 2, 3 ou 4 par ligne.
    @AppStorage("homeGrid") private var homeGrid = false
    @AppStorage("homeGridColumns") private var columns = 3
    /// Largeur de la page, marges ôtées : taille des carrés de la grille.
    @State private var width: CGFloat = 0

    var body: some View {
        // Calculé une fois par affichage (avant : retrié à chaque lecture, une fois par élément épinglé).
        let items = player.homeItems
        ScrollView {
            // Avant, 28 : à peine plus que les espaces dans une section, elles paraissaient collées.
            VStack(alignment: .leading, spacing: 40) {
                PageTitleBar(title: tr("Accueil"))
                    .padding(.horizontal, 16)
                    .padding(.bottom, -24) // 16 sous le titre de la page
                // Flow, titres aimés, épinglés : appui long puis « Réorganiser l'accueil » pour changer l'ordre. En grille : 2, 3 ou
                // 4 carrés par ligne à la largeur de l'écran (rien avant sa mesure : pas de lignes affichées un instant). Une pile et non un
                // `Group` : les modificateurs d'un `Group` vont à chacun de ses enfants, et sans enfant (grille avant la mesure) la
                // largeur n'était jamais mesurée, la grille ne s'affichait pas au lancement.
                VStack(alignment: .leading, spacing: 0) {
                    if !homeGrid {
                        VStack(spacing: 12) {
                            ForEach(items, id: \.id) { item in row(item, count: items.count) }
                        }
                    } else if width > 0 {
                        let tile = ((width - 12 * CGFloat(columns - 1)) / CGFloat(columns)).rounded(.down)
                        LazyVGrid(columns: Array(repeating: GridItem(.fixed(tile), spacing: 12), count: columns), alignment: .leading, spacing: 20) {
                            ForEach(items, id: \.id) { item in row(item, count: items.count, tile: tile) }
                        }
                    }
                }
                // `minWidth: 0` : une grille mesurée trop large n'élargit pas la page, qui se remesure aussitôt à la bonne taille.
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .animation(.snappy(duration: 0.3), value: items.map(\.id))
                if !player.homeWanted {
                    // Recommandations désactivées dans Réglages : rien n'est demandé à Deezer.
                    EmptyView()
                } else if let all = player.home {
                    let shelves = player.shownShelves(all)
                    // Rangées identifiées par leur contenu, pas leur rang : en masquer une ne donne plus sa place (et son
                    // défilement) à la suivante.
                    ForEach(ShelfSlot.slots(shelves)) { slot in
                        let i = slot.index
                        let kind = shelves[i].kind
                        let hide = { withAnimation { player.updateReco { $0.hidden.append(kind) } } }
                        if kind == "track-mixes" {
                            TrackMixShelf(title: shelves[i].title, cards: shelves[i].items, hideLabel: RecoPrefs.label(kind), onHide: hide)
                        } else {
                            ShelfRow(title: shelves[i].title, cards: shelves[i].items, hideLabel: RecoPrefs.label(kind), onHide: hide)
                        }
                    }
                    .transition(.opacity)
                } else if player.loadFailed.contains("home") {
                    RetryNote { await player.loadHome(force: true) }
                } else {
                    SkeletonShelf()
                    SkeletonShelf()
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 12)
            .animation(.easeOut(duration: 0.25), value: player.home == nil)
        }
        // Mesurée sur la page (l'écran), pas sur la grille : les carrés, de taille fixe, faisaient la largeur de la grille.
        // Une seule mesure trop grande (pendant une transition) élargissait la grille, qui se mesurait ensuite à cette
        // taille : l'accueil restait plus large que l'écran, décalé (« zoomé »), jusqu'au relancement.
        .onGeometryChange(for: CGFloat.self) { max(0, $0.size.width - 32) } action: { width = $0 }
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $reordering) {
            HomeOrderView().modifier(ClosesForShortcut()).environment(player).presentationDetents([.medium, .large])
        }
        .refreshable { await player.loadHome(force: true) }
        .onAppear { player.homePages += 1 }
        .onDisappear { player.homePages -= 1 }
        // Accueil déjà là, relu après une écoute : un échec ne s'affiche pas (rien n'a été demandé).
        .task { await player.loadHome(force: false, quiet: player.home != nil) }
    }

    /// `tile` : côté du carré en grille ; `nil` : en ligne.
    @ViewBuilder
    private func row(_ item: HomeItem, count: Int, tile: CGFloat? = nil) -> some View {
        switch item {
        case .flow:
            Button { player.tapFlow() } label: {
                // Nuage posé par-dessus la carte, hors de son verre : dedans, le verre était recalculé à chaque image de
                // l'animation (iOS 26). Même place qu'avant : la pochette de 64 points, à 10 points du bord (en grille, le carré).
                ItemRow(title: "Flow", subtitle: "", trailing: nil, tile: tile) { FlowArt(side: tile ?? 64) }
                    .overlay(alignment: tile == nil ? .leading : .top) {
                        FlowPulse(side: tile ?? 64).frame(width: tile ?? 64, height: tile ?? 64).padding(.leading, tile == nil ? 10 : 0)
                    }
            }
            .buttonStyle(.pressable)
            .contextMenu {
                Button { withAnimation { player.setFlowOnHome(false) } } label: {
                    Label(tr("Retirer de l'accueil"), systemImage: "rectangle.stack.badge.minus")
                }
                CoverMenu(card: Player.flowCard)
                reorderButton(count)
            }
        case .loved:
            LovedRow(tile: tile) { openRoute(.loved) }
                .contextMenu {
                    DownloadCollectionMenu(card: player.lovedMenuCard)
                    Button { withAnimation { player.setLovedOnHome(false) } } label: {
                        Label(tr("Retirer de l'accueil"), systemImage: "rectangle.stack.badge.minus")
                    }
                    RenameLovedMenu()
                    CoverMenu(card: player.lovedMenuCard)
                    reorderButton(count)
                }
        case .pin(let pin):
            CardRow(card: pin.card, onReorder: count > 1 ? { reordering = true } : nil, tile: tile)
        }
    }

    @ViewBuilder
    private func reorderButton(_ count: Int) -> some View {
        if count > 1 {
            Button { reordering = true } label: { Label(tr("Réorganiser l'accueil"), systemImage: "arrow.up.arrow.down") }
        }
    }
}

/// Ordre du haut de l'accueil : une liste avec des poignées, on glisse chaque élément à sa place.
private struct HomeOrderView: View {
    @Environment(Player.self) private var player
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(player.homeItems, id: \.id) { item in
                        HStack(spacing: 12) {
                            art(item)
                            Text(title(item)).lineLimit(1)
                        }
                    }
                    .onMove { from, to in
                        var ids = player.homeItems.map(\.id)
                        ids.move(fromOffsets: from, toOffset: to)
                        player.setHomeOrder(ids)
                    }
                } footer: {
                    Text(tr("Fais glisser avec les poignées à droite."))
                }
            }
            .environment(\.editMode, .constant(.active))
            .scrollContentBackground(.hidden)
            .sheetBackground()
            .navigationTitle(tr("Réorganiser l'accueil"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("OK") { dismiss() }.fontWeight(.semibold) }
            }
            .sensoryFeedback(.selection, trigger: player.homeItems.map(\.id))
        }
        .tint(Theme.accent)
    }

    @ViewBuilder
    private func art(_ item: HomeItem) -> some View {
        switch item {
        case .flow: FlowArt(side: 40)
        case .loved:
            if let url = player.lovedCover { CoverView(url: url, side: 40, radius: 5) } else { LovedArt(side: 40, radius: 5) }
        case .pin(let pin): CardArt(card: pin.card, side: 40)
        }
    }

    private func title(_ item: HomeItem) -> String {
        switch item {
        case .flow: "Flow"
        case .loved: player.lovedTitle
        case .pin(let pin): pin.card.kind == "mp3" ? player.mp3Title : pin.title
        }
    }
}

/// Titres aimés : la pochette choisie sur Deezer (ou le cœur), comme une playlist.
private struct LovedRow: View {
    @Environment(Player.self) private var player
    /// Côté du carré en grille (voir `HomeView`) ; `nil` : en ligne.
    var tile: CGFloat?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ItemRow(title: player.lovedTitle, subtitle: player.lovedIds.count == 1 ? tr("1 titre") : tr("%@ titres", number(player.lovedIds.count)),
                    tile: tile) {
                if let url = player.lovedCover {
                    CoverView(url: url, side: tile ?? 64, radius: 6)
                } else {
                    LovedArt(side: tile ?? 64, radius: 6)
                }
            }
        }
        .buttonStyle(.pressable)
    }
}

/// « Mixes inspirés par » : des titres en colonnes de 3, qu'on fait défiler sur le côté ; un appui lance le mix du titre.
private struct TrackMixShelf: View {
    @Environment(Player.self) private var player
    let title: String
    let cards: [Card]
    let hideLabel: String
    let onHide: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title3.bold()).padding(.horizontal, 16)
                .contextMenu {
                    Button(role: .destructive, action: onHide) { Label(tr("Masquer « %@ » de l'accueil", hideLabel), systemImage: "eye.slash") }
                }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHGrid(rows: Array(repeating: GridItem(.fixed(64), spacing: 10), count: min(3, cards.count)), spacing: 12) {
                    ForEach(ShelfSlot.slots(cards)) { slot in row(cards[slot.index]) }
                }
                .padding(.horizontal, 16)
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned)
        }
    }

    private func row(_ card: Card) -> some View {
        // Titre en cours : voile et barres animées sur la pochette, nom à la couleur du thème, comme dans une playlist (voir
        // `TrackRow`). Avant, rien ne montrait le titre lancé depuis cette rangée.
        let isCurrent = player.currentId == Int64(bitPattern: card.id)
        return Button { player.playTrackMix(card.id, title: card.title) } label: {
            HStack(spacing: 12) {
                CoverView(url: card.coverUrl, side: 64, radius: 6)
                    .overlay {
                        if isCurrent {
                            RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.black.opacity(0.5))
                            PlayingBars(playing: player.isPlaying && !player.showFullPlayer)
                        }
                    }
                VStack(alignment: .leading, spacing: 2) {
                    Text(card.title).font(.subheadline.weight(.semibold)).lineLimit(1).foregroundStyle(isCurrent ? Theme.accent : .primary)
                    Text(card.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
            }
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        // Colonne un peu plus étroite que l'écran : la suivante dépasse, on voit qu'on peut glisser.
        .containerRelativeFrame(.horizontal) { width, _ in width - 56 }
        .animation(.easeOut(duration: 0.2), value: isCurrent)
    }
}

/// Rangée de l'accueil : son type et son titre (numérotés s'ils se répètent), et sa place dans la liste.
struct ShelfSlot: Identifiable {
    let id: String
    let index: Int

    static func slots(_ shelves: [Shelf]) -> [ShelfSlot] {
        slots(keys: shelves.map { "\($0.kind)|\($0.title)" })
    }

    /// Cartes d'une rangée. Avant, repérées par leur rang : un titre écouté décalait « Écouté récemment », et chaque case
    /// rechargeait la pochette de sa voisine.
    static func slots(_ cards: [Card]) -> [ShelfSlot] {
        slots(keys: cards.map { "\($0.kind)|\($0.id)|\($0.key)" })
    }

    private static func slots(keys: [String]) -> [ShelfSlot] {
        var seen: [String: Int] = [:]
        return keys.indices.map { i in
            let key = keys[i]
            seen[key, default: 0] += 1
            return ShelfSlot(id: "\(key)|\(seen[key] ?? 0)", index: i)
        }
    }
}
