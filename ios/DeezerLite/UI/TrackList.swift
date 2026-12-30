import SwiftUI
import UIKit

/// Position d'une liste de titres gardée quand la page est recréée (recherche dans la liste ouverte ou fermée). Classe
/// simple, que SwiftUI ne surveille pas : la mettre à jour pendant le défilement ne redessine rien.
final class TrackListPosition {
    /// Place (dans la liste lue) du titre en haut de l'écran ; `nil` : haut de la page (en-tête visible).
    var kept: Int?
}

/// Nom de la page dans son en-tête : la liste prévient quand il passe sous la barre du haut, ou en ressort (la page
/// n'affiche son nom en haut qu'à ce moment, comme l'app Deezer). Classe simple : le défilement ne redessine rien.
final class HeaderTitleMark {
    /// Bas du nom, depuis le haut de l'en-tête (mesuré par la page).
    var bottom: CGFloat = 0
    var onPassed: ((Bool) -> Void)?
    fileprivate var passed = false
}

extension EnvironmentValues {
    /// Page d'où partent les lectures lancées dans la page (album, playlist, artiste) : Deezer la reçoit avec chaque écoute
    /// et en tire « Écouté récemment » (voir `ListenContext` dans le cœur).
    @Entry var playFrom: PlayFrom? = nil
}

/// Page faite d'un en-tête puis d'une liste de titres (playlist, album, mix, titres aimés, téléchargements), dans une liste
/// d'iOS comme la file d'attente du lecteur : seules les lignes à l'écran existent, réutilisées en défilant, et la page
/// n'est refaite que si ses titres changent. Avant, une pile SwiftUI : longue à mettre en page dans les grandes playlists,
/// et toutes ses lignes recalculées à chaque mise à jour de la page. Les lignes restent celles de l'app (`TrackRow`).
struct TrackList<Header: View>: View {
    /// Change quand les lignes changent (ordre, recherche, numérotation) : sinon elles ne sont pas refaites. Une autre
    /// liste de titres (page rechargée, titre retiré) est aussi repérée sans lui.
    let key: String
    /// Titres affichés (filtrés par une recherche) et liste lue à l'appui sur l'un d'eux (toute la liste, dans l'ordre).
    let tracks: [Track]
    let list: [Track]
    /// Ordre de l'album : numéro devant chaque titre (de 1 à chaque CD) et CD séparés s'il y en a plusieurs.
    var numbered = false
    /// Recherche tapée : la position de la liste complète n'est pas remplacée par celle des résultats.
    var filtered = false
    /// Texte sous l'en-tête (aucun résultat, liste vide).
    var message: String?
    var likeButton = false
    var hideLiked = false
    var onRemove: ((Track) -> Void)?
    /// Sélection de plusieurs titres (voir `TrackSelection`).
    var selection: TrackSelection?
    /// Position gardée quand la page est recréée.
    var position: TrackListPosition?
    var onRefresh: (() async -> Void)?
    /// Liste reprise au doigt.
    var onDrag: (() -> Void)?
    var titleMark: HeaderTitleMark?
    /// Change quand l'en-tête change (titre, pochette, tri, boutons) : sinon il n'est pas refait ni remesuré à chaque mise
    /// à jour de la page (par exemple à chaque image pendant que le clavier monte). `nil` : refait à chaque fois.
    var headerKey: String?
    @ViewBuilder let header: () -> Header

    var body: some View {
        // Marges des barres (navigation, onglets, mini-lecteur, clavier) lues ici et données à la liste : elle passe sous les
        // barres, comme les pages SwiftUI, et son contenu commence et finit à la bonne place.
        GeometryReader { geo in
            TrackCollection(page: self, header: AnyView(header()), insets: geo.safeAreaInsets)
                .ignoresSafeArea()
        }
    }
}

/// Liste d'iOS qui prévient quand elle arrive dans une fenêtre et à chaque mise en page.
private final class PageCollectionView: UICollectionView {
    var onWindow: (() -> Void)?
    var onLayout: (() -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { onWindow?() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?()
    }
}

/// Ce que les lignes lisent dans l'environnement de la page : une ligne d'une liste d'iOS ne l'hérite pas, il lui est
/// redonné.
private struct RowEnvironment: ViewModifier {
    let player: Player
    let openRoute: (Route) -> Void
    let phase: ScenePhase
    let from: PlayFrom?

    func body(content: Content) -> some View {
        content
            .environment(player)
            .environment(\.playFrom, from)
            .environment(\.openRoute, openRoute)
            .environment(\.scenePhase, phase)
            // Couleur du thème (barres de téléchargement, boutons) : posée sur l'app, elle n'arrive pas jusqu'ici.
            .tint(Theme.accent)
    }
}

/// Case de la liste qui affiche une vue SwiftUI sans tenir compte des zones des barres. La liste passe sous la barre du
/// haut et sous celle des onglets ; avec le conteneur d'iOS (`UIHostingConfiguration`), une case passée sous une barre
/// recevait sa marge : son contenu était poussé contre la ligne voisine (lignes superposées en haut et en bas, pochette
/// de l'en-tête qui descendait sur les titres). Ce conteneur-ci (`UIHostingController`) permet de couper ces marges.
private final class HostingCell: UICollectionViewCell {
    private let host = UIHostingController(rootView: AnyView(EmptyView()))
    /// En-tête et message : hauteur mesurée. Les titres et les CD ont une hauteur fixe (voir `rowsSection`).
    var measured = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        host.safeAreaRegions = []
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: contentView.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            host.view.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func show(_ view: AnyView) {
        guard measured else {
            host.rootView = view
            return
        }
        // Une partie de l'en-tête peut changer de hauteur toute seule (téléchargements en cours, qui suivent leur progression) :
        // la case suit. Avant, « Tout arrêter » laissait un grand vide à leur place.
        host.rootView = AnyView(view.fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { [weak self] height in
                DispatchQueue.main.async {
                    guard let self, self.measured, abs(height - self.bounds.height) > 1 else { return }
                    self.invalidateIntrinsicContentSize()
                }
            })
        // En-tête refait (page rechargée, boutons) : sa hauteur est remesurée.
        invalidateIntrinsicContentSize()
    }

    /// Hauteur de l'en-tête ou du message pour la largeur de la liste.
    override func preferredLayoutAttributesFitting(_ attributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        guard measured, let fitted = attributes.copy() as? UICollectionViewLayoutAttributes else { return attributes }
        fitted.size.height = host.sizeThatFits(in: CGSize(width: attributes.size.width, height: .greatestFiniteMagnitude)).height.rounded(.up)
        return fitted
    }
}

private struct TrackCollection: UIViewRepresentable {
    @Environment(Player.self) private var player
    @Environment(\.openRoute) private var openRoute
    @Environment(\.scenePhase) private var phase
    @Environment(\.playFrom) private var playFrom
    /// Réglages de la page, lus à chaque mise à jour (un `TrackList` de n'importe quel en-tête).
    let key: String
    let tracks: [Track]
    let list: [Track]
    let numbered: Bool
    let filtered: Bool
    let message: String?
    let likeButton: Bool
    let hideLiked: Bool
    let onRemove: ((Track) -> Void)?
    let selection: TrackSelection?
    /// Position gardée (nommée autrement que le modificateur `position` de SwiftUI, que Swift prenait à sa place).
    let memory: TrackListPosition?
    let titleMark: HeaderTitleMark?
    let onRefresh: (() async -> Void)?
    let onDrag: (() -> Void)?
    let headerKey: String?
    let header: AnyView
    let insets: EdgeInsets

    init<H: View>(page: TrackList<H>, header: AnyView, insets: EdgeInsets) {
        key = page.key
        tracks = page.tracks
        list = page.list
        numbered = page.numbered
        filtered = page.filtered
        message = page.message
        likeButton = page.likeButton
        hideLiked = page.hideLiked
        onRemove = page.onRemove
        selection = page.selection
        memory = page.position
        onRefresh = page.onRefresh
        onDrag = page.onDrag
        titleMark = page.titleMark
        headerKey = page.headerKey
        self.header = header
        self.insets = insets
    }

    /// Lu pendant la mise à jour de la vue seulement (plus tard, l'environnement n'est plus valable) : gardé par la liste.
    var environment: RowEnvironment {
        RowEnvironment(player: player, openRoute: openRoute, phase: phase, from: playFrom)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UICollectionView { context.coordinator.makeView(self) }

    func updateUIView(_ view: UICollectionView, context: Context) { context.coordinator.update(self) }

    @MainActor
    final class Coordinator: NSObject, UICollectionViewDelegate {
        /// `disc` : numéro du CD et place de son en-tête (un même CD revenu plus loin ne fait pas deux fois le même
        /// identifiant, ce que la liste d'iOS refuse).
        enum Item: Hashable { case header, message, disc(UInt32, Int), track(String) }

        /// Une ligne : le titre, sa place dans la liste lue et son numéro d'album.
        private struct Row {
            let track: Track
            let index: Int
            let number: Int?
        }

        private var page: TrackCollection!
        private weak var view: PageCollectionView?
        private var dataSource: UICollectionViewDiffableDataSource<Int, Item>!
        private var rows: [String: Row] = [:]
        /// Place dans la liste lue → ligne (pour remettre la liste à sa position).
        private var rowAt: [Int: String] = [:]
        private var trackItems: [String] = []
        /// Ce qui a servi à faire les lignes affichées.
        private var key: String?
        private var tracks: [Track] = []
        private var list: [Track] = []
        private var filtered = false
        /// Ligne à amener en haut dès que la liste a sa taille.
        private var pendingTop: String?
        /// En-tête affiché (voir `TrackList.headerKey`).
        private var shownHeader: String?
        /// Environnement de la page, lu à la dernière mise à jour.
        private var env: RowEnvironment!
        private var envKey = ""

        func makeView(_ page: TrackCollection) -> UICollectionView {
            self.page = page
            env = page.environment
            var config = UICollectionLayoutListConfiguration(appearance: .plain)
            config.showsSeparators = false
            config.backgroundColor = .clear
            // Section 0 : en-tête et message, mesurés par iOS. Section 1 : titres (et CD), à hauteur fixe (voir `rowsSection`).
            let layout = UICollectionViewCompositionalLayout { [weak self] section, environment in
                MainActor.assumeIsolated {
                    if section == 1, let rows = self?.rowsSection(environment) { return rows }
                    return NSCollectionLayoutSection.list(using: config, layoutEnvironment: environment)
                }
            }
            let view = PageCollectionView(frame: .zero, collectionViewLayout: layout)
            view.backgroundColor = .clear
            // Marges des barres posées à la main (voir `TrackList`) : celles d'iOS s'y ajouteraient.
            view.contentInsetAdjustmentBehavior = .never
            view.keyboardDismissMode = .interactive
            view.alwaysBounceVertical = true
            view.delegate = self
            view.onWindow = { [weak self] in self?.adoptBars() }
            view.onLayout = { [weak self] in self?.laidOut() }
            self.view = view

            let cell = UICollectionView.CellRegistration<HostingCell, Item> { [weak self] cell, _, item in
                self?.configure(cell, item)
            }
            dataSource = UICollectionViewDiffableDataSource(collectionView: view) { view, path, item in
                view.dequeueConfiguredReusableCell(using: cell, for: path, item: item)
            }
            if page.onRefresh != nil {
                let refresh = UIRefreshControl()
                refresh.addAction(UIAction { [weak self, weak refresh] _ in
                    Task { @MainActor in
                        await self?.page.onRefresh?()
                        refresh?.endRefreshing()
                    }
                }, for: .valueChanged)
                view.refreshControl = refresh
            }
            return view
        }

        func update(_ page: TrackCollection) {
            self.page = page
            env = page.environment
            applyInsets(page.insets)
            // Arrière-plan ou non, rien de plus : c'est tout ce que lisent les lignes (leurs pochettes). Avant, le Centre de contrôle,
            // le sélecteur d'apps et chaque ouverture ou fermeture du grand lecteur refaisaient les lignes pour rien.
            // Nom de la page aussi : sans lui, une playlist renommée gardait l'ancien dans la file.
            let envNow = "\(env.phase == .background)|\(page.likeButton)|\(page.hideLiked)|\(env.from?.id ?? 0)|\(env.from?.title ?? "")"
            if key != page.key || !Self.same(page.tracks, tracks) || !Self.same(page.list, list) {
                envKey = envNow
                shownHeader = page.headerKey
                rebuild()
            } else {
                // En-tête refait avec l'état de la page (il en dépend : page rechargée, tri, boutons), seulement s'il a changé.
                if page.headerKey == nil || page.headerKey != shownHeader,
                   let path = dataSource.indexPath(for: .header), let cell = view?.cellForItem(at: path) as? HostingCell {
                    shownHeader = page.headerKey
                    configure(cell, .header)
                }
                if envNow != envKey {
                    envKey = envNow
                    reconfigureVisible()
                }
            }
        }

        /// Même liste : même mémoire. Les listes de la page sont gardées telles quelles tant qu'elles ne changent pas (voir
        /// `SortedTracks`) : bien plus rapide que de comparer des milliers de titres à chaque mise à jour.
        private static func same(_ a: [Track], _ b: [Track]) -> Bool {
            a.count == b.count && a.withUnsafeBufferPointer { x in b.withUnsafeBufferPointer { y in x.baseAddress == y.baseAddress } }
        }

        private func rebuild() {
            let wasFiltered = filtered
            let first = key == nil
            let before = trackItems
            key = page.key
            tracks = page.tracks
            list = page.list
            filtered = page.filtered

            // Place de chaque titre affiché dans la liste lue (seulement pendant une recherche, sinon la même). Par « titre +
            // nième apparition », comme les lignes : un doublon est trouvé ou écarté avec l'autre, dans le même ordre. Avant, par
            // titre seul : toucher le second exemplaire dans les résultats lançait le premier.
            var places: [Int64: Int] = [:]
            let position: [String: Int] = tracks.count == list.count ? [:]
                : Dictionary(uniqueKeysWithValues: list.enumerated().map { (i, t) -> (String, Int) in
                    let nth = places[t.id, default: 0]
                    places[t.id] = nth + 1
                    return ("\(t.id)-\(nth)", i)
                })
            // CD inconnu pour certains titres (copie hors ligne en partie téléchargée avant que l'app note les CD) : ni
            // « CD 0 » ni numéros mélangés, une seule numérotation.
            let disks = Set(tracks.map(\.disk))
            let discs = page.numbered && disks.count > 1 && !disks.contains(0)
            var counts: [UInt32: Int] = [:]
            var seen: [Int64: Int] = [:]
            var top: [Item] = [.header]
            if page.message != nil { top.append(.message) }
            var items: [Item] = []
            rows = [:]
            rowAt = [:]
            trackItems = []
            for (i, t) in tracks.enumerated() {
                if discs, i == 0 || tracks[i - 1].disk != t.disk { items.append(.disc(t.disk, i)) }
                // Un même titre peut être deux fois dans une playlist : identité « titre + nième apparition ».
                let nth = seen[t.id, default: 0]
                seen[t.id] = nth + 1
                let id = "\(t.id)-\(nth)"
                var number: Int?
                if page.numbered {
                    let disk = discs ? t.disk : 0
                    counts[disk, default: 0] += 1
                    number = counts[disk]
                }
                let index = position[id] ?? i
                rows[id] = Row(track: t, index: index, number: number)
                if rowAt[index] == nil { rowAt[index] = id }
                trackItems.append(id)
                items.append(.track(id))
            }

            var snapshot = NSDiffableDataSourceSnapshot<Int, Item>()
            snapshot.appendSections([0, 1])
            snapshot.appendItems(top, toSection: 0)
            snapshot.appendItems(items, toSection: 1)
            // Lignes déjà là : refaites avec leurs nouvelles données (numéro, place, titre mis à jour).
            snapshot.reconfigureItems((top + items).filter { dataSource.indexPath(for: $0) != nil })
            // Un titre retiré (de la playlist, ou du téléphone) : il s'efface en douceur. Tout autre changement (tri,
            // recherche, page rechargée) : la liste est remplacée d'un coup, sans animer des milliers de lignes.
            let removal = !first && !wasFiltered && !filtered && trackItems.count == before.count - 1
                && Set(trackItems).isSubset(of: Set(before))
            dataSource.apply(snapshot, animatingDifferences: removal)

            // Liste complète affichée (ouverture de la page, ou recherche effacée) : remise à sa position d'avant.
            if !filtered, first || wasFiltered, let kept = page.memory?.kept, let id = rowAt[kept] {
                pendingTop = id
                view?.setNeedsLayout()
            } else if filtered != wasFiltered, let view {
                // Résultats d'une recherche : en haut.
                view.setContentOffset(CGPoint(x: 0, y: -view.contentInset.top), animated: false)
            }
        }

        /// Titres à hauteur fixe, calculée d'après la taille du texte (pochette de 48 points, ou les deux lignes de texte si
        /// elles sont plus hautes), comme les lignes de `TrackRow`. Avant, iOS mesurait chaque ligne à son arrivée à l'écran,
        /// en partant d'une hauteur estimée bien plus petite : en défilant dans une longue playlist, ces mesures relançaient
        /// la mise en page en boucle, jusqu'à l'arrêt de l'app par iOS (plus de 100 passes imbriquées). Sans mesure, plus de
        /// boucle, et un défilement plus léger.
        private func rowsSection(_ environment: NSCollectionLayoutEnvironment) -> NSCollectionLayoutSection {
            let traits = environment.traitCollection
            func line(_ style: UIFont.TextStyle) -> CGFloat { UIFont.preferredFont(forTextStyle: style, compatibleWith: traits).lineHeight }
            // Marges de la ligne : 7 points en haut et en bas.
            let row = (max(48, line(.body) + line(.subheadline) + 3) + 14).rounded(.up)
            let width = environment.container.effectiveContentSize.width
            // Liste pas encore prête (première mise en page) : aucune ligne.
            let snapshot = dataSource?.snapshot()
            let ids = snapshot.flatMap { $0.indexOfSection(1) == nil ? nil : $0.itemIdentifiers(inSection: 1) } ?? []
            guard ids.contains(where: { if case .disc = $0 { true } else { false } }) else {
                // Que des titres (playlists) : une même hauteur pour toutes les lignes.
                let size = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .absolute(row))
                let group = NSCollectionLayoutGroup.vertical(layoutSize: size, subitems: [NSCollectionLayoutItem(layoutSize: size)])
                return NSCollectionLayoutSection(group: group)
            }
            // Album à plusieurs CD (quelques dizaines de lignes) : « CD 2 » a sa propre hauteur.
            var frames: [NSCollectionLayoutGroupCustomItem] = []
            var y: CGFloat = 0
            for id in ids {
                var height = row
                if case .disc(_, let at) = id { height = (line(.headline) + (at == 0 ? 0 : 14) + 14).rounded(.up) }
                frames.append(NSCollectionLayoutGroupCustomItem(frame: CGRect(x: 0, y: y, width: width, height: height)))
                y += height
            }
            let size = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .absolute(max(y, 1)))
            return NSCollectionLayoutSection(group: NSCollectionLayoutGroup.custom(layoutSize: size) { _ in frames })
        }

        private func reconfigureVisible() {
            guard let view else { return }
            var snapshot = dataSource.snapshot()
            snapshot.reconfigureItems(view.indexPathsForVisibleItems.compactMap { dataSource.itemIdentifier(for: $0) })
            dataSource.apply(snapshot, animatingDifferences: false)
        }

        private func configure(_ cell: HostingCell, _ item: Item) {
            let env = env!
            switch item {
            case .header:
                cell.measured = true
                cell.show(AnyView(page.header.modifier(env)))
            case .message:
                cell.measured = true
                cell.show(AnyView(
                    Text(page.message ?? "").foregroundStyle(.secondary).multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity).padding(.top, 20)
                        .padding(.horizontal, 16).padding(.vertical, 7)
                        .modifier(env)))
            case .disc(let disk, let at):
                cell.measured = false
                cell.show(AnyView(
                    Text(tr("CD %@", "\(disk)")).font(.headline).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, at == 0 ? 0 : 14)
                        .padding(.horizontal, 16).padding(.vertical, 7)
                        .modifier(env)))
            case .track(let id):
                guard let row = rows[id] else { return }
                cell.measured = false
                let remove = page.onRemove.map { remove in { remove(row.track) } }
                cell.show(AnyView(
                    TrackRow(track: row.track, list: list, index: row.index, number: row.number, likeButton: page.likeButton,
                             hideLiked: page.hideLiked, onRemove: remove, selection: page.selection)
                        // État de la ligne (glissement, suivi du téléchargement) propre à ce titre : une case réutilisée
                        // pour un autre titre repart de zéro.
                        .id(id)
                        .padding(.horizontal, 16).padding(.vertical, 7)
                        .modifier(env)))
            }
        }

        private func applyInsets(_ insets: EdgeInsets) {
            guard let view else { return }
            // Bas : 12 points sous la dernière ligne (5 avec sa propre marge), comme avant.
            let atTop = view.contentOffset.y <= -view.contentInset.top + 0.5
            // Haut : suivi seulement en haut de la liste (champ de recherche qui apparaît…). Plus bas, la barre d'un grand
            // titre se replie en défilant et sa hauteur change : la marge refaite à chaque image ferait sauter la liste.
            let top = atTop || view.contentInset.top == 0 ? insets.top : view.contentInset.top
            let new = UIEdgeInsets(top: top, left: 0, bottom: insets.bottom + 5, right: 0)
            guard view.contentInset != new else { return }
            view.contentInset = new
            view.verticalScrollIndicatorInsets = UIEdgeInsets(top: top, left: 0, bottom: insets.bottom, right: 0)
            // En haut de la page (ouverture, champ de recherche qui apparaît) : le haut reste visible sous la barre.
            if atTop { view.contentOffset.y = -new.top }
        }

        /// La page déclare cette liste comme la sienne : la barre du haut et celle des onglets réagissent à son défilement,
        /// comme avec les pages SwiftUI.
        private func adoptBars() {
            guard let view else { return }
            var responder: UIResponder? = view
            while let next = responder?.next {
                if let controller = next as? UIViewController {
                    controller.setContentScrollView(view, for: .top)
                    controller.setContentScrollView(view, for: .bottom)
                    return
                }
                responder = next
            }
        }

        private func laidOut() {
            guard let id = pendingTop, let view, view.bounds.height > 0 else { return }
            pendingTop = nil
            // Hors de la mise en page en cours ; deux fois : les lignes autour ne sont mesurées qu'une fois affichées.
            DispatchQueue.main.async { [weak self] in
                self?.scroll(to: id)
                DispatchQueue.main.async { self?.scroll(to: id) }
            }
        }

        private func scroll(to id: String) {
            guard let view, let path = dataSource.indexPath(for: .track(id)) else { return }
            view.scrollToItem(at: path, at: .top, animated: false)
            view.layoutIfNeeded()
            guard let frame = view.layoutAttributesForItem(at: path)?.frame else { return }
            let bottom = max(-view.contentInset.top, view.contentSize.height + view.contentInset.bottom - view.bounds.height)
            view.contentOffset.y = min(frame.minY - view.contentInset.top, bottom)
        }

        // MARK: Défilement

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { page.onDrag?() }

        /// Titre en haut de l'écran, gardé pendant que l'utilisateur fait défiler la liste complète (voir `TrackListPosition`).
        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            // Nom de la page passé sous la barre du haut (ou revenu) : à chaque défilement, même posé par l'app (page rouverte
            // plus bas).
            if let mark = page.titleMark, mark.bottom > 0, let view, let path = dataSource.indexPath(for: .header),
               let top = view.layoutAttributesForItem(at: path)?.frame.minY {
                let passed = view.contentOffset.y + view.adjustedContentInset.top > top + mark.bottom
                if passed != mark.passed {
                    mark.passed = passed
                    mark.onPassed?(passed)
                }
            }
            guard !filtered, scrollView.isTracking || scrollView.isDecelerating, let memory = page.memory,
                  let view else { return }
            let point = CGPoint(x: view.bounds.midX, y: view.contentOffset.y + view.contentInset.top + 1)
            guard let path = view.indexPathForItem(at: point), let item = dataSource.itemIdentifier(for: path) else { return }
            switch item {
            case .header: memory.kept = nil
            case .track(let id): memory.kept = rows[id]?.index
            case .message, .disc: break
            }
        }

        func scrollViewDidScrollToTop(_ scrollView: UIScrollView) { page.memory?.kept = nil }

        // Les lignes gèrent leurs appuis elles-mêmes (boutons SwiftUI) : la liste ne sélectionne ni ne surligne rien.
        func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt path: IndexPath) -> Bool { false }
        func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt path: IndexPath) -> Bool { false }
    }
}
