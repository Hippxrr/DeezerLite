import AVKit
import Observation
import SwiftUI

/// Glissement horizontal (mini-lecteur, grande pochette). Seul le modificateur qui applique le décalage le lit :
/// le contenu (pochettes, textes) n'est pas reconstruit à chaque mouvement du doigt.
@Observable
final class SlideState {
    var dx: CGFloat = 0
}

/// Deux dernières positions du doigt et leur moment : vitesse réelle au lâcher (fermeture du lecteur).
struct FingerSpeed {
    private var samples: [(x: CGFloat, t: TimeInterval)] = []

    mutating func track(_ x: CGFloat) {
        samples.append((x, ProcessInfo.processInfo.systemUptime))
        if samples.count > 2 { samples.removeFirst() }
    }

    /// Vitesse du doigt sur ses deux derniers mouvements (points par seconde). Celle de `DragGesture` est lissée sur une
    /// période plus longue et sous-estime un lancer rapide : le ressort partait moins vite que le doigt, et la première
    /// image après le lâcher semblait freiner d'un coup. `fallback` si les mesures manquent ou sont trop anciennes.
    mutating func velocity(fallback: CGFloat) -> CGFloat {
        defer { samples = [] }
        guard samples.count == 2 else { return fallback }
        let (a, b) = (samples[0], samples[1])
        let dt = b.t - a.t
        let age = ProcessInfo.processInfo.systemUptime - b.t
        guard dt > 0.002, dt < 0.05, age < 0.05 else { return fallback }
        return (b.x - a.x) / dt
    }
}

struct SlideOffset: ViewModifier {
    let state: SlideState

    func body(content: Content) -> some View {
        content.offset(x: state.dx)
    }
}

/// Mini-lecteur flottant au-dessus des onglets ; appui = lecteur plein écran.
/// Glisser sur le titre : les titres voisins suivent le doigt, comme un carrousel.
struct MiniPlayer: View {
    @Environment(Player.self) private var player
    /// Dans la barre d'onglets : c'est iOS qui dessine la bulle, et la place est plus petite.
    var inBar = false
    /// Barre réduite, à côté des onglets : seulement la pochette, le titre et lecture / pause.
    var compact = false
    /// Réglages > Apparence : barre de progression en bas du mini-lecteur (affichée de base).
    @AppStorage("miniProgress") private var showProgress = true
    /// Titres d'avance pris par le carrousel, transmis au lecteur une fois le geste posé (voir `CarouselSteps`). Ici
    /// plutôt que dans le carrousel : le cœur suit le titre affiché au centre (voir `row`).
    @State private var steps = CarouselSteps()

    init(inBar: Bool = false, compact: Bool = false) {
        self.inBar = inBar
        self.compact = compact
    }

    private var row: some View {
        HStack(spacing: 8) {
            MiniCarousel(cover: inBar ? 34 : 44, steps: steps)
                // Place fixe : au-delà de ces tailles de texte, le titre et l'artiste étaient coupés.
                .dynamicTypeSize(...(inBar ? DynamicTypeSize.large : DynamicTypeSize.xLarge))
                .frame(height: inBar ? 40 : 46)
                .clipped()
            PlayButton(size: inBar ? 16 : 19)
            // Cœur du titre affiché au centre du carrousel. Avant, celui du lecteur : juste après un glissement, il restait
            // un instant celui du titre d'avant (vide, puis plein en même temps que la suite).
            // Épisode de podcast : pas de cœur, lecture / pause va tout à droite (avant, une place vide restait).
            if let t = steps.current(player), t.id != 0, !t.isEpisode, !compact {
                // S'efface tout de suite : il ne suit pas le mini-lecteur qui rétrécit.
                LikeButton(track: t, size: inBar ? 16 : 18, inBar: inBar).frame(width: 36, height: 40)
                    .transition(.opacity.animation(.easeOut(duration: 0.1)))
            }
        }
    }

    /// Collée au bas, même retrait des deux côtés, et découpée par la forme exacte de la bulle :
    /// elle ne peut pas déborder des coins arrondis, quel que soit leur dessin.
    @ViewBuilder
    private func progress<S: Shape>(_ shape: S) -> some View {
        if showProgress {
            progressLine(shape)
        }
    }

    private func progressLine<S: Shape>(_ shape: S) -> some View {
        ProgressLine(height: 2, track: .clear, fill: Theme.accent)
            .padding(.horizontal, 20)
            .frame(maxHeight: .infinity, alignment: .bottom)
            .clipShape(shape)
            .allowsHitTesting(false)
    }

    /// Un appui ouvre le grand lecteur, dans toute la forme de la bulle.
    private func opensPlayer<V: View, S: Shape>(_ view: V, _ shape: S) -> some View {
        view
            .contentShape(shape)
            .onTapGesture { player.showFullPlayer = true }
            .accessibilityAction(named: tr("Ouvrir le lecteur")) { player.showFullPlayer = true }
    }

    @ViewBuilder
    var body: some View {
        if inBar {
            opensPlayer(
                row
                    .padding(.horizontal, compact ? 8 : 12)
                    .frame(maxHeight: .infinity)
                    .overlay { progress(Capsule()) },
                Capsule()
            )
        } else {
            let bubble = RoundedRectangle(cornerRadius: 24, style: .continuous)
            opensPlayer(
                row
                    .padding(.horizontal, 8)
                    .padding(.vertical, 8)
                    // Bulle flottante : verre en fond, le contenu dessiné par-dessus. Contenu dans le verre, celui-ci était
                    // recalculé à chaque image quand le titre glisse (iOS 26.0), comme dans l'ancienne barre de l'app.
                    .background { Color.clear.surface(bubble, interactive: false, material: true) }
                    .overlay { progress(bubble) },
                bubble
            )
            .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
            // Un peu moins large que la barre d'onglets ; ces marges ne réagissent pas au doigt (la liste dessous, si).
            .padding(.horizontal, 30)
        }
    }

}

/// Place sa vue à sa largeur naturelle plus la moitié de la place libre à sa droite (zone d'appui du titre et de l'artiste
/// élargie, avec une marge avant les boutons). Texte plus large que la place : toute la largeur.
private struct HalfGapLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let v = subviews.first else { return .zero }
        let width = proposal.width ?? v.sizeThatFits(.unspecified).width
        return CGSize(width: width, height: v.sizeThatFits(ProposedViewSize(width: width, height: proposal.height)).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let v = subviews.first else { return }
        let natural = min(v.sizeThatFits(.unspecified).width, bounds.width)
        v.place(at: bounds.origin, proposal: ProposedViewSize(width: natural + (bounds.width - natural) / 2, height: bounds.height))
    }
}

/// Titre du mini-lecteur qu'on fait glisser. À part du mini-lecteur : pendant le glissement, seul ce carrousel est
/// redessiné (avant, tout le mini-lecteur pouvait l'être à chaque mouvement du doigt : boutons, barre de progression…).
private struct MiniCarousel: View {
    @Environment(Player.self) private var player
    let cover: CGFloat
    /// Titres d'avance pris par le carrousel (gardés par le mini-lecteur, voir `MiniPlayer.steps`).
    let steps: CarouselSteps
    @State private var slide = SlideState()

    var body: some View {
        let index = steps.base(player)
        let count = player.queue.count
        GeometryReader { geo in
            MiniStrip(width: geo.size.width, steps: steps, cover: cover)
                .modifier(SlideOffset(state: slide))
                .frame(width: geo.size.width, height: geo.size.height, alignment: .leading)
                .overlay {
                    TrackPager(index: index, count: count, coverPixels: Int(cover * UIScreen.main.scale),
                               steps: steps, slide: slide, player: player)
                }
        }
    }
}

/// Geste de la grande pochette (titre voisin, fermeture, appui long), posé au-dessus d'elle et non dedans : il reste en
/// place quand elle part vers la vignette des paroles, et ne pèse pas sur cette animation.
private struct CoverPager: View {
    @Environment(Player.self) private var player
    /// Distance entre deux pochettes.
    let step: CGFloat
    let coverPixels: Int
    let steps: CarouselSteps
    let slide: SlideState
    let pull: PullState
    let onPullEnd: (CGFloat, CGFloat) -> Void
    /// Appui long : enregistre la pochette (voir `NowPlayingView.saveCover`).
    let onLongPress: () -> Void

    var body: some View {
        TrackPager(index: steps.base(player), count: player.queue.count, coverPixels: coverPixels, steps: steps, slide: slide,
                   player: player, cover: TrackPager.Cover(step: step, pull: pull, onPullEnd: onPullEnd, onLongPress: onLongPress))
    }
}

/// Geste du mini-lecteur et de la grande pochette : un défilement par pages d'iOS, vide et invisible, posé sur les titres,
/// qui suivent sa position. L'élan, le freinage et l'élastique en bout de file sont ceux du système. Avant, un geste et un
/// ressort de l'app : au lâcher, la fin du trajet traînait, et un glissement vif dépassait la place du titre puis revenait.
private struct TrackPager: UIViewRepresentable {
    /// Grande pochette seulement : distance entre deux pochettes, lecteur tiré vers le bas, appui long.
    struct Cover {
        let step: CGFloat
        let pull: PullState
        /// Lâcher du lecteur tiré : distance et vitesse vers le bas.
        let onPullEnd: (CGFloat, CGFloat) -> Void
        let onLongPress: () -> Void
    }

    /// Titre au centre et longueur de la file : leur changement replace le défilement (voir `TrackPagerView.place`).
    let index: Int
    let count: Int
    let coverPixels: Int
    let steps: CarouselSteps
    let slide: SlideState
    let player: Player
    /// `nil` : mini-lecteur.
    var cover: Cover?

    func makeUIView(context: Context) -> TrackPagerView { TrackPagerView(steps: steps, slide: slide, player: player, cover: cover) }

    func updateUIView(_ view: TrackPagerView, context: Context) {
        view.coverPixels = coverPixels
        if view.cover?.step != cover?.step { view.setNeedsLayout() }
        view.cover = cover
        view.place()
    }

    /// Lecteur retiré juste après un glissement : le titre déjà arrivé n'est pas perdu.
    static func dismantleUIView(_ view: TrackPagerView, coordinator: ()) { view.finish() }
}

private final class TrackPagerView: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    /// Une page par titre de la file, vides. Mini-lecteur : plus large que cette vue du vide entre deux titres ; ce qui
    /// dépasse à droite ne prend pas les appuis sur lecture / pause.
    private let scroll: UIScrollView
    private let steps: CarouselSteps
    private let slide: SlideState
    private let player: Player
    var cover: TrackPager.Cover?
    var coverPixels = 0
    /// Page du titre affiché au centre.
    private var shown = 0
    /// Défilement replacé par l'app : les titres ne bougent pas.
    private var placing = false
    /// Grande pochette : lecteur tiré vers le bas.
    private let pullPan = UIPanGestureRecognizer()

    private var page: CGFloat { scroll.bounds.width }

    init(steps: CarouselSteps, slide: SlideState, player: Player, cover: TrackPager.Cover?) {
        self.steps = steps
        self.slide = slide
        self.player = player
        self.cover = cover
        scroll = cover == nil ? UIScrollView() : CoverScroll()
        super.init(frame: .zero)
        scroll.isPagingEnabled = true
        scroll.alwaysBounceHorizontal = true
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.scrollsToTop = false // l'appui en haut de l'écran reste à la liste de la page
        scroll.delegate = self
        addSubview(scroll)
        if let cover, let scroll = scroll as? CoverScroll {
            scroll.pull = cover.pull
            scroll.pullPan = pullPan
            scroll.onTouchesOver = { [weak self] in self?.settleIfLeftBetween() }
            // Flou qu'iOS pose de lui-même sous l'heure sur toute zone qui défile : il s'ajoutait au fondu du haut de la pochette,
            // avec une ligne visible à son bord (vidéo du 17 décembre).
            #if compiler(>=6.2)
            if #available(iOS 26.0, *) { scroll.topEdgeEffect.isHidden = true }
            #endif
            pullPan.addTarget(self, action: #selector(pulled))
            pullPan.maximumNumberOfTouches = 1
            pullPan.delegate = self
            addGestureRecognizer(pullPan)
            let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed))
            press.minimumPressDuration = 0.45
            addGestureRecognizer(press)
        } else {
            addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) non utilisé") }

    @objc private func tapped() { player.showFullPlayer = true }

    @objc private func pressed(_ press: UILongPressGestureRecognizer) {
        if press.state == .began { cover?.onLongPress() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = CGSize(width: max(cover?.step ?? bounds.width + MiniStrip.gap, 0), height: bounds.height)
        guard scroll.bounds.size != size else { return }
        // Grande pochette pas bord à bord : page un peu moins large que l'écran, centrée.
        let frame = CGRect(origin: CGPoint(x: cover == nil ? 0 : (bounds.width - size.width) / 2, y: 0), size: size)
        guard scroll.bounds.width != size.width else {
            // Hauteur seule : un glissement en cours continue.
            placing = true
            scroll.frame = frame
            scroll.contentSize.height = size.height
            placing = false
            return
        }
        // Largeur changée en plein glissement (barre réduite, cœur caché pour un épisode) : geste arrêté et titre posé sur
        // l'ancienne largeur. Continué, il serait relu avec la nouvelle : des dizaines de titres d'écart dans une longue file.
        if scroll.isTracking || scroll.isDragging || scroll.isDecelerating || slide.dx != 0 {
            scroll.panGestureRecognizer.isEnabled = false
            scroll.panGestureRecognizer.isEnabled = true
            letGo()
            finish()
        }
        placing = true
        scroll.frame = frame
        placing = false
        place(force: true) // un élan en cours, calculé pour l'ancienne largeur, est arrêté
    }

    /// Défilement mis sur le titre affiché (titre suivant, autre liste), jamais pendant un glissement : sa fin s'en charge.
    func place(force: Bool = false) {
        guard page > MiniStrip.gap, force || !(scroll.isTracking || scroll.isDragging || scroll.isDecelerating || aligning) else { return }
        placing = true
        shown = steps.base(player)
        let size = CGSize(width: page * CGFloat(max(player.queue.count, 1)), height: scroll.bounds.height)
        if scroll.contentSize != size { scroll.contentSize = size }
        let offset = CGPoint(x: page * CGFloat(shown), y: 0)
        if force || scroll.contentOffset != offset { scroll.setContentOffset(offset, animated: false) }
        placing = false
    }

    /// Page la plus proche de la position en cours.
    private var nearest: Int {
        let last = Int((scroll.contentSize.width / page).rounded()) - 1
        return min(max(Int((scroll.contentOffset.x / page).rounded()), 0), max(last, 0))
    }

    /// Titre le plus proche : il devient le titre affiché, sans que rien ne bouge à l'écran.
    private func land() {
        guard page > MiniStrip.gap else { return }
        let delta = nearest - shown
        shown += delta
        steps.take(delta, dx: page * CGFloat(shown) - scroll.contentOffset.x, slide: slide, player: player)
    }

    /// Titres arrêtés : le lecteur est prévenu (lecteur tiré vers le bas : au lâcher, voir `pulled`).
    func finish() {
        aligning = false
        land()
        if slide.dx != 0 { slide.dx = 0 }
        steps.release(player)
        // Lecteur qui se ferme ou remonte : prévenu une fois arrivé, rien ne pèse sur son mouvement.
        if !pulling { steps.notify(player: player, after: .milliseconds(cover != nil && PullState.moving ? 450 : 80)) }
        place()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        aligning = false
        cover?.pull.byCover = true
        steps.hold(player, sliding: true)
        land() // repris en pleine course : compté depuis le titre le plus proche
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !placing, page > MiniStrip.gap else { return }
        let dx = page * CGFloat(shown) - scroll.contentOffset.x
        // Plus loin que le titre voisin : après lui, rien n'est dessiné.
        if abs(dx) > page { return land() }
        if slide.dx != dx { slide.dx = dx }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        letGo()
        steps.hold(player, sliding: true)
        // Pochette qui deviendra voisine, préparée dès le lâcher : le lecteur n'est prévenu qu'à l'arrivée.
        if let url = player.cover(steps.neighbor(player, slide.dx < 0 ? 2 : -2)) {
            CoverLoader.shared.prefetch([url], pixels: coverPixels)
        }
        if !decelerate { finish() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        // Grande pochette rattrapée du doigt en pleine course : elle reste dessous, la fin du geste s'en charge.
        if cover != nil, scroll.isTracking, page > MiniStrip.gap, abs(scroll.contentOffset.x - page * CGFloat(nearest)) > 1 { return }
        finish()
    }
    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) { finish() }

    // MARK: Grande pochette

    /// Pochettes ramenées sur la plus proche par l'app (voir `align`).
    private var aligning = false
    /// Lecteur tiré vers le bas depuis la pochette.
    private var pulling = false

    /// Doigt levé : `PullToClose` reprend la main, au tour suivant (il peut recevoir la fin du même geste juste après).
    private func letGo() {
        guard let pull = cover?.pull else { return }
        DispatchQueue.main.async { pull.byCover = false }
    }

    /// Doigt posé en pleine course puis levé, ou parti vers le bas : les pochettes finissent leur trajet.
    private func align() {
        guard page > MiniStrip.gap else { return }
        let x = page * CGFloat(nearest)
        guard abs(scroll.contentOffset.x - x) > 0.5 else { return }
        aligning = true
        scroll.setContentOffset(CGPoint(x: x, y: 0), animated: true)
    }

    /// Doigt levé : s'il avait arrêté les pochettes en pleine course sans les faire glisser, elles finissent leur trajet.
    private func settleIfLeftBetween() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.pulling, !self.scroll.isTracking, !self.scroll.isDragging, !self.scroll.isDecelerating else { return }
            self.aligning = false
            self.align()
            if !self.aligning { self.finish() }
        }
    }

    /// Lecteur tiré vers le bas depuis la pochette. Mesuré dans la fenêtre : le lecteur qui bouge ne fausse pas la mesure.
    @objc private func pulled(_ pan: UIPanGestureRecognizer) {
        guard let cover else { return }
        let y = pan.translation(in: window).y
        switch pan.state {
        case .began:
            cover.pull.byCover = true
            pulling = true
            // Titres d'avance pris avant ce geste : le lecteur en est prévenu à la fin, rien ne pèse pendant le mouvement.
            steps.hold(player)
            align()
            cover.pull.drag(to: max(0, y))
        case .changed:
            cover.pull.drag(to: max(0, y))
        case .ended:
            cover.onPullEnd(y, pan.velocity(in: window).y)
            pullOver()
        case .cancelled, .failed:
            if cover.pull.held { cover.pull.settle(open: true) }
            pullOver()
        default: break
        }
    }

    private func pullOver() {
        pulling = false
        letGo()
        settleIfLeftBetween()
    }

    /// Vers le bas ou le haut seulement : à l'horizontale, c'est le défilement des pochettes (voir `CoverScroll`).
    override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard gesture === pullPan else { return super.gestureRecognizerShouldBegin(gesture) }
        let t = pullPan.translation(in: window)
        return abs(t.y) > abs(t.x) && !scroll.isDragging
    }

    /// Doigt resté posé après l'appui long : il peut encore tirer le lecteur.
    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        other is UILongPressGestureRecognizer
    }
}

/// Défilement des pochettes du grand lecteur : à l'horizontale seulement, et jamais pendant que le lecteur est tiré vers le bas.
private final class CoverScroll: UIScrollView, UIGestureRecognizerDelegate {
    weak var pull: PullState?
    weak var pullPan: UIGestureRecognizer?
    var onTouchesOver: (() -> Void)?

    override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        if gesture === panGestureRecognizer {
            let t = panGestureRecognizer.translation(in: window)
            if abs(t.y) > abs(t.x) || (pull?.y ?? 0) > 0 || pull?.byCover == true { return false }
        }
        return super.gestureRecognizerShouldBegin(gesture)
    }

    /// Le geste de fermeture du reste du lecteur (voir `PullToClose`) voit aussi ce doigt : il ne doit pas bloquer celui-ci.
    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        gesture === panGestureRecognizer && other !== pullPan
    }

    /// Nouveau doigt, aucun geste en cours : rien n'est resté bloqué d'un geste coupé par iOS (appel, Centre de contrôle).
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        if !isDragging, pullPan?.state == .possible { pull?.byCover = false }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        onTouchesOver?()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        onTouchesOver?()
    }
}

#if compiler(>=6.2.1)
/// Mini-lecteur dans la barre d'onglets : plus compact quand la barre est réduite.
@available(iOS 26.1, *)
struct BarMiniPlayer: View {
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement

    var body: some View {
        MiniPlayer(inBar: true, compact: placement == .inline)
    }
}
#endif

/// Titres d'avance pris par un carrousel (voir `TrackPagerView`). Pendant le trajet, seul le carrousel avance ; le lecteur
/// n'est prévenu qu'une fois le titre arrivé à sa place, en un seul saut même après plusieurs glissements. Avant, il l'était
/// 0,3 s après le lâcher, en plein milieu de l'arrivée du titre suivant : le changement de titre (chargement, listes,
/// lecteur, écran verrouillé) saccadait sa fin de course.
@Observable
final class CarouselSteps {
    var pending = 0
    @ObservationIgnored private var flush: Task<Void, Never>?

    /// Pendant une série, compté depuis le titre du premier pas : le titre en cours peut se terminer au même moment. Avant,
    /// les pas s'ajoutaient alors au suivant, et un titre était sauté.
    @MainActor func base(_ player: Player) -> Int {
        let now = player.shownIndex // toujours lu : les vues suivent la lecture
        _ = caughtUp
        return pending != 0 || (held && pendingQueue == player.queueGeneration) ? pendingStart + pending : now
    }

    /// Titres en train de glisser : ils gardent leur place, même si la lecture passe d'elle-même au suivant (voir `release`).
    @ObservationIgnored private var held = false
    /// Change si la lecture a avancé pendant un glissement : les vues se remettent sur elle.
    private var caughtUp = 0

    /// Titre affiché au centre du carrousel.
    @MainActor func current(_ player: Player) -> Track? {
        let i = base(player)
        guard pending != 0 || i != player.shownIndex else { return player.current }
        return player.queue.indices.contains(i) ? player.queue[i] : player.current
    }

    @MainActor func neighbor(_ player: Player, _ offset: Int) -> Track? {
        let i = base(player) + offset
        return player.queue.indices.contains(i) ? player.queue[i] : nil
    }

    /// File en cours au premier pas de la série (voir `notify`).
    @ObservationIgnored private var pendingQueue = 0
    /// Titre affiché au premier pas de la série.
    @ObservationIgnored private var pendingStart = 0

    /// Doigt posé ou lâché : aucun changement de titre ne tombe pendant le trajet. `sliding` : les titres glissent, leur
    /// départ reste celui du doigt posé. Avant, relu au lâcher : titre fini de lui-même pendant le geste, le suivant était sauté.
    @MainActor func hold(_ player: Player, sliding: Bool = false) {
        flush?.cancel()
        defer { if sliding { held = true } }
        guard pending == 0, !held || pendingQueue != player.queueGeneration else { return }
        pendingQueue = player.queueGeneration
        pendingStart = player.shownIndex
    }

    /// Titres arrivés à leur place.
    @MainActor func release(_ player: Player) {
        guard held else { return }
        held = false
        if pending == 0, pendingStart != player.shownIndex { caughtUp += 1 }
    }

    /// Le titre à `delta` places devient le titre affiché, décalé de `dx` : d'un coup et sans animation, même image à l'écran.
    @MainActor func take(_ delta: Int, dx: CGFloat, slide: SlideState, player: Player) {
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            if delta != 0, player.queue.indices.contains(base(player) + delta) { pending += delta }
            if slide.dx != dx { slide.dx = dx }
        }
    }

    /// Prévient le lecteur, sauf si un nouveau glissement a commencé (sa fin s'en chargera, voir `hold`).
    @MainActor func notify(player: Player, after delay: Duration) {
        flush?.cancel()
        let queue = pendingQueue
        // Gardé par la tâche (pas `weak`) : glisser vers le titre suivant puis fermer le grand lecteur aussitôt détruisait
        // ce carrousel avant l'envoi, et le titre ne changeait pas.
        flush = Task { @MainActor in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, self.pending != 0 else { return }
            // Autre liste lancée entre-temps : les pas comptés concernaient l'ancienne (avant, ils faisaient sauter les
            // premiers titres de la nouvelle).
            guard player.queueGeneration == queue else { self.pending = 0; return }
            let k = self.base(player) - player.shownIndex // 0 : la lecture est déjà arrivée d'elle-même au titre choisi
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                self.pending = 0
                if k != 0 { player.step(k) }
            }
        }
    }
}

/// Titre précédent, en cours et suivant côte à côte (le précédent hors champ à gauche).
private struct MiniStrip: View {
    static let gap: CGFloat = 40
    @Environment(Player.self) private var player
    let width: CGFloat
    let steps: CarouselSteps
    let cover: CGFloat

    var body: some View {
        // Voisins écartés d'un vide : la fin d'un glissement ne laisse jamais voir le bord de la pochette suivante.
        HStack(spacing: Self.gap) {
            MiniInfo(track: steps.neighbor(player, -1), placeholder: "", side: cover).frame(width: width).accessibilityHidden(true)
            MiniInfo(track: steps.current(player), placeholder: tr("Chargement…"), side: cover).frame(width: width)
            MiniInfo(track: steps.neighbor(player, 1), placeholder: "", side: cover).frame(width: width).accessibilityHidden(true)
        }
        .offset(x: -(width + Self.gap))
    }
}

private struct MiniInfo: View {
    @Environment(Player.self) private var player
    let track: Track?
    let placeholder: String
    let side: CGFloat

    var body: some View {
        HStack(spacing: 12) {
            if track != nil || !placeholder.isEmpty {
                if let track, track.id == 0 {
                    // Flow en cours de chargement (titre provisoire, voir `playFlow`) : un indicateur qui tourne.
                    ProgressView().frame(width: side, height: side)
                } else if let track {
                    // Identité liée à la pochette : jamais l'image du titre d'avant pendant une image.
                    CoverView(url: player.cover(track), side: side, radius: 8).id(player.cover(track) ?? "")
                } else {
                    // Chargement : pas de pochette (ni celle de remplacement), juste sa place pour que le texte ne bouge pas.
                    Color.clear.frame(width: side, height: side)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        ExplicitBadge(track?.explicit ?? false, .filled).font(.footnote)
                        Text(track?.title ?? placeholder).font(.subheadline.weight(.semibold)).lineLimit(1)
                    }
                    Text(track?.artist ?? " ").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
    }
}

extension View {
    /// Flèche suivant / précédent grisée et inactive quand il n'y a pas de titre de ce côté. Flèches aplaties en une image
    /// avant d'être pâlies. Avant, chacune était pâlie à part : là où elles se touchent, elles se superposaient en transparence.
    func skipEnabled(_ enabled: Bool) -> some View {
        disabled(!enabled).compositingGroup().opacity(enabled ? 1 : 0.3)
    }
}

/// Progression continue : position relue 2 fois par seconde, et la barre glisse en ligne droite entre deux lectures
/// (animation du système, aucune minuterie à 60 images par seconde). Arrêtée en pause et quand elle est cachée.
struct ProgressLine: View {
    @Environment(Player.self) private var player
    let height: CGFloat
    let track: Color
    let fill: Color

    var body: some View {
        // Toujours à jour, même cachée (2 lectures par seconde) : en tirant le grand lecteur vers le bas, le mini-lecteur se
        // voit dessous, sa barre déjà à la bonne place. Arrêtée pendant que le lecteur était ouvert (essai du zoom), elle y
        // restait à la position de l'ouverture. Nouveau titre : nouvelle barre, sans glissement depuis l'ancien.
        TimelineView(.animation(minimumInterval: 0.5, paused: !player.status.playing)) { ctx in
            let total = max(Double(player.status.durationMs) / 1000, 1)
            let fraction = min(max(player.position(at: ctx.date) / total, 0), 1)
            ZStack(alignment: .leading) {
                track
                // Pendant la lecture, la barre avance par petits pas (moins d'un point toutes les 0,5 s), sans animation :
                // avec un glissement continu entre deux pas, elle était redessinée à chaque image, en permanence, et avec
                // elle tout le verre du mini-lecteur, ce qui ralentissait le glissement des titres et le défilement.
                fill.scaleEffect(x: fraction, anchor: .leading)
                    .animation(player.status.playing ? nil : .easeOut(duration: 0.2), value: fraction)
            }
            .frame(height: height)
            .clipShape(Capsule())
        }
        .frame(height: height)
        .id(player.current?.id)
    }
}

/// Lecture / pause : changement d'icône animé, indicateur pendant le chargement.
struct PlayButton: View {
    @Environment(Player.self) private var player
    let size: CGFloat
    @State private var taps = 0

    var body: some View {
        let _ = player.playingSettled // redessin de rattrapage (voir `Player.status`)
        Button {
            taps += 1
            player.toggle()
        } label: {
            ZStack {
                if player.loading {
                    ProgressView().controlSize(size > 30 ? .large : .regular).tint(.primary)
                } else {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: size, weight: .semibold))
                        // Plus rapide que l'animation d'iOS (demandé) : l'icône suit l'appui sans traîner.
                        .contentTransition(.symbolEffect(.replace, options: .speed(1.8)))
                }
            }
            // Au moins 44 pt de large (mini-lecteur : 32) : un appui un peu à côté ouvrait le lecteur.
            .frame(width: max(size * 2, 44), height: size * 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .sensoryFeedback(.impact(weight: .light), trigger: taps)
        .accessibilityLabel(player.isPlaying ? tr("Pause") : tr("Lecture"))
    }
}

/// Cœur « J'aime » : animé, avec une petite vibration à l'ajout.
struct LikeButton: View {
    @Environment(Player.self) private var player
    let track: Track
    let size: CGFloat
    /// Mini-lecteur dans la barre d'onglets : pas de menu d'iOS (voir `body`).
    var inBar = false
    /// Ajouts faits par un appui : seul cela déclenche le rebond et la vibration (pas l'arrivée sur un titre aimé).
    @State private var likes = 0
    /// Mini-lecteur de la barre : titre à retirer, gardé à l'appui (le titre peut changer pendant que la bulle est ouverte).
    @State private var unlike: Track?

    var body: some View {
        // Épisode de podcast : pas de « J'aime » chez Deezer (la place reste, la mise en page ne bouge pas).
        if track.isEpisode { Color.clear } else { heart }
    }

    private var heart: some View {
        let liked = player.lovedIds.contains(track.id)
        return Button {
            // Déjà aimé : seulement dans le mini-lecteur de la barre (ailleurs, le menu posé par-dessus prend l'appui).
            if liked {
                unlike = track
            } else {
                likes += 1
                player.setLiked(track, true)
            }
        } label: {
            Image(systemName: liked ? "heart.fill" : "heart")
                .font(.system(size: size))
                .foregroundStyle(liked ? Theme.accent : Color.primary)
                .contentTransition(.symbolEffect(.replace))
                .symbolEffect(.bounce, value: likes)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .buttonStyle(.pressable)
        // Déjà aimé : l'appui ouvre le menu d'iOS sur le cœur (voir `UnlikeMenu`). Posé par-dessus le cœur, qui reste le
        // même : ses animations (cœur qui se vide, rebond) ne changent pas.
        // Mini-lecteur de la barre : un menu d'iOS sort de la bulle de verre qui contient le bouton, ici tout le mini-lecteur,
        // qui disparaissait le temps du menu. Bulle d'iOS accrochée au cœur à la place, avec la même ligne rouge.
        .overlay { if liked, !inBar { UnlikeMenu(track: track, player: player) } }
        .confirmationDialog(tr("Retirer des titres aimés"), isPresented: Binding(get: { unlike != nil }, set: { if !$0 { unlike = nil } }),
                            titleVisibility: .hidden, presenting: unlike) { t in
            Button(tr("Retirer des titres aimés"), role: .destructive) { player.setLiked(t, false) }
        }
        .accessibilityLabel(liked ? tr("Retirer des titres aimés") : tr("J'aime"))
        .accessibilityAddTraits(liked ? .isSelected : [])
        .sensoryFeedback(.success, trigger: likes)
    }
}

/// Retrait d'un titre aimé : menu d'iOS ouvert sur le cœur touché, une seule ligne rouge « Retirer des titres aimés ». Avant,
/// une question (« Retirer « … » de « … » ? »), posée par SwiftUI ou, dans les listes d'iOS, par UIKit : deux façons, un
/// long titre, une bulle plus lourde. Bouton d'UIKit : son menu s'ouvre aussi depuis les lignes des listes d'iOS (voir
/// `TrackList`), où SwiftUI ne peut rien présenter.
private struct UnlikeMenu: UIViewRepresentable {
    let track: Track
    let player: Player

    final class Coordinator {
        var track: Track?
        var player: Player?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .custom)
        let coordinator = context.coordinator
        // Titre lu à l'ouverture du menu et gardé : si le titre change pendant qu'il est ouvert (lecteur), c'est bien
        // celui-là qui est retiré, pas le suivant. Menu posé une seule fois : refait, il changerait pendant qu'il est ouvert.
        button.menu = UIMenu(children: [UIDeferredMenuElement.uncached { done in
            guard let t = coordinator.track, let player = coordinator.player else { return done([]) }
            done([UIAction(title: tr("Retirer des titres aimés"), image: UIImage(systemName: "heart.slash"), attributes: .destructive) { _ in
                MainActor.assumeIsolated { player.setLiked(t, false) }
            }])
        }])
        button.showsMenuAsPrimaryAction = true
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        context.coordinator.track = track
        context.coordinator.player = player
    }
}

// MARK: - Lecteur plein écran

/// Rayon des coins de l'écran : le grand lecteur a cette forme, et la garde en haut quand il descend.
enum DisplayCorners {
    /// shortcut: valeur interne d'iOS, lue seulement si elle existe (0 sinon : coins droits) ; à remplacer si Apple en publie une.
    @MainActor static let radius: CGFloat = {
        let key = "_displayCornerRadius"
        guard UIScreen.main.responds(to: NSSelectorFromString(key)) else { return 0 }
        return UIScreen.main.value(forKey: key) as? CGFloat ?? 0
    }()
}

/// Lecteur tiré vers le bas : c'est la vue présentée par iOS (le lecteur entier) qui est déplacée, par une simple
/// translation verticale, et ramenée ou envoyée en bas par un ressort d'UIKit. Le mouvement est fait par le système
/// d'affichage : rien n'est recalculé dans l'app pendant le geste ni pendant le ressort (avant, SwiftUI déplaçait le
/// lecteur à chaque image, et la moindre mise à jour en même temps faisait sauter une image).
@MainActor
final class PullState {
    /// Vue présentée par iOS (voir `PlayerSheet`).
    weak var view: UIView?
    /// Décalage vers le bas (0 = ouvert).
    private(set) var y: CGFloat = 0
    /// Position visée par le ressort en cours.
    private(set) var target: CGFloat = 0
    private var speed = FingerSpeed()
    /// Doigt sur le lecteur (glissement commencé, pas encore lâché).
    private(set) var held = false
    /// Geste en cours mené par la pochette (titre voisin ou fermeture, voir `TrackPagerView`) : `PullToClose`, qui voit le même
    /// doigt, n'y touche pas.
    var byCover = false

    private var height: CGFloat { view?.bounds.height ?? UIScreen.main.bounds.height }

    /// Coins de l'écran (rayon propre à chaque iPhone, 0 sur un écran à coins droits comme le SE) pendant que le lecteur
    /// bouge ; en place, coins droits : il couvre tout l'écran. Avec les coins arrondis en place, la courbe d'iOS ne
    /// tombait pas exactement sur celle de l'écran et un liseré de la page de derrière se voyait dans les angles.
    func round(_ on: Bool) {
        guard let layer = view?.layer else { return }
        layer.cornerRadius = on ? DisplayCorners.radius : 0
        layer.masksToBounds = on
    }

    /// Lecteur hors de sa place (tiré vers le bas, ou ressort en cours) : les travaux prévus après l'ouverture attendent
    /// (voir `waitStill`).
    static var moving = false

    /// Attend que le lecteur soit immobile à sa place (vérifié toutes les 0,1 s). Avant, la file d'attente (environ 60 ms)
    /// et la mise au repos du verre des pages, prévues 0,7 s après l'ouverture, tombaient en plein glissement quand on
    /// tirait le lecteur juste après l'avoir ouvert (vidéo du 4 décembre).
    static func waitStill() async {
        while moving, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
    }

    /// Lecteur tiré par le doigt : vertical seulement, jamais au-dessus de sa place.
    func drag(to y: CGFloat) {
        // Tenu avant d'arrêter le ressort : sa fin coupée ne ferme pas le lecteur repris par le doigt (voir `settle`).
        held = true
        Self.moving = y > 0
        if target != y { view?.layer.removeAllAnimations() } // ressort en cours rattrapé par le doigt
        round(y > 0)
        self.y = y
        target = y
        speed.track(y)
        view?.transform = CGAffineTransform(translationX: 0, y: y)
    }

    /// Lâcher : le ressort part à la vitesse des derniers mouvements du doigt.
    func release(open: Bool, fallback: CGFloat, done: (() -> Void)? = nil) {
        settle(open: open, velocity: speed.velocity(fallback: fallback), done: done)
    }

    /// Geste annulé par le système alors que le lecteur était tiré vers le bas : il revient en place. Après un lâcher
    /// normal, le ressort est déjà parti : rien à faire. Avant, un lâcher pour fermer (tiré ailleurs que sur la pochette)
    /// était pris pour un geste annulé : le lecteur remontait, ou disparaissait d'un coup pendant qu'il remontait.
    func recover() {
        Task { @MainActor in
            await Task.yield()
            if held, y > 0, !byCover { settle(open: true) }
        }
    }

    /// Ressort qui part à la vitesse du doigt, sans rebond : remonte en place, ou descend jusqu'en bas (`done` ensuite).
    func settle(open: Bool, velocity: CGFloat = 0, done: (() -> Void)? = nil) {
        held = false
        guard let view else { Self.moving = false; done?(); return }
        Self.moving = true
        target = open ? 0 : height
        let distance = target - y
        let relative = abs(distance) > 1 ? velocity / distance : 0
        y = target
        let end = target
        UIView.animate(withDuration: open ? 0.45 : 0.32, delay: 0, usingSpringWithDamping: 1,
                       initialSpringVelocity: relative, options: [.allowUserInteraction, .beginFromCurrentState]) {
            view.transform = CGAffineTransform(translationX: 0, y: end)
        } completion: { [weak self] finished in
            // Fermeture coupée par iOS (téléphone verrouillé, appel pendant la descente) : fermé quand même, sauf si le
            // doigt a repris le lecteur ou qu'un autre ressort est parti. Avant, il restait « ouvert » hors de l'écran et l'app ne
            // répondait plus. Remontée coupée : pareil, sinon les coins restaient arrondis.
            guard finished || (self?.held == false && self?.target == end) else { return }
            if open { self?.round(false) }
            Self.moving = false
            done?()
        }
    }
}

/// Grand lecteur présenté par iOS (voir `PlayerCover`) : il monte du bas de l'écran et y redescend, avec les coins de
/// l'écran pendant qu'il bouge ; en place, il couvre tout l'écran. Fermé, il n'existe plus : rien n'est gardé en mémoire
/// ni mis à jour à chaque titre.
struct PlayerSheet: View {
    @Environment(Player.self) private var player
    @State private var pull = PullState()
    /// Marges de l'écran (heure en haut, barre du bas), fixes. Celles d'iOS suivent la position du lecteur : tiré vers le
    /// bas, il n'est plus sous l'heure et sa marge du haut fondait. La pochette pleine largeur, posée sous l'heure, montait
    /// alors avec le doigt (et son fond était refait à chaque image du geste) ; au lâcher, la marge revenait d'un coup avant
    /// la remontée du lecteur, et la pochette retombait : le petit rebond.
    private let screen = PlayerSheet.screenInsets()

    var body: some View {
        NowPlayingView(pull: pull)
            .safeAreaInset(edge: .top, spacing: 0) { Color.clear.frame(height: screen.top) }
            .safeAreaInset(edge: .bottom, spacing: 0) { Color.clear.frame(height: screen.bottom) }
            .ignoresSafeArea(.container, edges: .vertical)
            // Toujours en sombre, quel que soit le mode : son fond est la pochette assombrie (comme Apple Music).
            .environment(\.colorScheme, .dark)
            // Très grandes tailles de texte : bornées, sinon sur un petit iPhone (SE) le bas passait sous la barre.
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .background(SheetHandle(pull: pull))
            // Fond transparent : l'app reste visible dessous quand on tire le lecteur vers le bas.
            .presentationBackground(.clear)
            // Fermé sans le geste (navigation, VoiceOver) : il redescend avec les coins de l'écran.
            .onChange(of: player.showFullPlayer) { _, open in if !open { pull.round(true) } }
    }
}

extension PlayerSheet {
    /// Marges de l'écran de l'app (heure, île, barre du bas).
    static func screenInsets() -> UIEdgeInsets {
        let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        return window?.safeAreaInsets ?? .zero
    }
}

/// Retrouve la vue présentée par iOS (le lecteur entier) et la confie à `PullState`.
private struct SheetHandle: UIViewRepresentable {
    let pull: PullState

    func makeUIView(context: Context) -> SheetProbe {
        let probe = SheetProbe()
        probe.pull = pull
        probe.isUserInteractionEnabled = false
        return probe
    }

    func updateUIView(_ uiView: SheetProbe, context: Context) {}

    final class SheetProbe: UIView {
        weak var pull: PullState?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil, let pull, let presented = presentedController(), let sheet = presented.view else { return }
            sheet.layer.cornerCurve = .continuous
            pull.view = sheet
            // Nouvelle ouverture : rien ne bouge encore (un ressort coupé par la fermeture n'a pas pu le dire).
            PullState.moving = false
            // Coins arrondis pendant qu'il monte, droits une fois en place (voir `PullState.round`).
            pull.round(true)
            if let transition = presented.transitionCoordinator {
                transition.animate(alongsideTransition: nil) { [weak pull] _ in pull?.round(false) }
            } else {
                pull.round(false)
            }
        }

        /// Contrôleur présenté (et non un de ses enfants) : c'est sa vue qu'iOS fait monter et descendre.
        private func presentedController() -> UIViewController? {
            var responder: UIResponder? = self
            while let next = responder?.next {
                if let controller = next as? UIViewController, let presenting = controller.presentingViewController {
                    return presenting.presentedViewController
                }
                responder = next
            }
            return nil
        }
    }
}

struct NowPlayingView: View {
    @Environment(Player.self) private var player
    /// Lecteur tiré vers le bas (voir `PullState`).
    let pull: PullState
    /// Grande pochette, ou à sa place la file d'attente ou les paroles (comme dans Apple Music).
    enum Panel { case cover, queue, lyrics }
    @State private var panel: Panel = .cover
    /// Glissement des pochettes et titres d'avance (voir `CoverCarousel` et `CoverPager`).
    @State private var slide = SlideState()
    @State private var steps = CarouselSteps()
    /// Titre à ajouter à une playlist, gardé à l'appui sur « + » (le titre peut changer pendant le choix).
    @State private var addToPlaylist: Track?
    /// Appuis sur précédent / suivant : leurs flèches avancent d'un cran (voir `SkipArrows`), sans le rond gris d'Apple Music.
    @State private var previousTaps = 0
    @State private var nextTaps = 0
    /// Réglages › Apparence : pochette en haut de l'écran sur toute la largeur, fondue dans le fond.
    @AppStorage("fullBleedCover") private var fullBleed = false
    /// Réglages › Apparence : hauteur de la pochette pleine largeur (voir `BleedShape`).
    @AppStorage(BleedShape.key) private var bleedShape = BleedShape.saved
    /// Réglages › Apparence : pochette haute recadrée sur son sujet plutôt qu'au centre (voir `CoverLoader.focus`).
    @AppStorage("autoCrop") private var autoCrop = false
    /// Sujet de la pochette en cours trouvé : le fond est refait avec le bon cadrage (il l'est d'avance pour les voisines).
    @State private var focusFound = 0
    /// Réglages : un appui long sur la pochette l'enregistre dans Photos (désactivé par défaut : il ne fait rien).
    @AppStorage("saveCoverOnLongPress") private var saveCoverOnLongPress = false
    /// Haut du titre (sous la pochette), mesuré : la pochette pleine largeur descend jusque-là.
    @State private var titleTop: CGFloat = 0
    /// Haut de la grande pochette, mesuré : point de départ de son passage vers la vignette (voir `toThumb`).
    @State private var coverTop: CGFloat = 0
    /// Lecture ou pause au départ de la pochette vers la vignette, gardé jusqu'à son retour complet (voir `show`). Avant, une
    /// lecture / pause paroles ou file ouvertes changeait d'un coup la cible de la vignette, pendant que la taille de la
    /// pochette suivait son propre ressort : la vignette sautait puis tremblait.
    @State private var heldActive: Bool?
    /// Paroles ou file affichées sous l'en-tête : posées une fois la pochette arrivée sur la vignette (voir `show`).
    @State private var shownPanel: Panel = .cover
    /// Appuis sur Paroles, File ou la vignette : une pose de paroles ou de file prévue par un appui dépassé est abandonnée.
    @State private var panelTaps = 0
    /// Grand titre sous la pochette (voir `titleRow` dans `body`) : parti vers l'en-tête avec la pochette ; caché 45 pt au-dessus
    /// de sa place, avant de revenir.
    @State private var titleUp = false
    @State private var titleDown = false
    /// Grand titre effacé (parti avec la pochette, ou pas encore revenu) : son fondu, à part de ses déplacements (voir `titleRow`
    /// dans `body`).
    @State private var titleHidden = false
    /// Départ de la pochette vers la vignette : paroles posées 0,4 s après (la file aussi si elle n'est pas encore prête).
    @State private var leftCover = Date.distantPast
    /// File d'attente construite (0,7 s après l'ouverture du lecteur), gardée cachée sous sa place : à l'appui, elle n'a plus
    /// qu'à apparaître. Avant, construite à chaque ouverture (environ 60 ms bloqués), donc montrée seulement une fois la
    /// pochette arrêtée, vers 0,45 s ; Apple Music la montre dès 0,12 s.
    @State private var queueReady = false
    /// Remet la file sur « À suivre » une fois cachée (voir `show`). Avant, elle rouvrait là où on l'avait laissée, dans l'historique.
    @State private var queueTop = QueueTop()
    /// File montrée (sinon cachée, 40 pt plus bas) ; en train de partir avec le retour à la pochette.
    @State private var queueShown = false
    @State private var queueLeaving = false
    /// Haut des commandes (barre de lecture) et bas de l'en-tête des paroles et de la file, mesurés : place de la file.
    @State private var controlsTop: CGFloat = 0
    @State private var headerBottom: CGFloat = 21 + NowPlayingView.thumb + 14
    var body: some View {
        GeometryReader { geo in
            // Pochette normale presque bord à bord, comme Apple Music (avant : 48 pt de marge, 42 % de la hauteur au plus).
            let side = min(geo.size.width - 40, geo.size.height * 0.46)
            // Pochette pleine largeur : juste sous l'heure (au-dessus, le fond prolonge ses couleurs), sans marge sur les côtés,
            // ses bords haut et bas fondus dans le fond. Le titre et les boutons restent à leur place (celle de la pochette
            // normale reste vide). Paroles ou file ouvertes : elle va se poser sur la vignette, comme l'autre.
            let bleed = fullBleed && panel == .cover
            // Paroles ou file : la pochette va se poser sur la vignette de l'en-tête et y reste ; au retour, elle en repart.
            // Une seule pochette, toujours affichée, comme Apple Music. Avant, la grande pochette disparaissait pendant que
            // la vignette apparaissait : selon le moment, les deux se superposaient, ou la pochette passait sur les paroles.
            let thumbMove = ThumbMove(moved: panel != .cover, target: toThumb(geo, side: side, bleed: fullBleed))
            ZStack(alignment: .top) {
            // Sous la pochette : celle-ci passe par-dessus quand elle part vers la vignette ou en revient.
            queueLayer
            // Sous le titre et les commandes (la pochette pleine largeur descend jusqu'au titre, l'ombre de l'autre aussi).
            coverLayer(geo, side: side, thumbMove: thumbMove)
            // Sur la vignette, l'appui va au bouton de l'en-tête (retour à la pochette), pas au carrousel.
            .allowsHitTesting(panel == .cover)
            VStack(spacing: 0) {
                Color.clear.frame(height: 21) // marge du haut (le lecteur se ferme en le tirant vers le bas)
                if panel != .cover {
                    // Comme Apple Music (mesuré image par image) : l'en-tête apparaît sur place une fois la pochette posée
                    // (0,24 s, en 0,1 s) ; au retour, il part avec elle vers le bas et s'efface tout de suite (au tiers du
                    // trajet). Avant : apparu dès 0,18 s, et parti lentement, sur 160 pt seulement.
                    compactHeader
                        // Pas pendant son départ (il descend) : la file aurait changé de taille à chaque image.
                        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("player")).maxY } action: {
                            if panel != .cover { headerBottom = $0 }
                        }
                        .transition(.asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.1).delay(0.24)),
                                                removal: .carried(titleTop - 93, fade: .easeIn(duration: 0.066))))
                    // Place gardée dès le départ (rien ne bouge quand le contenu arrive) ; paroles posées à l'arrivée de la
                    // pochette (voir `show`), sur place (Apple Music). Paroles <-> file : fondu direct. La file est au-dessous
                    // (voir plus haut).
                    ZStack {
                        if shownPanel == .lyrics {
                            LyricsPanel().transition(.opacity.animation(.easeOut(duration: 0.25)))
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.bottom, 12)
                    // Au retour : poussées par le bas de la pochette qui grandit (même trajet) et avalées par le bas de leur place,
                    // juste au-dessus de la barre de lecture, nettes jusque-là, effacées à la fin (Apple Music, vidéo image par
                    // image). Avant, rien ne les coupait : elles passaient en s'effaçant par-dessus la barre et les boutons.
                    .transition(.asymmetric(insertion: .identity, removal: .carried(max(titleTop - 93, 160), fade: .easeInOut(duration: 0.26), clips: true)))
                } else {
                    Spacer(minLength: 8)
                    if bleed {
                        // Place d'avant gardée : la pochette pleine largeur, qui descend jusqu'au titre, ne change pas. Hauteur
                        // seule : avec la largeur de la pochette, plus large que la place entre les marges, tout le lecteur
                        // s'élargissait et se décalait vers la droite (la pochette précédente dépassait à gauche).
                        Color.clear.frame(height: min(geo.size.width - 48, geo.size.height * 0.42))
                            .allowsHitTesting(false)
                    } else {
                        // Place de la pochette (posée par-dessus, voir plus haut) : mesurée pour l'y mettre.
                        Color.clear.frame(height: side)
                            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("player")).minY } action: { coverTop = $0 }
                            .allowsHitTesting(false)
                    }
                    // Son bas est le haut du titre : mesuré ici, à l'abri du déplacement du titre (voir plus bas).
                    Spacer(minLength: 8)
                        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("player")).maxY } action: {
                            titleTop = $0
                            BleedFit.remember(titleTop: $0, height: geo.size.height)
                        }
                }
                // Toujours là, sans hauteur avec paroles ou file (posé au-dessus des commandes, invisible). Comme Apple Music
                // (mesuré image par image) : il monte avec la pochette vers l'en-tête en s'effaçant, au même ressort ; au
                // retour, il arrive après elle (0,15 s), en descendant de 45 pt et en apparaissant (0,14 s). Avant, il
                // redescendait de l'en-tête avec elle, par-dessus les paroles qui partaient.
                titleRow
                    .legible(grouped: true)
                    .padding(.bottom, 18)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(height: panel == .cover ? nil : 0, alignment: .bottom)
                    // Deux déplacements fixes, animés dans `show` (ressort au départ, fondu 0,15 s après l'appui au retour) : ils
                    // s'additionnent, rien ne saute quand l'un part pendant que l'autre bouge. Avant, un seul, dont la distance
                    // changeait à chaque sens : rouvert pendant le retour du titre, il sautait vers le haut.
                    .modifier(Carried(on: titleUp, lift: 31 - titleTop))
                    .modifier(Carried(on: titleDown, lift: -45))
                    // Effacé au tiers du trajet (0,16 s), de plus en plus vite ; revenu en 0,12 s (voir `Carried`).
                    .animation(titleHidden ? .easeIn(duration: 0.16) : .easeOut(duration: 0.12)) { $0.opacity(titleHidden ? 0 : 1) }
                    .allowsHitTesting(panel == .cover)
                // Contour d'un seul tenant pour la barre et pour les boutons de lecture, comme le titre : avant, posé sur tout le
                // bloc, il était dessiné à part sur chaque texte et chaque icône, en double. Même rendu, moins de dessin (sans
                // effet mesurable sur les images perdues : d'avant, allégé ou sans contour, pareil au diagnostic). La rangée du
                // bas garde un contour par élément : ses boutons ont un fond en verre, qui ne s'affiche pas dans un groupe.
                VStack(spacing: 18) {
                    ScrubBar().id(player.current?.id)
                        .legible(grouped: true)
                    controls.legible(grouped: true)
                        // Lecture / pause hors du groupe, posé sur sa place (au centre, la rangée est symétrique) : son
                        // indicateur de chargement est une vue UIKit, qui ne s'affiche pas dans un groupe (voir `legible`).
                        .overlay { PlayButton(size: 40).legible() }
                    bottomRow.legible()
                }
                // Place de la file, qui ne se voit qu'avec paroles ou file : mesurée seulement là (et une première fois à
                // l'ouverture). Avant, aussi sur la pochette, où les commandes ne sont pas à la même hauteur : chaque appui
                // changeait la mesure et refaisait tout le lecteur une fois de plus (vu au diagnostic), et la file changeait
                // de taille en partant.
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("player")).minY } action: {
                    if panel != .cover || controlsTop == 0 { controlsTop = $0 }
                }
            }
            .padding(.horizontal, 26)
            .padding(.bottom, 4)
            }
            .coordinateSpace(.named("player"))
            .background { bleedBackdrop(geo, shown: bleed) }
            .background {
                // Caché sous le fond pleine largeur (opaque) dès que celui-ci a ses mesures : pas fait pour rien. Avant, il
                // était préparé et redessiné à chaque titre sans jamais se voir.
                if !fullBleed || bleedFit(geo) == nil { ShownCover(steps: steps) { Backdrop(url: $0) } }
            }
        }
        // File préparée une fois l'ouverture du lecteur finie (rien ne bouge), pas pendant un passage vers les paroles ni
        // pendant le retour (`heldActive` gardé jusqu'à la fin du trajet) ; sinon à la fin du retour (voir `show`). Avant,
        // seulement « pochette affichée » : construite en plein retour des paroles (environ 60 ms bloqués).
        .task {
            try? await Task.sleep(for: .seconds(0.7))
            await PullState.waitStill()
            if !Task.isCancelled, panel == .cover, heldActive == nil { queueReady = true }
        }
        .foregroundStyle(.white)
        .contentShape(Rectangle())
        // File ou paroles ouvertes : le geste est coupé pour laisser défiler la liste.
        .modifier(PullToClose(pull: pull, enabled: panel == .cover, onEnd: { pullEnded($0, velocity: $1) }))
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { player.showFullPlayer = false }
        // VoiceOver : fermeture proposée dans les actions (avant, seul le geste d'échappement à deux doigts la permettait).
        .accessibilityAction(named: Text(tr("Fermer le lecteur"))) { player.showFullPlayer = false }
    }

    /// File d'attente, toujours à sa place une fois prête (voir `queueReady`). Au retour, elle descend avec la pochette et
    /// s'efface tout de suite : finie à la moitié du trajet (~0,08 s), comme Apple Music (vidéo image par image). Avant,
    /// effacée seulement à la fin : on la voyait nette sous la grande pochette et le titre. Sortie du `body`, comme `bleedCover`.
    @ViewBuilder
    private var queueLayer: some View {
        if queueReady {
            // Recalculée seulement quand la file change (elle suit le lecteur elle-même) : avant, à chaque redessin du lecteur,
            // 3 fois par appui (vu dans le compte rendu), avec toute sa liste remise à jour.
            QueuePanel(top: queueTop)
                .equatable()
                .padding(.bottom, 12)
                .offset(y: queueShown ? 0 : 40)
                .opacity(queueShown ? 1 : 0)
                .frame(maxWidth: .infinity)
                .frame(height: max(controlsTop - headerBottom, 0))
                .modifier(Carried(on: queueLeaving, lift: max(titleTop - 93, 160), clips: true))
                // Effacée à mi-trajet (0,08 s) ; remise à 1 sans se voir (cachée en même temps, voir `show`).
                .animation(.easeIn(duration: 0.08)) { $0.opacity(queueLeaving ? 0 : 1) }
                .padding(.top, headerBottom)
                .padding(.horizontal, 26)
                .allowsHitTesting(panel == .queue && queueShown)
        }
    }

    /// La pochette et, par-dessus, ses gestes (voir `CoverPager`). Sortie du `body`, comme `bleedCover`.
    @ViewBuilder
    private func coverLayer(_ geo: GeometryProxy, side: CGFloat, thumbMove: ThumbMove) -> some View {
        if fullBleed {
            bleedCover(geo).modifier(thumbMove)
            pager(step: geo.size.width, pixels: CoverLoader.large)
                .frame(height: geo.size.width * (bleedFit(geo)?.zoom ?? 1))
                .offset(y: -geo.safeAreaInsets.top * 0.3) // même place qu'elle (voir `bleedCover`)
        } else {
            // Posée à la place gardée pour elle dans la colonne (voir `body`) ; centrée sur la largeur de l'écran.
            CoverCarousel(side: side, width: geo.size.width, slide: slide, steps: steps, heldActive: heldActive)
                .modifier(thumbMove)
                .offset(y: coverTop)
                // Le temps de mesurer sa place, à l'ouverture du lecteur.
                .opacity(coverTop > 0 ? 1 : 0)
            pager(step: CoverCarousel.step(side: side, width: geo.size.width, bleed: false), pixels: Int(side * UIScreen.main.scale))
                .frame(height: side)
                .offset(y: coverTop)
        }
    }

    /// Pochette pleine largeur, ses bords haut et bas fondus dans le fond. Sortie du `body` : tout dedans, il approchait de
    /// ce que le compilateur sait vérifier à temps.
    private func bleedCover(_ geo: GeometryProxy) -> some View {
        VStack(spacing: 0) {
            CoverCarousel(side: geo.size.width * (bleedFit(geo)?.zoom ?? 1), width: geo.size.width, slide: slide, steps: steps, bleed: true,
                          crop: cropping, asThumb: panel != .cover)
                .mask { Self.bleedMask }
            Spacer(minLength: 0)
        }
        // Collée sous l'heure : la zone réservée en haut (île dynamique comprise) est plus haute que l'heure.
        .offset(y: -geo.safeAreaInsets.top * 0.3)
    }

    private func pager(step: CGFloat, pixels: Int) -> some View {
        CoverPager(step: step, coverPixels: pixels, steps: steps, slide: slide, pull: pull,
                   onPullEnd: { pullEnded($0, velocity: $1) }, onLongPress: { saveCover() })
    }

    /// Bas fondu en courbe douce (pas de départ visible du fondu, comme une ligne). Haut fondu un peu plus long (7 %) : la
    /// jonction avec le fond se fait en douceur, les logos tout en haut restent lisibles. Sous ces fondus, le fond est flou
    /// (voir `CoverLoader.bleedBackdrop`) : la pochette se fond dans un flou d'elle-même, et pendant un changement de titre
    /// on n'y voit que des couleurs floues, jamais la pochette d'avant.
    /// Aussi pour l'Aperçu des Réglages (voir `BleedPreview`).
    fileprivate static let bleedMask = LinearGradient(
        stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.07),
                .init(color: .black, location: 0.7), .init(color: .black.opacity(0.74), location: 0.8),
                .init(color: .black.opacity(0.35), location: 0.88), .init(color: .black.opacity(0.07), location: 0.95),
                .init(color: .clear, location: 1)],
        startPoint: .top, endPoint: .bottom)

    /// Pochette pleine largeur (réglage activé seulement) : son fond, aligné sous elle (mesures de l'écran), par-dessus le fond
    /// habituel. Paroles ou file ouvertes : il reste, encore plus flouté et assombri pour le texte. Avant, il s'effaçait et
    /// l'ancien fond flouté revenait, d'un autre style. Dans son propre `background`, pas avec le fond habituel : posés ensemble, il
    /// prenait la largeur de celui-ci (bien plus large que l'écran) et son image était étirée en largeur, d'où une copie de
    /// la pochette décalée qui se voyait sous son fondu (pattes d'un cheval en double).
    @ViewBuilder
    private func bleedBackdrop(_ geo: GeometryProxy, shown: Bool) -> some View {
        // Mesures pas encore connues (première mise en page) : rien. Hauteur bornée à 3 fois la largeur : une mesure à 0
        // donnait une image de centaines de milliers de pixels de haut (des centaines de Mo, l'app fermée par iOS).
        if fullBleed, let fit = bleedFit(geo) {
            let _ = focusFound // relu une fois le sujet trouvé
            let crop = self.cropping, classic = bleedShape == .whole
            ShownCover(steps: steps) { url in
                let center = crop ? CoverLoader.cropCenter(focus: url.flatMap { CoverLoader.shared.cachedFocus(url: $0) }, zoom: fit.zoom) : 0.5
                ZStack {
                    Backdrop(url: url, tall: fit.tall, inset: fit.inset, zoom: fit.zoom,
                             classic: classic, center: center)
                    // Paroles ou file : sa version floutée, faite d'avance à chaque titre, posée en fondu par-dessus. Avant, le fond
                    // était flouté en direct pendant la transition (voir `CoverLoader.bleedBackdrop`). Fondu au ressort de la
                    // pochette (voir `show`). Avant, son propre fondu de 0,3 s, lent au départ : au retour, la pochette nette
                    // grandissait aux bords francs sur un fond encore flou, qui finissait de redevenir net après son arrivée.
                    Backdrop(url: url, tall: fit.tall, inset: fit.inset, zoom: fit.zoom,
                             classic: classic, center: center, blurred: true)
                        .opacity(shown ? 0 : 1)
                }
                // Sujet pas encore connu (titre lancé sans passer par le carrousel) : cherché ici, puis le fond est refait.
                // Toujours attendu puis relu, même déjà trouvé : avant, s'il l'était entre le dessin du lecteur et le début de
                // cette tâche (par la pochette nette), le fond restait centré sous une pochette décalée.
                .task(id: "\(url ?? "")|\(crop)") {
                    guard crop, let url else { return }
                    if await CoverLoader.shared.focus(url: url) != nil, !Task.isCancelled { focusFound += 1 }
                }
            }
        }
    }

    /// Paroles ou file ouvertes : la grande pochette rétrécit et glisse jusqu'à la vignette de l'en-tête, posée pile dessus
    /// (comme Apple Music) ; au retour, elle en repart. Avant, elle rétrécissait vers son propre coin, loin de la vignette et
    /// pas à sa taille, en s'effaçant : on voyait surtout un flou disparaître sur place.
    private func toThumb(_ geo: GeometryProxy, side: CGFloat, bleed: Bool) -> ThumbTarget {
        let width = max(geo.size.width, 1)
        // Vignette : 26 pt du bord (marges du lecteur), 21 pt du haut (marge du haut).
        if bleed {
            // Pochette carrée entière (plus large que l'écran en Haute, décalée sur son sujet avec le recadrage auto) ramenée
            // à la taille de la vignette, qu'elle recouvre exactement. Avant, seule sa partie à l'écran arrivait (le carrousel
            // la coupe aux bords) : plus étroite que la vignette, décalée, puis effacée avant l'arrivée de la vignette.
            let zoom = bleedFit(geo)?.zoom ?? 1
            let full = width * zoom
            let url = player.cover(player.current)
            let center = cropping ? CoverLoader.cropCenter(focus: url.flatMap { CoverLoader.shared.cachedFocus(url: $0) }, zoom: zoom) : 0.5
            let left = (width - full) / 2 + (0.5 - center) * full // bord gauche de la pochette entière (voir `FocusShift`)
            let raised = geo.safeAreaInsets.top * 0.3 // remontée sous l'heure (voir `bleedCover`)
            let scale = Self.thumb / full
            return ThumbTarget(
                scale: scale, x: 26 - scale * left, y: 21 + scale * raised,
                // Au repos, le haut remonté sous l'heure reste visible ; posée, la pochette carrée entière.
                rest: EdgeInsets(top: -geo.safeAreaInsets.top, leading: 0, bottom: 0, trailing: 0),
                landed: EdgeInsets(top: -raised, leading: left, bottom: geo.size.height - full + raised, trailing: width - left - full),
                radius: 8 / scale,
                whole: ThumbTarget.Whole(url: url, frame: CGRect(x: left, y: -raised, width: full, height: full)))
        } else {
            // Pochette normale, réduite en pause (voir `CoverCarousel`), centrée sur la largeur de l'écran (son cadre). Avant, la
            // réduction n'était pas comptée : en pause, elle arrivait à côté de la vignette.
            // Lecture ou pause lue seulement pendant le trajet (`heldActive`, posé à son départ) : au repos, la cible ne sert pas
            // (avancement nul). Avant, lue à chaque affichage : chaque lecture / pause et chaque début de titre redessinait
            // tout le lecteur.
            let shown = side * (heldActive ?? true ? 1 : 0.8)
            let inset = (side - shown) / 2
            let margin = (width - side) / 2 // entre le bord de l'écran et la pochette
            let scale = Self.thumb / max(shown, 1)
            return ThumbTarget(
                scale: scale, x: 26 - scale * (margin + inset), y: 21 - coverTop - scale * inset,
                // Au départ, découpe à 30 pt autour de la pochette : l'ombre reste visible, pas les pochettes voisines du
                // carrousel (à 32 pt au moins), qui sinon suivaient en petit. Posée : la pochette seule.
                rest: EdgeInsets(top: -60, leading: margin - 30, bottom: -60, trailing: margin - 30),
                landed: EdgeInsets(top: inset, leading: margin + inset, bottom: inset, trailing: margin + inset),
                radius: 8 / scale,
                whole: nil)
        }
    }

    /// Côté de la vignette de l'en-tête (paroles et file).
    private static let thumb: CGFloat = 64

    /// Recadrage auto : seulement pour la pochette haute, la seule coupée sur les côtés.
    private var cropping: Bool { autoCrop && bleedShape == .tall }

    /// Mesures du fond pleine largeur (voir `BleedFit`).
    private func bleedFit(_ geo: GeometryProxy) -> BleedFit? { BleedFit(geo, titleTop: titleTop, shape: bleedShape) }

    /// Lâcher du lecteur tiré vers le bas (voir `PullToClose`) : il se ferme ou revient en place.
    /// `y` et `velocity` : distance et vitesse vers le bas (arrivée prévue : un quart de seconde plus loin, comme SwiftUI).
    private func pullEnded(_ y: CGFloat, velocity: CGFloat) {
        let close = y > 140 || y + velocity / 4 > 260 || velocity > 800
        // Le ressort repart à la vitesse du doigt, dans un sens comme dans l'autre. À la fermeture, le reste de l'app
        // (mini-lecteur, pochettes, barres) n'est mis à jour qu'une fois le lecteur arrivé en bas : rien ne pèse
        // sur l'animation.
        if close {
            pull.release(open: false, fallback: velocity) {
                // Déjà en bas : retiré sans l'animation d'iOS (elle repartirait du haut).
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) { player.showFullPlayer = false }
            }
        } else {
            pull.release(open: true, fallback: velocity)
        }
    }

    /// Appui long sur la pochette : enregistrée dans Photos, si le réglage est activé.
    private func saveCover() {
        guard saveCoverOnLongPress else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        player.saveCurrentCoverToPhotos()
    }

    private var titleRow: some View {
        HStack(alignment: .center, spacing: 10) {
            Group {
                if let t = player.current, t.id != 0 {
                    // Appui sur le titre ou l'artiste : choisir lequel ouvrir (tous ceux d'un feat), l'album, les crédits ou le
                    // partage. Avant, seul l'artiste réagissait. La zone va jusqu'à la moitié de la place libre à droite du
                    // texte : une marge reste avant le « + » et le cœur.
                    HalfGapLayout {
                        // Menu ouvert par un bouton d'iOS invisible posé sur le titre (voir `TitleMenuButton`). Avant, un
                        // `Menu` SwiftUI : iOS 26 laissait un rectangle gris sur la zone d'appui une fois le menu refermé.
                        titleTexts(t)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .overlay { TitleMenuButton(track: t, player: player) }
                    }
                } else if let t = player.current {
                    // Flow en chargement (« Chargement… ») : pas de menu, il n'y a ni artiste ni crédits à ouvrir.
                    titleTexts(t)
                }
            }
            .id(player.current?.id)
            .transition(.opacity)
            .frame(maxWidth: .infinity, alignment: .leading)
            // Paroles ou file : le titre est caché, la bulle s'ouvre depuis le « + » de l'en-tête (voir `compactHeader`).
            trackButtons(size: 22, presents: panel == .cover)
        }
        .animation(.easeOut(duration: 0.25), value: player.current?.id)
    }

    /// Titre (réduit pour tenir sur la ligne plutôt que coupé par « … ») et artiste, sous la pochette.
    private func titleTexts(_ t: Track) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 7) {
                ExplicitBadge(t.explicit, .filled).font(.body)
                Text(t.title).font(.title3.weight(.bold)).lineLimit(1).minimumScaleFactor(0.5)
            }
            .foregroundStyle(.white)
            Text(t.artist).font(.title3).foregroundStyle(.white.opacity(0.65)).lineLimit(1).minimumScaleFactor(0.6)
        }
    }

    /// En-tête réduit quand la file d'attente ou les paroles sont ouvertes. Un appui sur la petite pochette ou sur le
    /// titre ferme le panneau et revient à la pochette en grand (le « + » et le cœur gardent leur propre action).
    private var compactHeader: some View {
        HStack(spacing: 14) {
            Button { show(.cover) } label: {
                HStack(spacing: 14) {
                    // Place de la vignette : la pochette du lecteur vient s'y poser (voir `toThumb`).
                    Color.clear.frame(width: Self.thumb, height: Self.thumb)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            ExplicitBadge(player.current?.explicit ?? false, .filled).font(.subheadline)
                            Text(player.current?.title ?? "").font(.headline).lineLimit(1).minimumScaleFactor(0.6)
                        }
                        Text(player.current?.artist ?? "").font(.subheadline).foregroundStyle(.white.opacity(0.65)).lineLimit(1).minimumScaleFactor(0.7)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                // Toute la zone réagit, espace vide à droite du titre compris.
                .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .accessibilityHint(tr("Revient à la pochette"))
            trackButtons(size: 20, arrow: .top)
        }
        .padding(.bottom, 14)
    }

    /// « + » (petite bulle de playlists, accrochée au bouton) et cœur.
    @ViewBuilder
    /// `presents` : ce « + » ouvre la bulle (un seul à la fois). Avant, le titre caché (paroles ou file) gardait la sienne,
    /// reliée au même choix que celle de l'en-tête : les deux s'ouvraient ensemble.
    /// `arrow` : bord de la bulle où est sa flèche ; `.top`, elle s'ouvre sous le bouton. Avant, toujours au-dessus : dans
    /// l'en-tête, en haut de l'écran, elle n'avait pas la place et s'affichait écrasée.
    private func trackButtons(size: CGFloat, presents: Bool = true, arrow: Edge = .bottom) -> some View {
        if let t = player.current, t.id != 0 {
            Button { addToPlaylist = t } label: {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: size + 4))
                    .symbolRenderingMode(.hierarchical)
                    .frame(width: 40, height: 44)
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(tr("Ajouter à une playlist"))
            .popover(item: presents ? $addToPlaylist : .constant(nil), arrowEdge: arrow) { picked in
                PlaylistPicker(track: picked) { addToPlaylist = nil }
                    .environment(player)
                    .presentationCompactAdaptation(.popover)
                    .preferredColorScheme(.dark)
            }
            // Épisode de podcast : pas de playlist (Deezer n'y accepte que des titres).
            .opacity(t.isEpisode ? 0 : 1)
            .disabled(t.isEpisode)
            LikeButton(track: t, size: size).frame(width: 40, height: 44)
        }
    }

    /// Mode de répétition lu par VoiceOver (« Répéter » éteint et « Répéter la file » ont la même icône).
    private var repeatLabel: String {
        switch player.repeatMode {
        case .off: tr("Répéter : désactivé")
        case .all: tr("Répéter la file")
        case .one: tr("Répéter le titre")
        }
    }

    @ViewBuilder
    private var controls: some View {
        if player.current?.isEpisode == true { episodeControls } else { trackControls }
    }

    /// Podcast : −15 s et +30 s autour de lecture / pause ; précédent et suivant sur les côtés, à la place de répéter et
    /// aléatoire.
    private var episodeControls: some View {
        HStack {
            episodeButton("backward.end.fill", size: 18, side: 44, label: tr("Titre précédent")) { player.previous() }
                .skipEnabled(player.hasPrevious)
            Spacer()
            episodeButton("gobackward.15", size: 32, side: 64, label: tr("Reculer de 15 secondes")) { player.jump(by: -15) }
            Spacer()
            Color.clear.frame(width: 80, height: 80) // place du bouton lecture / pause, posé par-dessus (voir `body`)
            Spacer()
            episodeButton("goforward.30", size: 32, side: 64, label: tr("Avancer de 30 secondes")) { player.jump(by: 30) }
            Spacer()
            episodeButton("forward.end.fill", size: 18, side: 44, label: tr("Titre suivant")) { player.next() }
                .skipEnabled(player.hasNext)
        }
        .buttonStyle(.pressable)
    }

    private func episodeButton(_ icon: String, size: CGFloat, side: CGFloat, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: size, weight: .medium)).frame(width: side, height: side).contentShape(Rectangle())
        }
        .accessibilityLabel(label)
    }

    private var trackControls: some View {
        HStack {
            // Flow : file sans fin, répéter ou mélanger n'a pas de sens. « Je n'aime pas » et les styles de Flow à leur place.
            if player.isFlow {
                DislikeButton()
            } else {
                Button { player.cycleRepeat() } label: {
                    Image(systemName: player.repeatMode == .one ? "repeat.1" : "repeat").font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(player.repeatMode == .off ? Color.white.opacity(0.5) : Theme.accent)
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel(repeatLabel)
            }
            Spacer()
            Button { previousTaps += 1; player.previous() } label: {
                SkipArrows(forward: false, taps: previousTaps).frame(width: 64, height: 64)
            }
            .accessibilityLabel(tr("Titre précédent"))
            .skipEnabled(player.hasPrevious)
            Spacer()
            Color.clear.frame(width: 80, height: 80) // place du bouton lecture / pause, posé par-dessus (voir `body`)
            Spacer()
            Button { nextTaps += 1; player.next() } label: {
                SkipArrows(forward: true, taps: nextTaps).frame(width: 64, height: 64)
            }
            .accessibilityLabel(tr("Titre suivant"))
            .skipEnabled(player.hasNext)
            Spacer()
            if player.isFlow {
                FlowStylesButton()
            } else {
                Button { player.toggleShuffle() } label: {
                    ShuffleIcon(on: player.shuffle)
                        .accessibilityLabel(player.shuffle ? tr("Aléatoire : activé") : tr("Aléatoire : désactivé"))
                        .foregroundStyle(player.shuffle ? Theme.accent : Color.white)
                        .opacity(player.shuffle ? 1 : 0.5)
                        .animation(.easeOut(duration: 0.2), value: player.shuffle)
                        .frame(width: 44, height: 44)
                }
                .sensoryFeedback(.impact(weight: .light), trigger: player.shuffle)
            }
        }
        .buttonStyle(.pressable)
    }

    private var bottomRow: some View {
        HStack {
            // Épisode de podcast : pas de paroles, la vitesse de lecture à leur place.
            if player.current?.isEpisode == true {
                SpeedButton()
            } else {
                LyricsButton(on: panel == .lyrics) { show(panel == .lyrics ? .cover : .lyrics) } choose: {
                    if panel != .lyrics { show(.lyrics) }
                }
            }
            Spacer()
            SoundMenuButton()
            Spacer()
            panelButton(.queue, icon: "list.bullet")
        }
        .padding(.horizontal, 20)
    }

    /// Ressort sans rebond, rapide comme Apple Music : la pochette est sur la vignette en 0,25 s environ. Lecture ou pause
    /// figée dès qu'elle quitte la pochette, libérée une fois revenue (la taille suit alors, à sa place).
    ///
    /// Depuis la pochette, paroles ou file posées une fois la pochette arrêtée sur la vignette et l'en-tête apparu (0,4 s),
    /// comme les paroles d'Apple Music (0,46 s). Leur construction bloque environ 65 ms (mesuré) : rien ne bouge alors. Avant,
    /// construites à l'appui (2 à 3 images sautées au départ), puis à 0,28 s (2 images sautées pendant l'atterrissage et le
    /// fondu de l'en-tête). Les paroles sont demandées dès l'appui.
    private func show(_ target: Panel) {
        panelTaps &+= 1
        let tap = panelTaps
        let from = panel
        if from == .cover {
            leftCover = Date()
            // File remise cachée à sa place, sans animation : un départ encore en cours (retour puis réouverture aussitôt) est
            // coupé, elle s'effaçait déjà.
            queueShown = false
            queueLeaving = false
        }
        if target == .lyrics, let track = player.current, track.id != 0 { Task { _ = try? await player.lyrics(track) } }
        // File : pochettes des premières lignes préparées dès l'appui (aussi en venant des paroles). Avant, chargées une fois
        // la file affichée, pendant son fondu : elles apparaissaient une à une (scintillement).
        if target == .queue {
            let covers = player.queue.dropFirst(player.queueIndex + 1).prefix(15)
                .compactMap { player.cover($0) }
            CoverLoader.shared.prefetch(covers, pixels: Int(44 * UIScreen.main.scale))
        }
        if target != .cover {
            // Pochette encore en route (paroles -> file pendant le trajet, ou pochette -> paroles -> pochette -> paroles) :
            // posées à son arrivée, par le dernier appui seulement. Avant, une pose prévue par un appui dépassé, ou le
            // changement paroles <-> file en route, les mettait par-dessus la pochette qui bougeait encore.
            // Depuis la pochette, `shownPanel` est remis à `.cover` plus bas (avec le départ) : la pose attend toujours.
            let wait = 0.4 - Date().timeIntervalSince(leftCover)
            if from != .cover, shownPanel != .cover || wait <= 0 {
                shownPanel = target
            } else {
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(wait))
                    if panelTaps == tap { shownPanel = target }
                }
            }
        }
        // File : déjà prête, elle monte en apparaissant pendant que la pochette part (0,12 s, en 0,15 s, comme Apple Music) ;
        // depuis les paroles, tout de suite, en fondu avec elles. Pas encore prête (appui juste après l'ouverture du lecteur) :
        // construite une fois la pochette arrêtée, comme les paroles, et montrée au tour suivant.
        if target == .queue {
            Task { @MainActor in
                if !queueReady {
                    if from == .cover { try? await Task.sleep(for: .seconds(max(0, 0.4 - Date().timeIntervalSince(leftCover)))) }
                    guard panelTaps == tap else { return }
                    queueReady = true
                    try? await Task.sleep(for: .seconds(0.02))
                } else if from == .cover {
                    try? await Task.sleep(for: .seconds(0.12))
                }
                guard panelTaps == tap else { return }
                withAnimation(.easeOut(duration: from == .cover ? 0.15 : 0.25)) { queueShown = true }
            }
        } else if from == .queue, target == .lyrics {
            withAnimation(.easeOut(duration: 0.25)) { queueShown = false }
        }
        withAnimation(.spring(response: 0.3, dampingFraction: 1)) {
            // Ici, avec le départ, et non à part au début : des changements hors de cette animation sont appliqués dans un
            // passage à eux, le lecteur était refait une fois de plus à l'appui (vu au diagnostic). Sans effet visible : le
            // panneau entre sans paroles, la lecture ou pause gardée est celle affichée.
            if from == .cover {
                if heldActive == nil { heldActive = player.isPlaying || player.loading }
                shownPanel = .cover
            }
            panel = target
            if target != .cover {
                titleUp = true
                titleHidden = true
            }
            if from == .queue, target == .cover { queueLeaving = true }
        } completion: {
            if panel == .cover { heldActive = nil }
            // Partie : remise cachée à sa place, sans animation (invisible), par le dernier appui seulement. Pas encore prête
            // (retour pendant les 0,7 s de l'ouverture) : construite maintenant, plus rien ne bouge.
            if target == .cover, panelTaps == tap {
                queueShown = false
                queueLeaving = false
                queueReady = true
            }
            if from == .queue, target != .queue, panelTaps == tap { queueTop.show?() }
        }
        // Grand titre : revient après la pochette, d'un peu plus haut (Apple Music), par le dernier appui seulement. Attente
        // avant l'animation, pas dans l'animation : avec `.delay`, le fondu gardait l'ancien déplacement (jusqu'à l'en-tête)
        // et le titre redescendait de la moitié de l'écran au lieu de 45 pt (vu sur la vidéo).
        if target == .cover {
            if Date().timeIntervalSince(leftCover) < 0.2 {
                // Retour avant qu'il ait fini de s'effacer (0,17 s) : il redescend avec la pochette, sans disparaître d'un coup.
                withAnimation(.spring(response: 0.3, dampingFraction: 1)) {
                    titleUp = false
                    titleDown = false
                    titleHidden = false
                }
            } else {
                // Invisible : remis sous la pochette, caché 45 pt plus haut, sans animation.
                titleUp = false
                titleDown = true
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(0.15))
                    guard panelTaps == tap else { return }
                    withAnimation(.easeOut(duration: 0.14)) {
                        titleDown = false
                        titleHidden = false
                    }
                }
            }
        }
    }

    /// File : un appui ouvre le panneau, un second revient à la pochette (paroles : voir `LyricsButton`).
    private func panelButton(_ target: Panel, icon: String) -> some View {
        let on = panel == target
        return Button { show(on ? .cover : target) } label: {
            PanelIcon(icon: icon, on: on)
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(tr("File d'attente"))
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

private struct PanelIcon: View {
    let icon: String
    let on: Bool

    var body: some View {
        Image(systemName: icon)
            .font(.system(size: 18, weight: .semibold))
            .foregroundStyle(on ? Theme.accent : Color.white.opacity(0.75))
            .frame(width: 44, height: 44)
            // Tout le carré réagit. Avant, seulement le dessin (environ 22 × 15 pt) : un appui à côté ne faisait rien.
            .contentShape(Rectangle())
            .background {
                if on { Color.clear.surface(RoundedRectangle(cornerRadius: 10, style: .continuous), interactive: false, material: true) }
            }
    }
}

/// Paroles : un appui ouvre le panneau, un second revient à la pochette ; un appui long choisit leur source, Deezer,
/// LRCLIB ou Genius, pour le titre en cours. Bulle d'iOS, comme le bouton « Son » : avant, avec un `Menu` SwiftUI, iOS 26 laissait un
/// carré sombre sur le bouton (comme sur le titre, voir `TitleMenuButton`) et mettait la coche à gauche.
private struct LyricsButton: View {
    @Environment(Player.self) private var player
    let on: Bool
    let toggle: () -> Void
    /// Source choisie : paroles ouvertes si elles ne le sont pas.
    let choose: () -> Void
    @State private var open = false

    var body: some View {
        // Doigt levé après l'appui long : la bulle est ouverte, les paroles ne s'ouvrent pas en plus.
        Button { if !open { toggle() } } label: {
            PanelIcon(icon: "quote.bubble", on: on)
        }
        .buttonStyle(.pressable)
        .simultaneousGesture(LongPressGesture(minimumDuration: 0.4).onEnded { _ in
            if let id = player.current?.id, id != 0 { open = true }
        })
        .sensoryFeedback(.impact(weight: .medium), trigger: open) { _, now in now }
        .accessibilityLabel(tr("Paroles"))
        .accessibilityAddTraits(on ? .isSelected : [])
        .popover(isPresented: $open, arrowEdge: .bottom) {
            sources
                .presentationCompactAdaptation(.popover)
                .preferredColorScheme(.dark)
        }
    }

    private var sources: some View {
        let id = player.current?.id ?? 0
        let shown = player.lyricsSource(id)
        return VStack(alignment: .leading, spacing: 0) {
            Text(tr("Paroles")).font(.subheadline).foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            ForEach(Player.LyricsSource.allCases, id: \.self) { source in
                Divider()
                Button {
                    open = false
                    guard id != 0 else { return }
                    player.chooseLyrics(source, for: id)
                    choose()
                } label: {
                    HStack {
                        Text(source.name).foregroundStyle(Color.primary)
                        Spacer()
                        if source == shown { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Theme.accent) }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
            }
        }
        .frame(width: 210)
    }
}

/// Glissement vertical n'importe où sur le lecteur : tout le lecteur descend. Mesuré dans le repère de l'écran : le lecteur
/// qui bouge ne fausse pas la mesure. File ou paroles ouvertes (`enabled` faux) : coupé pour laisser défiler la liste.
/// À part du lecteur : poser ou lever le doigt ne redessine que ce petit morceau. Avant, l'état « doigt posé » était dans
/// le lecteur, refait en entier (titre, boutons, barre) au début et à la fin du geste : une image sautée au lâcher.
private struct PullToClose: ViewModifier {
    let pull: PullState
    let enabled: Bool
    let onEnd: (CGFloat, CGFloat) -> Void
    /// Doigt posé sur le lecteur : revient à `false` même si le système annule le geste, sans `onEnded`.
    @GestureState private var pulling = false

    func body(content: Content) -> some View {
        content
            .gesture(
                DragGesture(minimumDistance: 8, coordinateSpace: .global)
                    .updating($pulling) { _, state, _ in state = true }
                    .onChanged { v in
                        guard !pull.byCover, v.translation.height > abs(v.translation.width) || pull.y > 0 else { return }
                        pull.drag(to: max(0, v.translation.height))
                    }
                    .onEnded { v in
                        guard pull.held, !pull.byCover, pull.y > 0 else { return }
                        onEnd(v.translation.height, v.velocity.height)
                    },
                including: enabled ? .all : .subviews)
            .onChange(of: pulling) { _, on in if !on { pull.recover() } }
    }
}

extension Track {
    /// Artistes proposés par « Aller à l'artiste » : tous ceux d'un feat, sinon l'artiste principal.
    var artistLinks: [ArtistRef] {
        if !artists.isEmpty { return artists }
        return artistId != 0 ? [ArtistRef(id: artistId, name: artist)] : []
    }
}

/// Trajet de la grande pochette jusqu'à la vignette des paroles et de la file (voir `NowPlayingView.toThumb`).
private struct ThumbTarget {
    let scale: CGFloat
    let x: CGFloat
    let y: CGFloat
    /// Découpe au repos et une fois posée sur la vignette (négative : agrandie).
    let rest: EdgeInsets
    let landed: EdgeInsets
    /// Coins une fois posée (ceux de la vignette, avant réduction).
    let radius: CGFloat
    /// Pleine largeur : la pochette carrée entière, à sa place sous le carrousel (qui la coupe aux bords de l'écran). Elle
    /// prend le relais du carrousel au début du trajet.
    let whole: Whole?

    struct Whole {
        let url: String?
        let frame: CGRect
    }
}

/// Grande pochette réduite, découpée et déplacée jusqu'à la vignette. Effets intégrés de SwiftUI (réduction, déplacement,
/// fondus) et découpe en forme animée : calculés hors du fil principal, sans refaire la vue à chaque image (Apple, WWDC23
/// « Explore SwiftUI animation »). Avant, un modificateur animé maison, refait sur le fil principal à chaque image (environ 70
/// fois par trajet) : une image perdue tous les 4 ou 5 trajets, même avec la pochette seule à l'écran, alors qu'un carré
/// animé par un effet intégré n'en perdait aucune (diagnostic de fluidité). Avant encore, seulement réduite et déplacée, en
/// s'effaçant tout du long.
private struct ThumbMove: ViewModifier {
    let moved: Bool
    let target: ThumbTarget

    func body(content: Content) -> some View {
        let bleed = target.whole != nil
        content
            // Pleine largeur : la pochette entière, d'abord fondue en haut et en bas comme le carrousel (donc identique à lui),
            // apparaît par-dessus ; le carrousel s'efface ensuite, dessous ; ses fondus disparaissent peu à peu jusqu'à la
            // vignette. Avant, elle arrivait sans les fondus, en même temps que le carrousel s'effaçait : son bord net et un
            // voile (les deux à moitié transparents) se voyaient d'un coup au départ.
            // Moments du ressort (0,3 s, sans rebond) : à l'aller, pochette entière apparue à 12 % du trajet (28 ms), carrousel
            // effacé de 12 à 32 % (28 à 55 ms) ; au retour, carrousel revenu de 32 à 12 % (114 à 175 ms), pochette entière
            // effacée ensuite.
            .animation(moved ? Animation.linear(duration: 0.027).delay(0.028) : .linear(duration: 0.061).delay(0.114)) {
                $0.opacity(moved && bleed ? 0 : 1)
            }
            .overlay(alignment: .topLeading) {
                if let whole = target.whole {
                    // Même image que le carrousel (même taille demandée) : déjà en mémoire, affichée tout de suite.
                    CoverView(url: whole.url, side: whole.frame.width, radius: 0, large: true)
                        .mask { NowPlayingView.bleedMask.overlay(Color.black.opacity(moved ? 1 : 0)) }
                        .offset(x: whole.frame.minX, y: whole.frame.minY)
                        .animation(moved ? Animation.linear(duration: 0.028) : .easeOut(duration: 0.15).delay(0.175)) {
                            $0.opacity(moved ? 1 : 0)
                        }
                        .allowsHitTesting(false)
                }
            }
            .clipShape(Cut(progress: moved ? 1 : 0, rest: target.rest, landed: target.landed, radius: target.radius))
            .scaleEffect(moved ? target.scale : 1, anchor: .topLeading)
            .offset(x: moved ? target.x : 0, y: moved ? target.y : 0)
    }

    /// Découpe au repos (rien de coupé : les pochettes voisines entrent en glissant), puis, dès le départ du trajet, autour
    /// d'elle, jusqu'à la pochette seule aux coins de la vignette. Forme animée : seul son tracé est refait à chaque image.
    private struct Cut: Shape {
        var progress: CGFloat
        let rest: EdgeInsets
        let landed: EdgeInsets
        let radius: CGFloat

        var animatableData: CGFloat {
            get { progress }
            set { progress = newValue }
        }

        func path(in rect: CGRect) -> Path {
            guard progress > 0 else { return Path(rect.insetBy(dx: -100_000, dy: -100_000)) }
            func mix(_ from: CGFloat, _ to: CGFloat) -> CGFloat { from + (to - from) * progress }
            let top = mix(rest.top, landed.top), leading = mix(rest.leading, landed.leading)
            let r = CGRect(x: rect.minX + leading, y: rect.minY + top,
                           width: rect.width - leading - mix(rest.trailing, landed.trailing),
                           height: rect.height - top - mix(rest.bottom, landed.bottom))
            return Path(roundedRect: r, cornerRadius: radius * progress, style: .continuous)
        }
    }
}

/// Texte qui suit la pochette (titre, en-tête, paroles et file) : déplacé de `lift` au même ressort qu'elle, comme Apple
/// Music. Effet intégré, hors du fil principal (voir `ThumbMove`) ; son fondu est à part, à son propre rythme (effacé à mesure
/// que la pochette avance, voir ses usages). Avant, un modificateur animé maison qui faisait les deux, refait à chaque image.
private struct Carried: ViewModifier {
    let on: Bool
    let lift: CGFloat
    /// Coupé à sa place d'origine (le contenu glisse dessous, la découpe ne bouge pas) ; fixe pour une vue donnée.
    var clips = false

    @ViewBuilder
    func body(content: Content) -> some View {
        let moved = content.offset(y: on ? lift : 0)
        // Le décalage ne change pas la place de la vue : la découpe reste où elle était.
        if clips { moved.clipped() } else { moved }
    }
}

private extension AnyTransition {
    /// `fade` : rythme de l'effacement, pendant le déplacement (avant, lié à son avancement).
    static func carried(_ lift: CGFloat, fade: Animation, clips: Bool = false) -> AnyTransition {
        AnyTransition.modifier(active: Carried(on: true, lift: lift, clips: clips), identity: Carried(on: false, lift: lift, clips: clips))
            .combined(with: .opacity.animation(fade))
    }
}

/// Flèches de précédent / suivant : à chaque appui elles avancent d'un cran, comme Apple Music (celle de devant sort en
/// rétrécissant, celle de derrière prend sa place, une nouvelle entre derrière en grandissant). Avant, un rebond d'iOS sur
/// place. Précédent : la même, retournée.
/// Effets intégrés de SwiftUI (déplacement, taille, fondu des flèches qui entrent et sortent, resserrement en deux temps) :
/// calculés hors du fil principal, pendant que le titre change. Avant, une animation maison refaite à chaque image sur le
/// fil principal (voir `ThumbMove`).
private struct SkipArrows: View {
    let forward: Bool
    let taps: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Color.clear
            .frame(width: Self.arrow.width * 2, height: Self.arrow.height)
            .overlay(alignment: .leading) {
                ZStack(alignment: .leading) {
                    // Une flèche par appui : la dernière derrière (à gauche), la précédente devant. Chaque appui en fait entrer
                    // une derrière et sortir celle de devant ; appuis rapides : sans saut, elles continuent d'avancer.
                    ForEach([taps, taps - 1], id: \.self) { k in
                        Arrowhead()
                            .frame(width: Self.arrow.width, height: Self.arrow.height)
                            .offset(x: CGFloat(taps - k) * Self.arrow.width)
                            .transition(reduceMotion ? .identity : .asymmetric(insertion: Self.slot(at: 0, by: -1), removal: Self.slot(at: 1, by: 1)))
                    }
                }
                // Resserré au milieu de l'avancée (jusqu'à 88 %), puis revenu, comme Apple Music. Autour du milieu des deux
                // flèches visibles (le bord droit de la première place). « Réduire les animations » : jamais resserrées (sans
                // animation, la phase du milieu pourrait se voir le temps d'une image).
                .phaseAnimator([false, true], trigger: taps) { arrows, squeezed in
                    arrows.scaleEffect(squeezed && !reduceMotion ? 0.88 : 1, anchor: .trailing)
                } animation: { _ in reduceMotion ? nil : .smooth(duration: 0.15) }
            }
            // « Réduire les animations » : flèches immobiles (un cran entier ne change rien à l'écran), comme l'icône Aléatoire.
            // Avant, elles avançaient quand même.
            .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: taps)
            .scaleEffect(x: forward ? 1 : -1)
    }

    /// Une flèche, à la taille de celles du symbole d'iOS en 32 pt.
    private static let arrow = CGSize(width: 18, height: 21)

    /// Flèche qui entre (depuis une place derrière la sienne) ou sort (vers une place devant) : réduite à rien et éteinte. Plus
    /// pâle que petite (Apple Music) : celle qui entre s'allume tard, celle qui sort s'éteint vite.
    private static func slot(at place: CGFloat, by shift: CGFloat) -> AnyTransition {
        AnyTransition.modifier(active: Slot(place: place, shift: shift, size: 0), identity: Slot(place: place, shift: 0, size: 1))
            .combined(with: .opacity.animation(shift < 0 ? .easeIn(duration: 0.3) : .easeOut(duration: 0.3)))
    }

    /// Réduite autour de son propre centre, à sa place (0 derrière, 1 devant ; décalée sans que sa place dans la mise en page
    /// bouge), puis déplacée de `shift` places. Avec la réduction toute faite de SwiftUI, autour de la place de derrière : celle
    /// qui sort aurait glissé en arrière en rétrécissant.
    private struct Slot: ViewModifier {
        let place: CGFloat
        let shift: CGFloat
        let size: CGFloat

        func body(content: Content) -> some View {
            content
                .scaleEffect(size, anchor: UnitPoint(x: 0.5 + place, y: 0.5))
                .offset(x: shift * SkipArrows.arrow.width)
        }
    }

    private struct Arrowhead: Shape {
        func path(in r: CGRect) -> Path {
            var p = Path()
            p.move(to: CGPoint(x: r.minX, y: r.minY))
            p.addLine(to: CGPoint(x: r.maxX, y: r.midY))
            p.addLine(to: CGPoint(x: r.minX, y: r.maxY))
            p.closeSubpath()
            // Coins arrondis, comme le symbole d'iOS.
            return p.union(p.strokedPath(StrokeStyle(lineWidth: 3, lineJoin: .round)))
        }
    }
}

/// Pochette pleine largeur décalée sur son sujet (recadrage auto ; voir `CoverLoader.cropCenter`). Sujet déjà trouvé :
/// placée tout de suite ; sinon centrée, puis glissée en place une fois trouvé (ce qui arrive surtout au premier titre :
/// les voisines du carrousel le cherchent d'avance).
private struct FocusShift: ViewModifier {
    let url: String?
    let zoom: CGFloat
    let side: CGFloat
    let enabled: Bool
    @State private var focus: CGRect?
    @State private var focusURL: String?

    init(url: String?, zoom: CGFloat, side: CGFloat, enabled: Bool) {
        self.url = url
        self.zoom = zoom
        self.side = side
        self.enabled = enabled
        _focus = State(initialValue: url.flatMap { CoverLoader.shared.cachedFocus(url: $0) })
        _focusURL = State(initialValue: url)
    }

    func body(content: Content) -> some View {
        let shown = enabled && focusURL == url ? focus : nil
        content
            .offset(x: (0.5 - CoverLoader.cropCenter(focus: shown, zoom: zoom)) * side)
            .task(id: "\(url ?? "")|\(enabled)") {
                guard enabled, let url else { return }
                if focusURL != url { focus = CoverLoader.shared.cachedFocus(url: url); focusURL = url }
                guard focus == nil, let found = await CoverLoader.shared.focus(url: url), !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 0.35)) { focus = found }
            }
    }
}

/// Réglages › Grand lecteur › Aperçu : la pochette pleine largeur du titre en cours avec son fond, comme dans le lecteur, et
/// en bas, à la place des commandes, la hauteur, le recadrage auto et les curseurs du flou. Chaque changement refait le
/// fond tout de suite. Avant, le recadrage auto n'y était pas (pochette toujours centrée).
/// Aperçu des Réglages, en plein écran comme le lecteur : mêmes mesures d'écran, et titre posé à la hauteur mesurée dans le
/// vrai lecteur (voir `BleedFit.playerTitleTop`), d'où une pochette et un fond de la même taille. Avant, ouvert dans la
/// feuille des Réglages (sous sa barre, moins haute que l'écran) et titre posé au-dessus des curseurs, plus hauts que les
/// commandes du lecteur : la pochette n'avait pas la taille du vrai lecteur.
struct BleedPreview: View {
    @Environment(Player.self) private var player
    @Environment(\.dismiss) private var dismiss
    @AppStorage(BleedShape.key) private var bleedShape = BleedShape.saved
    @AppStorage("autoCrop") private var autoCrop = false
    /// Sujet de la pochette trouvé : le fond est refait avec le bon cadrage (voir `NowPlayingView.focusFound`).
    @State private var focusFound = 0
    @AppStorage("bleedBlurStart") private var blurStart = 25.0
    @AppStorage("bleedBlurMax") private var blurMax = 70.0
    @AppStorage("bleedBlurMaxWhole") private var blurMaxWhole = 90.0
    /// Haut du titre, mesuré : la pochette haute descend jusque-là, comme dans le lecteur.
    @State private var titleTop: CGFloat = 0

    var body: some View {
        GeometryReader { geo in
            let url = player.cover(player.current)
            let width = max(geo.size.width, 1)
            // Lecteur jamais ouvert sur cet écran : le titre se pose au-dessus des curseurs (taille approchée).
            let playerTop = BleedFit.playerTitleTop(height: geo.size.height)
            let fit = BleedFit(geo, titleTop: playerTop ?? titleTop, shape: bleedShape)
            let zoom = fit?.zoom ?? 1
            ZStack(alignment: .top) {
                if let url {
                    VStack(spacing: 0) {
                        CoverView(url: url, side: width * zoom, radius: 0, large: true)
                            .modifier(FocusShift(url: url, zoom: zoom, side: width * zoom, enabled: cropping))
                            .frame(width: width, height: width * zoom)
                            .clipped()
                            .mask { NowPlayingView.bleedMask }
                        Spacer(minLength: 0)
                    }
                    .offset(y: -geo.safeAreaInsets.top * 0.3)
                }
                // Curseurs posés en bas, par-dessus : ils ne déplacent pas le titre.
                ZStack(alignment: .bottom) {
                    VStack(alignment: .leading, spacing: 0) {
                        if let playerTop { Color.clear.frame(height: playerTop) } else { Spacer(minLength: 0) }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(player.current?.title ?? tr("Aucun titre en cours")).font(.title3.bold()).lineLimit(1)
                            if let artist = player.current?.artist {
                                Text(artist).foregroundStyle(.white.opacity(0.65)).lineLimit(1)
                            }
                        }
                        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("preview")).minY } action: { titleTop = $0 }
                        .padding(.bottom, playerTop == nil ? 22 + controlsHeight : 0)
                        if playerTop != nil { Spacer(minLength: 0) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    controls
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { controlsHeight = $0 }
                }
                .padding(.horizontal, 26)
                .padding(.bottom, 4)
            }
            .coordinateSpace(.named("preview"))
            .foregroundStyle(.white)
            .background {
                if let url, let fit {
                    let _ = focusFound // relu une fois le sujet trouvé
                    Backdrop(url: url, tall: fit.tall, inset: fit.inset, zoom: zoom, classic: bleedShape == .whole,
                             center: cropping ? CoverLoader.cropCenter(focus: CoverLoader.shared.cachedFocus(url: url), zoom: zoom) : 0.5,
                             blurKey: "\(blurStart)-\(blurMax)-\(blurMaxWhole)")
                        // Comme dans le lecteur : sujet cherché, puis le fond refait avec le bon cadrage.
                        .task(id: "\(url)|\(cropping)") {
                            guard cropping else { return }
                            if await CoverLoader.shared.focus(url: url) != nil, !Task.isCancelled { focusFound += 1 }
                        }
                } else {
                    Color.black.ignoresSafeArea()
                }
            }
        }
    }

    /// Hauteur des curseurs (titre posé au-dessus quand le lecteur n'a pas encore été mesuré).
    @State private var controlsHeight: CGFloat = 0

    /// Recadrage auto : pochette haute seulement, comme dans le lecteur.
    private var cropping: Bool { autoCrop && bleedShape == .tall }

    /// À la place des commandes du lecteur : hauteur de la pochette, recadrage auto et flou.
    private var controls: some View {
        VStack(spacing: 14) {
            Picker(tr("Hauteur de la pochette"), selection: $bleedShape) {
                ForEach(BleedShape.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            if bleedShape == .tall {
                Toggle(tr("Recadrage auto"), isOn: $autoCrop).font(.subheadline).tint(Theme.accent)
                slider(tr("Flou au départ"), $blurStart, 0...100)
            }
            slider(tr("Flou maximal"), bleedShape == .tall ? $blurMax : $blurMaxWhole, 10...150)
            // En bas, pas en haut : rien ne se pose sur la pochette, comme dans le lecteur.
            Button { dismiss() } label: { Text("OK").fontWeight(.semibold).frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).tint(Theme.accent)
        }
        .padding(16)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .environment(\.colorScheme, .dark)
    }

    private func slider(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.subheadline)
                Spacer()
                Text(percent(Int(value.wrappedValue))).font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
            }
            Slider(value: value, in: range, step: 5).tint(Theme.accent)
        }
    }
}

/// Hauteur de la pochette pleine largeur. Avant, un interrupteur « Pochette haute ». Les hauteurs moyennes, essayées,
/// ont été retirées : un choix enregistré resté sur l'une d'elles reprend la valeur de départ ci-dessous.
enum BleedShape: String, CaseIterable {
    /// Carrée : rien de coupé.
    case whole
    /// Jusqu'au titre, coupée sur les côtés.
    case tall

    static let key = "fullBleedShape"
    /// Valeur de départ : celle de l'ancien interrupteur (« Pochette haute » activée : haute), pour ne rien changer à
    /// la mise à jour.
    static var saved: BleedShape { UserDefaults.standard.bool(forKey: "fullBleedTall") ? .tall : .whole }

    var title: String {
        switch self {
        case .whole: tr("Entière")
        case .tall: tr("Haute")
        }
    }
}

/// Mesures du fond de la pochette pleine largeur, en largeurs d'écran (voir `Backdrop.tall` et `Backdrop.inset`). Un seul
/// calcul pour le lecteur et l'Aperçu des Réglages. Avant, l'Aperçu avait sa copie : changée d'un côté seulement, il
/// n'aurait plus montré le vrai lecteur.
private struct BleedFit {
    let tall: CGFloat
    let inset: CGFloat
    let zoom: CGFloat

    /// Largeur ou titre pas encore mesurés : aucune. La pochette, posée sous l'heure, descend jusqu'au titre (comme Apple
    /// Music), son reflet commence là. Arrondie au point : une mesure qui varie d'une fraction ne refait pas le fond. Avant la
    /// mesure du titre (première image du lecteur, refait à chaque ouverture), le fond était fait une première fois avec une
    /// pochette carrée : un fond calculé pour rien à chaque ouverture, et celui déjà prêt (voir `Backdrop.init`) cherché avec
    /// ces mauvaises mesures, donc pas trouvé.
    /// Haut du titre dans le vrai lecteur, gardé avec la hauteur de l'écran d'alors (rotation, autre taille : pas repris).
    static func remember(titleTop: CGFloat, height: CGFloat) {
        UserDefaults.standard.set([Double(titleTop), Double(height)], forKey: "playerTitleTop")
    }

    /// Voir `remember` : lu par l'Aperçu des Réglages ; `nil` si le lecteur n'a pas encore été vu sur un écran de cette hauteur.
    static func playerTitleTop(height: CGFloat) -> CGFloat? {
        guard let saved = UserDefaults.standard.array(forKey: "playerTitleTop") as? [Double], saved.count == 2,
              abs(saved[1] - Double(height)) < 1, saved[0] > 0 else { return nil }
        return CGFloat(saved[0])
    }

    init?(_ geo: GeometryProxy, titleTop: CGFloat, shape: BleedShape) {
        guard geo.size.width >= 1, titleTop > 0 else { return nil }
        let screen = geo.size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom
        let height = (titleTop + geo.safeAreaInsets.top * 0.3).rounded()
        tall = min(max(screen / geo.size.width, 1), 3)
        inset = geo.safeAreaInsets.top * 0.7 / geo.size.width
        // Haute : 4 % moins haute que la place jusqu'au titre (moins coupée sur les côtés, le reflet commence un peu plus haut).
        // Entière : carrée, sur toute la largeur, son reflet flou descend jusqu'au titre.
        zoom = shape == .tall ? min(max(height * 0.96 / geo.size.width, 1), 1.8) : 1
    }
}

/// Pochette au centre du carrousel, pour le fond : il la suit pendant une série de glissements. Avant, il suivait le lecteur,
/// prévenu seulement une fois les pochettes arrêtées : le fond restait celui du premier titre, 2 ou 3 titres plus tôt. Vue à
/// part : seul le fond est refait à ce moment-là, pas tout le lecteur.
private struct ShownCover<Content: View>: View {
    @Environment(Player.self) private var player
    let steps: CarouselSteps
    @ViewBuilder let content: (String?) -> Content

    var body: some View { content(player.cover(steps.current(player))) }
}

/// Fond du lecteur : la pochette floutée en bonne qualité (voir `CoverLoader.backdrop`), assombrie pour le texte.
/// Rien n'est calculé en arrière-plan : le fond est fait (ou refait) au retour dans l'app. Pochette téléchargée s'il le faut,
/// comme la grande pochette (voir `CoverCarousel`) : avant, seulement lecteur marqué ouvert, d'où un fond noir.
private struct Backdrop: View {
    let url: String?
    /// Pochette pleine largeur : hauteur de l'écran / largeur. Le fond suit la pochette posée en haut, puis prolonge
    /// les couleurs de son bas (voir `CoverLoader.bleedBackdrop`).
    var tall: CGFloat? = nil
    /// Hauteur de la barre d'état (heure, batterie) / largeur de l'écran : la pochette pleine largeur commence juste dessous.
    var inset: CGFloat = 0
    /// Pochette pleine largeur, paroles ou file ouvertes : fond flouté (image faite d'avance) et assombri pour le texte.
    var blurred = false
    /// Hauteur de la pochette pleine largeur / largeur de l'écran (plus haute que large : coupée sur les côtés).
    var zoom: CGFloat = 1
    /// Pochette entière (pas haute) : le flou d'avant, net sous la pochette (voir `CoverLoader.bleedBackdrop`).
    var classic = false
    /// Recadrage auto : centre de la partie montrée de la pochette (0,5 : centrée).
    var center: CGFloat = 0.5
    /// Aperçu des Réglages : réglages du flou en cours ; en changeant, le fond est refait (en fondu depuis l'ancien).
    var blurKey = ""
    @Environment(\.scenePhase) private var phase
    private struct Layer: Identifiable {
        let id = UUID()
        let image: UIImage
    }
    /// Fonds empilés : le nouveau apparaît en fondu par-dessus les autres, oubliés une fois qu'il les couvre. D'une pochette à
    /// l'autre, jamais de passage par le noir, et un fondu long pour adoucir un passage clair → sombre. Avant, deux places
    /// seulement : titres changés à moins de 1,1 s d'écart, le fond d'il y a 2 ou 3 titres restait dessous et revenait en entier.
    @State private var layers: [Layer]
    /// Les fonds de pochette, ensemble : 0 = fond noir (titre sans pochette, ou pochette introuvable).
    @State private var shown: Double = 1
    /// Ce que montre le fond affiché (voir `key`).
    @State private var shownKey: String?

    /// Avec les mesures : un fond fait avec d'autres mesures (rotation, première mise en page) est refait.
    private var key: String { "\(url ?? "")|\(tall ?? 0)|\(inset)|\(zoom)|\(classic)|\(center)|\(blurKey)" }

    init(url: String?, tall: CGFloat? = nil, inset: CGFloat = 0, zoom: CGFloat = 1, classic: Bool = false,
         center: CGFloat = 0.5, blurred: Bool = false, blurKey: String = "") {
        self.url = url
        self.blurKey = blurKey
        self.tall = tall
        self.inset = inset
        self.zoom = zoom
        self.classic = classic
        self.center = center
        self.blurred = blurred
        // Fond déjà prêt : affiché dès la première image (le lecteur présenté par iOS est construit à l'ouverture).
        let ready = url.flatMap { CoverLoader.shared.cachedBackdrop(url: $0, saturation: tall == nil ? 1.15 : 1, tall: tall, inset: inset, zoom: zoom,
                                                                    classic: classic, center: center, soft: blurred) }
        _layers = State(initialValue: ready.map { [Layer(image: $0)] } ?? [])
    }

    var body: some View {
        ZStack {
            Color.black
            ZStack {
                ForEach(layers) { layer($0.image).transition(.opacity) }
            }
            .opacity(shown)
            // Voile sombre : les couleurs restent présentes mais les écarts de clarté sont atténués. Pochette pleine largeur :
            // aucun voile jusqu'au bas de la pochette (elle n'en a pas : sur une pochette claire, la jonction faisait une bande
            // sombre), puis il s'assombrit peu à peu sous le titre et les boutons.
            if let tall {
                let end = min((inset + zoom) / tall, 0.8)
                LinearGradient(stops: [.init(color: .clear, location: end), .init(color: .black.opacity(0.3), location: min(end + 0.18, 0.95)),
                                       .init(color: .black.opacity(0.5), location: 1)], startPoint: .top, endPoint: .bottom)
                // Paroles ou file : le haut aussi est assombri, comme le fond habituel (texte lisible sur une pochette claire).
                Color.black.opacity(blurred ? 0.3 : 0)
            } else {
                LinearGradient(colors: [.black.opacity(0.3), .black.opacity(0.6)], startPoint: .top, endPoint: .bottom)
            }
        }
        .ignoresSafeArea()
        .task(id: "\(key)|\(phase == .background)") {
            guard phase != .background else { return }
            // Retour dans l'app, même fond déjà là : gardé. Avant, il était refait à chaque retour (image retéléchargée, flou,
            // fondu), et passait au noir sans réseau.
            let key = self.key
            if shownKey == key, shown == 1, !layers.isEmpty { return }
            // Titre sans pochette (image de secours) : fondu vers le noir.
            guard let url else { fadeToBlack(); return }
            func make() async -> UIImage? {
                if let tall {
                    return await CoverLoader.shared.bleedBackdrop(url: url, download: true, tall: tall, inset: inset, zoom: zoom, classic: classic,
                                                                  center: center, soft: blurred)
                }
                return await CoverLoader.shared.backdrop(url: url, download: true, saturation: 1.15)
            }
            var image = await make()
            // Titre changé pendant la préparation : le fond de l'ancien ne s'affiche pas sous le nouveau.
            guard !Task.isCancelled else { return }
            // Échec (réseau faible) : fondu vers le noir (pas le fond du titre d'avant), puis nouvel essai après 2, 5 puis
            // 15 s, puis au retour du réseau (comme `CoverView`). Avant, le fond restait noir jusqu'au titre suivant.
            if image == nil { fadeToBlack() }
            while image == nil {
                for delay in [2, 5, 15] where image == nil {
                    try? await Task.sleep(for: .seconds(delay))
                    guard !Task.isCancelled else { return }
                    image = await make()
                }
                guard image == nil else { break }
                _ = await NotificationCenter.default.notifications(named: CoverLoader.networkBack).first { _ in true }
                guard !Task.isCancelled else { return }
                image = await make()
            }
            guard !Task.isCancelled, let img = image else { return }
            shownKey = key
            guard img !== layers.last?.image || shown < 1 else { return }
            let new = Layer(image: img)
            if shown < 1 {
                // Depuis le noir : la nouvelle pochette apparaît seule, aucun ancien fond dessous.
                layers = [new]
                withAnimation(.easeInOut(duration: 0.9)) { shown = 1 }
                return
            }
            // Lecteur tout juste ouvert, aucun fond encore : il arrive vite. Avant, 1,1 s depuis le noir, comme entre deux titres.
            withAnimation(.easeInOut(duration: layers.isEmpty ? 0.25 : 1.1)) { layers.append(new) } completion: {
                if let i = layers.firstIndex(where: { $0.id == new.id }) { layers.removeFirst(i) }
            }
        }
    }

    /// Fondu vers le noir, puis les anciens fonds sont oubliés (jamais réaffichés sous un autre titre).
    private func fadeToBlack() {
        guard shown > 0 else { return }
        withAnimation(.easeInOut(duration: 0.9)) { shown = 0 } completion: {
            guard shown == 0 else { return } // une pochette est revenue entre-temps
            layers = []
        }
    }

    @ViewBuilder
    private func layer(_ image: UIImage) -> some View {
        if tall != nil {
            // Aux proportions de l'écran : rien n'est recadré, l'image tombe exactement sous la pochette nette. Mêmes couleurs
            // qu'elle (sans saturation en plus) : aucune jonction visible.
            Image(uiImage: image).resizable().interpolation(.high)
        } else {
            // Remplissage sans agrandir la vue : l'image carrée, à la hauteur de l'écran, est bien plus large que lui ; posée
            // telle quelle, elle donnait cette largeur au fond entier (et à ce qui est posé avec lui).
            // Saturation déjà appliquée au fond (voir `CoverLoader.backdrop`), pas à chaque image.
            Color.clear.overlay { Image(uiImage: image).resizable().interpolation(.high).scaledToFill() }
        }
    }
}

/// Grande pochette en carrousel : les pochettes voisines suivent le doigt, puis la nouvelle se cale au centre avec l'élan
/// d'iOS (gestes : voir `CoverPager`). Le décalage est appliqué par `SlideOffset` : les pochettes ne sont pas reconstruites
/// pendant le geste.
private struct CoverCarousel: View {
    @Environment(Player.self) private var player
    let side: CGFloat
    /// Largeur de l'écran : les voisines restent hors champ au repos.
    let width: CGFloat
    let slide: SlideState
    let steps: CarouselSteps
    /// Pochette pleine largeur : sans coins arrondis ni ombre, et pas réduite en pause. `side` est alors sa hauteur (jusqu'au
    /// titre, comme Apple Music) : plus haute que large, elle est coupée aux bords de l'écran.
    var bleed = false
    /// Recadrage auto (pochette haute) : chaque pochette décalée sur son sujet (voir `FocusShift`).
    var crop = false
    /// Lecture ou pause gardée pendant le passage vers la vignette (voir `NowPlayingView.heldActive`).
    var heldActive: Bool? = nil
    /// Paroles ou file ouvertes : seule la pochette du centre se voit (sur la vignette). Pleine largeur : les voisines ne
    /// sont ni téléchargées en 1500 px ni recadrées tant qu'elles restent cachées (fait au retour à la pochette). Avant, à
    /// chaque titre passé paroles ouvertes.
    var asThumb = false

    /// Distance entre deux pochettes. Pleine largeur : bord à bord, comme Apple Music.
    static func step(side: CGFloat, width: CGFloat, bleed: Bool) -> CGFloat { bleed ? width : (width + side) / 2 + 12 }
    private var step: CGFloat { Self.step(side: side, width: width, bleed: bleed) }
    private var radius: CGFloat { bleed ? 0 : 14 }

    /// Pochette précédente (-1), en cours (0) ou suivante (1).
    private struct Slot: Identifiable {
        let id: String
        let offset: Int
        let track: Track?
    }

    var body: some View {
        let base = steps.base(player)
        let active = heldActive ?? (player.isPlaying || player.loading)
        let slots = [(-1, steps.neighbor(player, -1)), (0, steps.current(player)), (1, steps.neighbor(player, 1))]
            .filter { $0.0 == 0 || $0.1 != nil }
            // Identité : la place dans la file et l'image. Au passage au titre voisin, la pochette qui arrive au centre reste
            // la même vue (seule celle qui entre, hors champ, est construite). Avant, les trois pochettes étaient refaites à
            // ce moment-là, en plein glissement : une image sautée à chaque titre quand on en passe plusieurs d'affilée.
            .map { Slot(id: "\(base + $0.0)|\(player.cover($0.1) ?? "")", offset: $0.0, track: $0.1) }
        ZStack {
            ForEach(slots) { slot in
                let center = slot.offset == 0
                let hidden = bleed && asThumb && !center
                Group {
                    if slot.track?.id == 0 {
                        // Flow en chargement : indicateur, pas la pochette de secours des MP3 importés.
                        RoundedRectangle(cornerRadius: radius, style: .continuous).fill(.white.opacity(0.08))
                            .frame(width: bleed ? width : side, height: side)
                            .overlay { ProgressView().controlSize(.large).tint(.white) }
                    } else {
                        // Téléchargée dès que le lecteur existe : fermé, il n'existe plus (voir `PlayerSheet`). Avant, seulement
                        // s'il était marqué ouvert : affiché alors que l'app le croyait fermé, il restait un carré gris sur fond
                        // noir jusqu'au titre suivant (captures du 4 décembre).
                        page(CoverView(url: player.cover(slot.track), side: side, radius: radius, load: !hidden, large: bleed),
                             url: player.cover(slot.track), crop: crop && !hidden)
                    }
                }
                // Ombre et taille réglées par des valeurs (pas des modificateurs ajoutés ou retirés) : devenir la pochette du
                // centre ne change pas la structure de la vue, rien n'est reconstruit.
                .shadow(color: .black.opacity(bleed || !center ? 0 : 0.4), radius: center && active ? 24 : 12, y: center && active ? 14 : 6)
                // Pochette réduite en pause, pleine taille en lecture (comme Apple Music). Pleine largeur : aucun effet.
                .scaleEffect(!center || active || bleed ? 1 : 0.8)
                .animation(.spring(response: 0.5, dampingFraction: 0.72), value: active)
                // Déplacement réglé ici, hors de ce ressort. Avant, en pause, « suivant » relançait la lecture au moment où les
                // pochettes changeaient de place : le ressort de la taille s'appliquait aussi à ce déplacement, et la nouvelle
                // pochette arrivait en glissant, dépassait le centre puis revenait (pleine largeur comprise).
                .geometryGroup()
                .offset(x: CGFloat(slot.offset) * step)
                .zIndex(center ? 1 : 0) // ombre du centre par-dessus les voisines, comme avant
            }
        }
        .modifier(SlideOffset(state: slide))
        .frame(width: bleed ? width : side, height: side)
        // Largeur prise sur la place donnée, jamais sur la pochette : plus large que la place entre les marges du lecteur,
        // elle déborde des deux côtés sans l'élargir. Avant, tout le lecteur s'élargissait et se décalait vers la droite.
        .frame(minWidth: 0, maxWidth: .infinity)
    }

    /// Pleine largeur : pochette agrandie (plus haute que l'écran n'est large), coupée aux bords de l'écran.
    @ViewBuilder
    private func page(_ cover: CoverView, url: String?, crop: Bool) -> some View {
        if bleed {
            cover.modifier(FocusShift(url: url, zoom: side / max(width, 1), side: side, enabled: crop))
                .frame(width: width, height: side).clipped()
        } else {
            cover
        }
    }

}

/// Barre de progression : fine au repos, plus épaisse sous le doigt ; le saut n'est envoyé qu'au lâcher.
/// Elle glisse en continu (voir `ProgressLine`) au lieu d'avancer seconde par seconde ; lecteur fermé, elle ne tourne
/// pas (elle repart à l'ouverture, directement à la bonne position, sans être refaite : moins de travail au moment où le
/// lecteur commence à monter).
struct ScrubBar: View {
    @Environment(Player.self) private var player
    /// Position tenue sous le doigt. `@GestureState` : remise à zéro aussi quand iOS interrompt le geste (appel), sinon
    /// la barre restait épaisse et figée jusqu'au titre suivant.
    @GestureState private var dragging: Double?

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.5, paused: dragging != nil || !player.status.playing || !player.showFullPlayer)) { ctx in
            // Titre en chargement : sa durée à lui. Avant, celle du précédent, et un saut arrivait au mauvais endroit.
            let duration = player.loading ? Double(player.current?.durationS ?? 0) : Double(player.status.durationMs) / 1000
            let total = max(duration, 1)
            let shown = min(dragging ?? player.position(at: ctx.date), total)
            let fraction = min(max(shown / total, 0), 1)
            VStack(spacing: 6) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Color.white.opacity(0.22)
                        Color.white.opacity(dragging == nil ? 0.85 : 1)
                            .scaleEffect(x: fraction, anchor: .leading)
                            // Sans animation (comme la barre du mini-lecteur) : elle avance de moins d'un point par relevé, et
                            // l'animation la faisait redessiner à chaque image de l'écran tant que le lecteur était ouvert.
                    }
                    .frame(height: dragging == nil ? 6 : 11)
                    .clipShape(Capsule())
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .updating($dragging) { v, state, _ in state = min(max(v.location.x / geo.size.width, 0), 1) * total }
                            .onEnded { v in player.seek(seconds: min(max(v.location.x / geo.size.width, 0), 1) * total) }
                    )
                    .animation(.spring(response: 0.25, dampingFraction: 0.8), value: dragging == nil)
                }
                .frame(height: 24)
                HStack {
                    Text(formatTime(shown))
                    Spacer()
                    Text("-" + formatTime(total - shown))
                        .opacity(duration == 0 ? 0 : 1) // durée pas encore connue : pas de « -0:01 »
                }
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(.white.opacity(dragging == nil ? 0.55 : 0.9))
            }
            // Ici, recalculé avec l'affichage : avant, VoiceOver lisait la position du dernier événement (« 0:00 »).
            .accessibilityElement()
            .accessibilityLabel(tr("Position"))
            .accessibilityValue(tr("%@ sur %@", formatTime(shown), formatTime(total)))
            .accessibilityAdjustableAction { dir in
                let target = player.position(at: .now) + (dir == .increment ? 15 : -15)
                player.seek(seconds: min(max(target, 0), max(total - 1, 0)))
            }
        }
        .sensoryFeedback(.selection, trigger: dragging == nil)
    }
}

private struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = UIColor.white.withAlphaComponent(0.75)
        view.activeTintColor = UIColor(Theme.accent)
        view.prioritizesVideoDevices = false
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

/// Bouton « Son » du lecteur : petite bulle avec la sortie audio (AirPlay, Bluetooth…) et l'égaliseur,
/// pour changer de mode en pleine écoute.
private struct SoundMenuButton: View {
    @Environment(Player.self) private var player
    @State private var open = false

    var body: some View {
        Button { open = true } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(player.eqPreset == .off ? Color.white.opacity(0.75) : Theme.accent)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle()) // tout le carré réagit (voir `PanelIcon`)
                .overlay(alignment: .topTrailing) {
                    if player.sleepTimer != nil {
                        Image(systemName: "moon.fill")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(Theme.accent)
                            .offset(x: -5, y: 7)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                .animation(.easeOut(duration: 0.2), value: player.sleepTimer)
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(tr("Son"))
        .accessibilityValue(player.sleepTimer != nil ? tr("Minuterie active") : "")
        .popover(isPresented: $open, arrowEdge: .bottom) {
            SoundMenu()
                .environment(player)
                .presentationCompactAdaptation(.popover)
                .preferredColorScheme(.dark)
        }
    }
}

/// Vitesse de lecture d'un épisode de podcast : « 1,5× », à la couleur du thème quand elle n'est pas normale.
private struct SpeedButton: View {
    @Environment(Player.self) private var player

    private func label(_ speed: Double) -> String {
        speed.formatted(.number.locale(LanguageStore.shared.locale)) + "×"
    }

    var body: some View {
        Menu {
            Picker(tr("Vitesse de lecture"), selection: Binding(get: { player.episodeSpeed }, set: { player.episodeSpeed = $0 })) {
                ForEach(Player.episodeSpeeds, id: \.self) { Text(label($0)).tag($0) }
            }
        } label: {
            Text(label(player.episodeSpeed))
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(player.episodeSpeed == 1 ? Color.white.opacity(0.75) : Theme.accent)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(tr("Vitesse de lecture"))
    }
}

private struct SoundMenu: View {
    @Environment(Player.self) private var player

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Sortie audio : toute la ligne ouvre le choix d'iOS (le bouton système, invisible, la recouvre).
            HStack(spacing: 12) {
                Image(systemName: "airplayaudio").foregroundStyle(Theme.accent).frame(width: 24)
                Text(tr("Sortie audio"))
                Spacer()
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .overlay { AirPlayButton().opacity(0.02) }
            Divider()
            // Égaliseur : interrupteur, puis le préréglage avec des flèches (comme dans Réglages > Son) ; deux lignes
            // au lieu de la liste des 15 préréglages. Les curseurs sont dans Réglages > Son.
            Toggle(isOn: Binding(get: { player.eqPreset != .off }, set: { on in withAnimation(.easeOut(duration: 0.15)) { player.setEqOn(on) } })) {
                HStack(spacing: 12) {
                    Image(systemName: "slider.vertical.3").foregroundStyle(Theme.accent).frame(width: 24)
                    Text(tr("Égaliseur"))
                }
            }
            .tint(Theme.accent)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            if player.eqPreset != .off {
                HStack(spacing: 0) {
                    Button { player.stepEqPreset(-1) } label: { Image(systemName: "chevron.left").frame(width: 44, height: 40) }
                        .accessibilityLabel(tr("Préréglage précédent"))
                    Spacer(minLength: 4)
                    HStack(spacing: 8) {
                        Image(systemName: player.eqPreset.icon).foregroundStyle(Theme.accent)
                        Text(player.eqPreset.name).lineLimit(1).minimumScaleFactor(0.75)
                    }
                    .font(.subheadline.weight(.semibold))
                    .contentTransition(.opacity)
                    Spacer(minLength: 4)
                    Button { player.stepEqPreset(1) } label: { Image(systemName: "chevron.right").frame(width: 44, height: 40) }
                        .accessibilityLabel(tr("Préréglage suivant"))
                }
                .buttonStyle(.pressable)
                .padding(.horizontal, 4)
                .padding(.bottom, 6)
                .animation(.easeOut(duration: 0.15), value: player.eqPreset)
                .transition(.opacity)
            }
            Divider()
            // Minuterie de sommeil : seulement ici, et un petit croissant sur le bouton « Son » quand elle est réglée.
            Menu {
                Picker(tr("Minuterie"), selection: Binding(get: { player.sleepTimer }, set: { player.setSleepTimer($0) })) {
                    Text(tr("Désactivée")).tag(Player.SleepTimer?.none)
                    ForEach([10, 15, 30, 45, 60], id: \.self) { m in
                        Text(tr("%@ min", "\(m)")).tag(Player.SleepTimer?.some(.minutes(m)))
                    }
                    Text(tr("Fin du titre")).tag(Player.SleepTimer?.some(.trackEnd))
                }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "moon.zzz").foregroundStyle(Theme.accent).frame(width: 24)
                    Text(tr("Minuterie")).foregroundStyle(Color.primary)
                    Spacer()
                    sleepValue.font(.subheadline).foregroundStyle(.secondary)
                    Image(systemName: "chevron.up.chevron.down").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
        }
        .frame(width: 280)
        .sensoryFeedback(.selection, trigger: player.eqPreset)
        .sensoryFeedback(.selection, trigger: player.sleepTimer)
    }

    /// Décompte affiché par le système (aucune minuterie de l'app pour le faire avancer).
    @ViewBuilder private var sleepValue: some View {
        switch player.sleepTimer {
        case nil:
            Text(tr("Désactivée"))
        case .trackEnd?:
            Text(tr("Fin du titre"))
        case .minutes?:
            if let at = player.sleepAt {
                let now = Date()
                Text(timerInterval: now...max(at, now), countsDown: true).monospacedDigit()
            }
        }
    }
}

/// Petite bulle accrochée au « + » : un appui ajoute le titre à la playlist.
private struct PlaylistPicker: View {
    @Environment(Player.self) private var player
    let track: Track
    let done: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(tr("Ajouter à une playlist")).font(.subheadline.weight(.semibold)).padding(14)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if player.library[0] == nil, player.loadFailed.contains("library0") {
                        Button(tr("Réessayer")) { Task { await player.loadLibrary(0, force: true) } }
                            .frame(maxWidth: .infinity).padding(20)
                    } else if player.library[0] == nil {
                        ProgressView().frame(maxWidth: .infinity).padding(20)
                    } else if player.ownedPlaylists.isEmpty {
                        Text(tr("Tu n'as pas encore créé de playlist.")).font(.footnote).foregroundStyle(.secondary).padding(14)
                    }
                    ForEach(player.ownedPlaylists, id: \.id) { card in
                        Button {
                            player.addToPlaylist(card, [track])
                            done()
                        } label: {
                            HStack(spacing: 10) {
                                CoverView(url: player.coverURL(card), side: 36, radius: 6)
                                Text(card.title).font(.subheadline).lineLimit(1)
                                Spacer()
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.pressable)
                    }
                }
            }
        }
        .frame(width: 270, height: min(80 + CGFloat(max(player.ownedPlaylists.count, 1)) * 50, 340))
        .task { await player.loadLibrary(0, force: false) }
    }
}

/// Une ligne de la file. Identité : le titre et sa nième apparition (un même titre peut y être deux fois). Repérée par sa
/// position, une ligne retirée animait la dernière, et un menu ouvert passait sur le titre voisin.
private struct QueueRow: Hashable {
    let id: String
    let index: Int
}

/// File d'attente dans le lecteur, comme Apple Music : titres déjà écoutés au-dessus (cachés à l'ouverture, visibles en
/// remontant), puis « À suivre ». Appui = lire (un titre déjà écouté est relancé et ceux d'après redeviennent « À suivre ») ;
/// appui long = déplacer, vers le haut ou le bas seulement ; glissement à gauche = retirer.
private struct QueuePanel: View, Equatable {
    @Environment(Player.self) private var player
    let top: QueueTop
    /// Réglages › Apparence : titres déjà écoutés au-dessus d'« À suivre » (activé par défaut).
    @AppStorage("queueHistory") private var showHistory = true

    /// Lignes déjà calculées, gardées tant que la file ne change pas. Avant, des milliers de textes et un dictionnaire
    /// étaient refaits à chaque mise à jour du lecteur, panneau ouvert. Objet (pas une valeur) : le remplir pendant
    /// l'affichage ne relance pas l'affichage.
    private final class RowCache {
        var ids: [Int64] = []
        var rows: [QueueRow] = []
    }
    @State private var cache = RowCache()

    private var rows: [QueueRow] {
        let ids = player.queue.map(\.id)
        if cache.ids == ids, !cache.rows.isEmpty || ids.isEmpty { return cache.rows }
        var seen: [Int64: Int] = [:]
        let rows = ids.indices.map { i in
            let track = ids[i]
            let nth = seen[track, default: 0]
            seen[track] = nth + 1
            return QueueRow(id: "\(track)-\(nth)", index: i)
        }
        cache.ids = ids
        cache.rows = rows
        return rows
    }

    /// Rien reçu du lecteur qui la contient : jamais à refaire de ce côté (voir `queueLayer`).
    nonisolated static func == (a: QueuePanel, b: QueuePanel) -> Bool { true }

    var body: some View {
        // Pochettes réparées suivies ici : leurs lignes sont alors refaites (la liste d'iOS ne les suit pas elle-même).
        QueueList(player: player, rows: rows, current: player.queueIndex, fixes: player.coverFixes.count, history: showHistory,
                  source: player.queueSource, top: top)
    }
}

/// Lien direct du lecteur vers la liste de la file : la remettre en haut sans rien redessiner.
@MainActor
private final class QueueTop {
    var show: (() -> Void)?
}

/// Liste d'iOS qui prévient à chaque mise en page (taille connue, lignes mesurées) : file d'attente et paroles.
private final class WatchedCollectionView: UICollectionView {
    var onLayout: (() -> Void)?

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?()
    }
}

/// Liste d'UIKit : son déplacement à l'appui long garde la ligne elle-même, tenue à la verticale (celui de la liste de
/// SwiftUI soulevait un aperçu sombre qu'on promenait partout), et le glissement à gauche pour retirer est celui d'iOS.
private struct QueueList: UIViewRepresentable {
    let player: Player
    let rows: [QueueRow]
    let current: Int
    /// Nombre de pochettes réparées : en changeant, il fait refaire les lignes (voir `Coordinator.update`).
    let fixes: Int
    /// Réglages › Apparence : titres déjà écoutés affichés au-dessus d'« À suivre ».
    let history: Bool
    /// D'où vient la file (« de Jefe »), sous « À suivre ».
    let source: String?
    let top: QueueTop

    func makeCoordinator() -> Coordinator { Coordinator(player: player) }

    func makeUIView(context: Context) -> UICollectionView {
        top.show = { [weak list = context.coordinator] in list?.showNext() }
        return context.coordinator.makeView()
    }

    func updateUIView(_ view: UICollectionView, context: Context) {
        context.coordinator.showsHistory = history
        context.coordinator.source = source
        context.coordinator.update(rows: rows, current: current)
    }

    @MainActor
    final class Coordinator: NSObject, UICollectionViewDelegate {
        enum Section: Hashable { case history, next }
        private static let empty = "empty"
        /// Historique affiché (réglage) : sinon la file commence à « À suivre ».
        var showsHistory = true
        /// D'où vient la file, sous « À suivre » : en-tête refait quand il change (pas encore là, il le lira à sa création).
        var source: String? {
            didSet { if source != oldValue, placed { refreshNextHeader() } }
        }

        private let player: Player
        private weak var view: UICollectionView?
        private var dataSource: UICollectionViewDiffableDataSource<Section, String>!
        /// Ligne → place dans la file.
        private var indexOf: [String: Int] = [:]
        private var current = 0
        private var nextCount = 0
        /// Durée totale d'« À suivre », en secondes (affichée avec le nombre de titres).
        private var nextSeconds = 0
        /// Première mise en place faite (« À suivre » amené en haut une seule fois).
        private var placed = false
        /// Déplacement en cours : la file n'est pas réappliquée pendant ce temps.
        private var moving = false
        private var pending: (rows: [QueueRow], current: Int)?
        /// Ce que montrent les lignes, à la dernière mise à jour : comparé pour ne les refaire que s'il a changé.
        private var drawnQueue: [Track] = []
        private var drawnCovers: (fixes: [Int64: String], custom: [String: String], saved: [Int64: String]) = ([:], [:], [:])

        init(player: Player) { self.player = player }

        func makeView() -> UICollectionView {
            var config = UICollectionLayoutListConfiguration(appearance: .plain)
            config.showsSeparators = false
            config.backgroundColor = .clear
            config.headerMode = .supplementary
            config.headerTopPadding = 0
            config.trailingSwipeActionsConfigurationProvider = { [weak self] path in self?.removeAction(at: path) }
            let layout = UICollectionViewCompositionalLayout { _, environment in
                let section = NSCollectionLayoutSection.list(using: config, layoutEnvironment: environment)
                section.boundarySupplementaryItems.forEach { $0.pinToVisibleBounds = false }
                return section
            }
            let view = WatchedCollectionView(frame: .zero, collectionViewLayout: layout)
            view.onLayout = { [weak self] in self?.laidOut() }
            view.backgroundColor = .clear
            view.overrideUserInterfaceStyle = .dark
            view.delegate = self
            self.view = view

            let cell = UICollectionView.CellRegistration<UICollectionViewListCell, String> { [weak self] cell, _, id in
                guard let self else { return }
                cell.backgroundConfiguration = .clear()
                guard let i = self.indexOf[id], self.player.queue.indices.contains(i) else {
                    cell.contentConfiguration = UIHostingConfiguration {
                        Text(tr("Rien d'autre dans la file.")).font(.subheadline).foregroundStyle(.white.opacity(0.55))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.margins(.horizontal, 0)
                    return
                }
                let t = self.player.queue[i]
                let cover = self.player.cover(t)
                cell.contentConfiguration = UIHostingConfiguration {
                    HStack(spacing: 12) {
                        CoverView(url: cover, side: 44, radius: 6)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Text(t.title).font(.subheadline.weight(.medium)).lineLimit(1)
                                ExplicitBadge(t.explicit).font(.caption)
                            }
                            .foregroundStyle(.white)
                            Text(t.artist).font(.caption).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                }
                .margins(.horizontal, 0)
                .margins(.vertical, 5)
                cell.accessibilityTraits = .button
            }
            let header = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
                elementKind: UICollectionView.elementKindSectionHeader) { [weak self] cell, _, path in
                self?.configure(header: cell, at: path)
            }
            dataSource = UICollectionViewDiffableDataSource(collectionView: view) { view, path, id in
                view.dequeueConfiguredReusableCell(using: cell, for: path, item: id)
            }
            dataSource.supplementaryViewProvider = { view, _, path in
                view.dequeueConfiguredReusableSupplementary(using: header, for: path)
            }
            dataSource.reorderingHandlers.canReorderItem = { [weak self] id in
                self?.dataSource.snapshot().sectionIdentifier(containingItem: id) == .next && id != Self.empty
            }
            dataSource.reorderingHandlers.didReorder = { [weak self] transaction in self?.reordered(transaction) }

            let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
            press.minimumPressDuration = 0.3
            view.addGestureRecognizer(press)
            return view
        }

        private func configure(header cell: UICollectionViewListCell, at path: IndexPath) {
            let section = dataSource.sectionIdentifier(for: path.section)
            let count = section == .next ? nextCount : 0
            let source = section == .next && count > 0 ? self.source : nil
            cell.backgroundConfiguration = .clear()
            cell.contentConfiguration = UIHostingConfiguration {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(section == .history ? tr("Historique") : tr("À suivre")).font(.headline).foregroundStyle(.white)
                        // « 12 titres · 47 min », comme en haut d'un album.
                        if count > 0 {
                            Text(DetailView.summary(count: count, seconds: nextSeconds))
                                .font(.subheadline).foregroundStyle(.white.opacity(0.55))
                        }
                        Spacer(minLength: 0)
                    }
                    if let source {
                        Text(source).font(.subheadline).foregroundStyle(.white.opacity(0.55)).lineLimit(1)
                    }
                }
            }
            .margins(.horizontal, 0)
            .margins(.vertical, 8)
        }

        func update(rows: [QueueRow], current: Int) {
            if moving { pending = (rows, current); return }
            guard let view else { return }
            // Titre suivant : la liste garde sa place par rapport à « À suivre » (l'historique reste caché).
            let shift = current != self.current && placed && !view.isDragging
                ? nextHeader().map { view.contentOffset.y + view.adjustedContentInset.top - $0.minY } : nil
            self.current = current
            indexOf = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.index) })
            let history = showsHistory ? rows.prefix(min(current, rows.count)).map(\.id) : []
            let next = rows.dropFirst(min(current + 1, rows.count)).map(\.id)
            let queue = player.queue
            let seconds = rows.dropFirst(min(current + 1, rows.count)).reduce(0) { sum, row in
                sum + (queue.indices.contains(row.index) ? Int(queue[row.index].durationS) : 0)
            }
            let headerChanged = next.count != nextCount || seconds != nextSeconds
            nextCount = next.count
            nextSeconds = seconds
            var snapshot = NSDiffableDataSourceSnapshot<Section, String>()
            if !history.isEmpty {
                snapshot.appendSections([.history])
                snapshot.appendItems(history, toSection: .history)
            }
            snapshot.appendSections([.next])
            snapshot.appendItems(next.isEmpty ? [Self.empty] : next, toSection: .next)
            // Titre réparé, pochette retrouvée, téléchargé ou supprimé (pochette enregistrée, voir `Player.savedCovers`) :
            // lignes déjà là redessinées. Pas au simple passage au titre suivant : avant, toutes les lignes affichées étaient
            // refaites à chaque titre.
            let covers = (fixes: player.coverFixes, custom: player.customCovers, saved: player.savedCovers)
            if covers.fixes != drawnCovers.fixes || covers.custom != drawnCovers.custom || covers.saved != drawnCovers.saved
                || !queue.elementsEqual(drawnQueue, by: {
                    $0.title == $1.title && $0.artist == $1.artist && $0.coverUrl == $1.coverUrl && $0.explicit == $1.explicit
                }) {
                snapshot.reconfigureItems(snapshot.itemIdentifiers.filter { dataSource.indexPath(for: $0) != nil })
            }
            drawnQueue = queue
            drawnCovers = covers
            dataSource.apply(snapshot, animatingDifferences: placed) { [weak self] in
                guard let self else { return }
                if headerChanged { self.refreshNextHeader() }
                // Historique déjà ouvert à la main (shift négatif) : laissé tel quel.
                guard let shift, shift >= -1 else { return }
                view.layoutIfNeeded()
                self.fitBottom()
                if let header = self.nextHeader() {
                    view.setContentOffset(CGPoint(x: 0, y: header.minY - view.adjustedContentInset.top + max(0, shift)), animated: true)
                }
            }
        }

        /// À chaque mise en page : place sous la fin de la file, et à la première (taille connue) « À suivre » amené en haut.
        private func laidOut() {
            guard let view, view.bounds.height > 0, view.numberOfSections > 0 else { return }
            fitBottom()
            guard !placed else { return }
            placed = true
            showNext()
            // Lignes mesurées pendant ce premier défilement : position reprise une fois leur taille connue.
            DispatchQueue.main.async { [weak self] in self?.showNext() }
        }

        private func refreshNextHeader() {
            guard let view, let section = dataSource.snapshot().indexOfSection(.next) else { return }
            let path = IndexPath(item: 0, section: section)
            if let header = view.supplementaryView(forElementKind: UICollectionView.elementKindSectionHeader, at: path) as? UICollectionViewListCell {
                configure(header: header, at: path)
            }
        }

        /// Place sous la fin de la file : « À suivre » peut monter tout en haut, l'historique reste caché au-dessus.
        private func fitBottom() {
            guard let view, let header = nextHeader() else { return }
            let below = view.collectionViewLayout.collectionViewContentSize.height - header.minY
            let inset = max(0, view.bounds.height - below)
            if abs(view.contentInset.bottom - inset) > 1 { view.contentInset.bottom = inset }
        }

        /// À l'ouverture, et une fois la file refermée : « À suivre » en haut, l'historique caché au-dessus (visible en remontant).
        func showNext() {
            guard let view, let section = dataSource.snapshot().indexOfSection(.next) else { return }
            view.scrollToItem(at: IndexPath(item: 0, section: section), at: .top, animated: false)
            view.layoutIfNeeded()
            if let header = nextHeader() { view.contentOffset.y = header.minY - view.adjustedContentInset.top }
        }

        private func nextHeader() -> CGRect? {
            // « À suivre » : toujours la dernière section. Sans copier l'état de toute la file à chaque image du défilement.
            guard let view, view.numberOfSections > 0 else { return nil }
            return view.collectionViewLayout.layoutAttributesForSupplementaryView(
                ofKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: view.numberOfSections - 1))?.frame
        }

        // MARK: Gestes

        /// Appui long : la ligne suit le doigt, à la verticale seulement (le doigt peut aller sur le côté, pas la ligne).
        @objc private func pressed(_ press: UILongPressGestureRecognizer) {
            guard let view else { return }
            let point = press.location(in: view)
            let held = CGPoint(x: view.bounds.midX, y: point.y)
            switch press.state {
            case .began:
                guard let path = view.indexPathForItem(at: point),
                      let id = dataSource.itemIdentifier(for: path),
                      dataSource.snapshot().sectionIdentifier(containingItem: id) == .next, id != Self.empty,
                      view.beginInteractiveMovementForItem(at: path) else { return }
                moving = true
                lift(view.cellForItem(at: path) as? UICollectionViewListCell)
                UISelectionFeedbackGenerator().selectionChanged()
                view.updateInteractiveMovementTargetPosition(held)
            case .changed:
                view.updateInteractiveMovementTargetPosition(held)
            case .ended:
                view.endInteractiveMovement()
                finishMove()
            default:
                view.cancelInteractiveMovement()
                finishMove()
            }
        }

        /// Ligne déplacée : fond givré clair (pas noir) sous elle, pour ne pas se mêler aux textes qu'elle survole.
        private weak var lifted: UICollectionViewListCell?

        private func lift(_ cell: UICollectionViewListCell?) {
            var background = UIBackgroundConfiguration.clear()
            background.visualEffect = UIBlurEffect(style: .systemUltraThinMaterialDark)
            background.backgroundColor = .white.withAlphaComponent(0.14)
            background.cornerRadius = 10
            background.backgroundInsets = NSDirectionalEdgeInsets(top: 0, leading: -8, bottom: 0, trailing: -8)
            cell?.backgroundConfiguration = background
            lifted = cell
        }

        private func finishMove() {
            guard moving else { return }
            moving = false
            lifted?.backgroundConfiguration = .clear()
            lifted = nil
            if let pending { self.pending = nil; update(rows: pending.rows, current: pending.current) }
        }

        /// Ligne posée : le titre est déplacé dans la file (du lecteur), à sa nouvelle place parmi « À suivre ».
        private func reordered(_ transaction: NSDiffableDataSourceTransaction<Section, String>) {
            guard let change = transaction.sectionTransactions.first(where: { $0.sectionIdentifier == .next }) else { return }
            for step in change.difference.inferringMoves() {
                if case let .insert(to, _, from?) = step {
                    player.queueMove(from: current + 1 + from, to: current + 1 + to)
                    return
                }
            }
        }

        /// Déplacement gardé dans « À suivre » (jamais dans les titres déjà écoutés).
        func collectionView(_ collectionView: UICollectionView, targetIndexPathForMoveOfItemFromOriginalIndexPath original: IndexPath,
                            atCurrentIndexPath current: IndexPath, toProposedIndexPath proposed: IndexPath) -> IndexPath {
            dataSource.sectionIdentifier(for: proposed.section) == .next ? proposed : current
        }

        func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt path: IndexPath) -> Bool {
            dataSource.itemIdentifier(for: path).map { indexOf[$0] != nil } ?? false
        }

        func collectionView(_ collectionView: UICollectionView, didSelectItemAt path: IndexPath) {
            collectionView.deselectItem(at: path, animated: false)
            guard let id = dataSource.itemIdentifier(for: path), let i = indexOf[id] else { return }
            player.queuePlay(i)
        }

        private func removeAction(at path: IndexPath) -> UISwipeActionsConfiguration? {
            guard let id = dataSource.itemIdentifier(for: path), indexOf[id] != nil,
                  dataSource.snapshot().sectionIdentifier(containingItem: id) == .next else { return nil }
            let remove = UIContextualAction(style: .destructive, title: tr("Retirer")) { [weak self] _, _, done in
                // Place relue à l'appui : la file a pu changer depuis le glissement. Avant, celle du glissement : le titre
                // suivant, passé en cours entre-temps, était retiré en pleine lecture.
                guard let self, let i = self.indexOf[id],
                      self.dataSource.snapshot().sectionIdentifier(containingItem: id) == .next else { return done(false) }
                self.player.queueRemove(i)
                done(true)
            }
            remove.image = UIImage(systemName: "trash")
            return UISwipeActionsConfiguration(actions: [remove])
        }
    }
}

/// Paroles Deezer dans le lecteur : la ligne en cours est mise en avant et reste au centre ;
/// un appui sur une ligne y amène la lecture. Paroles non synchronisées : simple texte.
private struct LyricsPanel: View {
    @Environment(Player.self) private var player
    @State private var lyrics: Lyrics?
    @State private var loaded = false
    /// Paroles pas chargées (réseau) ; `attempt` relance le chargement (bouton « Réessayer »).
    @State private var failed = false
    @State private var why = ""
    @State private var attempt = 0
    /// Demande déjà faite (titre et essai) : au retour dans l'app, rien n'est redemandé si le titre n'a pas changé.
    @State private var shownFor: String?
    @Environment(\.scenePhase) private var phase
    /// Ligne en cours (-1 : avant la première).
    @State private var active = -1
    /// Ligne touchée et moment de l'appui : elle reste la ligne en cours jusqu'à ce que la lecture y soit (2 s au plus).
    /// Avant, la position du lecteur, juste après le saut, était encore un peu avant la ligne (ou l'ancienne position) : la
    /// ligne d'au-dessus s'allumait une demi-seconde, et le texte allait vers elle avant de revenir.
    @State private var tapped: (line: Int, at: Date)?
    /// Lignes à partager en image (appui long sur une ligne).
    @State private var share: LyricsShareRequest?

    var body: some View {
        Group {
            if !loaded {
                ProgressView().tint(.white).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let lyrics {
                LyricsList(lyrics: lyrics, active: active, onTap: { i in
                    // Paroles synchronisées : un appui amène la lecture à cette ligne. Pas celle en cours : touchée sans le
                    // vouloir (au milieu de l'écran), elle faisait revenir le son un peu en arrière.
                    guard i != active else { return }
                    player.seek(seconds: Double(lyrics.lines[i].ms) / 1000)
                    tapped = (i, Date())
                    active = i
                }, onShare: { i in shareLine(i, lyrics) })
                // Paroles rechargées (autre titre, nouvel essai) : liste refaite, à la bonne ligne.
                .id(shownFor)
                .background {
                    if lyrics.synced {
                        LyricsClock(lines: lyrics.lines) { i in
                            // Seule une ligne d'avant la ligne touchée est ignorée (le saut pas encore fait) : la ligne
                            // suivante s'allume normalement, même si on a touché la ligne en cours.
                            if let t = tapped, i < t.line, Date().timeIntervalSince(t.at) < 2 { return }
                            tapped = nil
                            active = i
                        }
                        // Refait avec la liste : la ligne en cours est redite. Avant, source déjà ouverte : aucune ligne allumée jusqu'à la
                        // suivante.
                        .id(shownFor)
                    }
                }
            } else if failed {
                VStack(spacing: 12) {
                    Text(tr("Impossible de charger les paroles : %@", why))
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.6))
                        .multilineTextAlignment(.center)
                    Button(tr("Réessayer")) { attempt += 1 }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text(noLyricsText)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.6))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .sheet(item: $share) { request in
            LyricsShareSheet(request: request).environment(player)
        }
        .sensoryFeedback(.impact(weight: .medium), trigger: share?.id)
        // Réseau revenu : les paroles en échec sont redemandées. Avant, l'erreur restait jusqu'à un appui sur « Réessayer ».
        .onReceive(NotificationCenter.default.publisher(for: CoverLoader.networkBack)) { _ in if failed { attempt += 1 } }
        .task(id: "\(player.current?.id ?? 0)-\(player.showFullPlayer)-\(attempt)-\(phase == .background)-\(chosen?.rawValue ?? "")-\(player.lyricsRetry)") {
            let key = "\(player.current?.id ?? 0)-\(attempt)-\(chosen?.rawValue ?? "")-\(player.lyricsRetry)"
            // Lecteur fermé : les paroles restent (rouvert sur le même titre, elles sont là, à leur place ; avant, « Pas de
            // paroles » s'affichait puis tout se rechargeait). Autre titre entre-temps : effacées, rechargées à l'ouverture.
            guard player.showFullPlayer else {
                if shownFor != nil, key != shownFor {
                    shownFor = nil
                    lyrics = nil
                    loaded = false
                    failed = false
                    active = -1
                    tapped = nil
                }
                return
            }
            // App en arrière-plan : rien n'est demandé (personne ne les lit). Au retour, seulement si le titre a changé, ou si
            // elles n'étaient pas encore arrivées. Avant, revenu avant leur arrivée, le rond tournait sans fin.
            guard phase != .background, key != shownFor || !loaded else { return }
            shownFor = key
            loaded = false
            failed = false
            active = -1
            tapped = nil
            lyrics = nil
            if let track = player.current, track.id != 0 {
                // Interrompu (arrière-plan, autre titre) : rien n'est affiché (les paroles de l'ancien titre remplaçaient
                // celles du nouveau), refait au prochain affichage (`loaded` est resté faux).
                do {
                    let found = try await player.lyrics(track)
                    if Task.isCancelled { return }
                    lyrics = found
                } catch {
                    if Task.isCancelled { return }
                    why = player.describe(error)
                    failed = true
                }
            }
            loaded = true
        }
    }

    /// Source choisie pour le titre en cours (appui long sur le bouton Paroles), s'il y en a une.
    private var chosen: Player.LyricsSource? { player.chosenLyrics[player.current?.id ?? 0] }

    private var noLyricsText: String {
        let names = (chosen.map { [$0] } ?? player.lyricsSources).map(\.name)
        return switch names.count {
        case 0: tr("Toutes les sources de paroles sont désactivées.")
        case 1: tr("Pas de paroles sur %@.", names[0])
        case 2: tr("Pas de paroles sur %@ ni %@.", names[0], names[1])
        default: tr("Pas de paroles sur %@, %@ ni %@.", names[0], names[1], names[2])
        }
    }

    private func shareLine(_ i: Int, _ lyrics: Lyrics) {
        guard let track = player.current, track.id != 0,
              !lyrics.lines[i].text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        share = LyricsShareRequest(track: track, lines: lyrics.lines, first: i)
    }
}

/// Lignes des paroles dans une liste d'iOS (comme la file d'attente) : seules les lignes à l'écran existent, et la ligne en
/// cours est amenée au centre par le défilement d'iOS. Avant, une liste SwiftUI : toutes les lignes mises en page à chaque
/// changement de ligne, et un défilement moins doux. Ligne en cours en blanc, les autres atténuées (paroles synchronisées) ;
/// appui = aller à cette ligne ; appui long = partager en image. Défilé à la main : le suivi reprend 4 s après le lâcher.
private struct LyricsList: UIViewRepresentable {
    let lyrics: Lyrics
    let active: Int
    let onTap: (Int) -> Void
    let onShare: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UICollectionView { context.coordinator.makeView(lyrics) }

    func updateUIView(_ view: UICollectionView, context: Context) {
        context.coordinator.onTap = onTap
        context.coordinator.onShare = onShare
        context.coordinator.show(active)
    }

    @MainActor
    final class Coordinator: NSObject, UICollectionViewDelegate {
        enum Item: Hashable { case source, line(Int), copyright }

        var onTap: (Int) -> Void = { _ in }
        var onShare: (Int) -> Void = { _ in }
        private var synced = false
        private weak var view: UICollectionView?
        private var dataSource: UICollectionViewDiffableDataSource<Int, Item>!
        /// Ligne en cours (-1 : avant la première).
        private var active = -1 { didSet { now.line = active } }
        private let now = LyricsNow()
        /// Ligne à centrer dès que la liste a sa taille (ouverture des paroles).
        private var pendingCenter: Int?
        /// Jusqu'à quand le texte ne suit plus la ligne en cours (l'utilisateur le fait défiler).
        private var readingUntil = Date.distantPast

        func makeView(_ lyrics: Lyrics) -> UICollectionView {
            synced = lyrics.synced
            var config = UICollectionLayoutListConfiguration(appearance: .plain)
            config.showsSeparators = false
            config.backgroundColor = .clear
            let view = WatchedCollectionView(frame: .zero, collectionViewLayout: UICollectionViewCompositionalLayout.list(using: config))
            view.onLayout = { [weak self] in self?.laidOut() }
            view.backgroundColor = .clear
            view.overrideUserInterfaceStyle = .dark
            view.showsVerticalScrollIndicator = false
            // Marges du haut et du bas : 24 points avec celles des lignes (9 points chacune).
            view.contentInset = UIEdgeInsets(top: 15, left: 0, bottom: 15, right: 0)
            view.delegate = self
            self.view = view

            let lines = lyrics.lines
            let copyright = lyrics.copyright
            let source = Player.LyricsSource(rawValue: lyrics.source) ?? .deezer
            let cell = UICollectionView.CellRegistration<UICollectionViewListCell, Item> { [weak self] cell, _, item in
                cell.backgroundConfiguration = .clear()
                cell.accessibilityTraits = []
                cell.accessibilityCustomActions = nil
                switch item {
                case .source:
                    // Paroles de secours : leur source en haut, comme sur ordinateur (rien pour celles de Deezer).
                    cell.contentConfiguration = UIHostingConfiguration {
                        Text(tr("Paroles : %@", source.name)).font(.footnote.weight(.semibold)).foregroundStyle(.white.opacity(0.6))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.margins(.horizontal, 0).margins(.vertical, 9)
                    cell.contentView.alpha = 1
                case .copyright:
                    cell.contentConfiguration = UIHostingConfiguration {
                        Text(copyright).font(.caption).foregroundStyle(.white.opacity(0.4))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 12)
                    }.margins(.horizontal, 0).margins(.vertical, 9)
                    cell.contentView.alpha = 1
                case .line(let i):
                    let text = lines[i].text
                    let silent = text.trimmingCharacters(in: .whitespaces).isEmpty
                    if silent, let self, self.synced, let end = lines[i...].first(where: { $0.ms > lines[i].ms }) {
                        // Passage sans voix : trois points jusqu'à la reprise du chant.
                        cell.contentConfiguration = UIHostingConfiguration {
                            BreakDots(line: i, start: lines[i].ms, end: end.ms, now: self.now)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }.margins(.horizontal, 0).margins(.vertical, 9)
                    } else {
                        cell.contentConfiguration = UIHostingConfiguration {
                            Text(silent ? "♪" : text)
                                .font(.title2.weight(.bold)).foregroundStyle(.white)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }.margins(.horizontal, 0).margins(.vertical, 9)
                    }
                    cell.contentView.alpha = self?.alpha(i) ?? 1
                    // Paroles synchronisées : un appui va à cette ligne (annoncé comme un bouton).
                    if self?.synced == true { cell.accessibilityTraits = .button }
                    cell.accessibilityCustomActions = [UIAccessibilityCustomAction(name: tr("Partager en image")) { [weak self] _ in
                        MainActor.assumeIsolated { self?.onShare(i) }
                        return true
                    }]
                }
            }
            dataSource = UICollectionViewDiffableDataSource(collectionView: view) { view, path, item in
                view.dequeueConfiguredReusableCell(using: cell, for: path, item: item)
            }
            var snapshot = NSDiffableDataSourceSnapshot<Int, Item>()
            snapshot.appendSections([0])
            if source != .deezer { snapshot.appendItems([.source]) }
            snapshot.appendItems(lines.indices.map { .line($0) })
            if !copyright.isEmpty { snapshot.appendItems([.copyright]) }
            dataSource.apply(snapshot, animatingDifferences: false)

            // Appui long : partager cette ligne (et d'autres) en image avec la pochette.
            let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
            press.minimumPressDuration = 0.4
            view.addGestureRecognizer(press)
            return view
        }

        /// Ligne en cours en blanc, les autres atténuées ; non synchronisées : toutes en blanc.
        private func alpha(_ i: Int) -> CGFloat { !synced || i == active ? 1 : 0.35 }

        func show(_ i: Int) {
            guard i != active else { return }
            let old = active
            active = i
            fade(old)
            fade(i)
            guard i >= 0, Date() >= readingUntil else { return }
            // Ouverture des paroles (aucune ligne avant) : directement à la bonne ligne, sans défiler depuis le début.
            center(i, animated: old >= 0)
        }

        private func fade(_ i: Int) {
            guard i >= 0, let path = dataSource.indexPath(for: .line(i)), let cell = view?.cellForItem(at: path) else { return }
            let alpha = alpha(i)
            UIView.animate(withDuration: 0.3, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) { cell.contentView.alpha = alpha }
        }

        /// Ligne amenée au centre (bornée au début et à la fin du texte).
        private func center(_ i: Int, animated: Bool) {
            guard let view, view.bounds.height > 0, let path = dataSource.indexPath(for: .line(i)) else {
                pendingCenter = i
                return
            }
            if !animated {
                // Lignes pas encore mesurées (hauteur estimée) : d'abord à peu près, puis exactement une fois mesurées.
                view.scrollToItem(at: path, at: .centeredVertically, animated: false)
                view.layoutIfNeeded()
            }
            guard let frame = view.layoutAttributesForItem(at: path)?.frame else { return }
            let inset = view.adjustedContentInset
            let bottom = max(-inset.top, view.contentSize.height + inset.bottom - view.bounds.height)
            let y = min(max(frame.midY - view.bounds.height / 2, -inset.top), bottom)
            view.setContentOffset(CGPoint(x: 0, y: y), animated: animated)
        }

        /// Liste à sa taille : la ligne en cours, demandée avant, est centrée (hors de la mise en page en cours).
        private func laidOut() {
            guard let i = pendingCenter, let view, view.bounds.height > 0 else { return }
            pendingCenter = nil
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active == i else { return }
                self.center(i, animated: false)
            }
        }

        @objc private func pressed(_ press: UILongPressGestureRecognizer) {
            guard press.state == .began, let view, let path = view.indexPathForItem(at: press.location(in: view)),
                  case let .line(i) = dataSource.itemIdentifier(for: path) else { return }
            onShare(i)
        }

        func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt path: IndexPath) -> Bool {
            guard synced, case .line = dataSource.itemIdentifier(for: path) else { return false }
            return true
        }

        func collectionView(_ collectionView: UICollectionView, didSelectItemAt path: IndexPath) {
            collectionView.deselectItem(at: path, animated: false)
            guard case let .line(i) = dataSource.itemIdentifier(for: path) else { return }
            onTap(i)
        }

        // Texte déplacé à la main : le suivi reprend 4 s après le lâcher (on peut lire la suite tranquillement).
        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { readingUntil = .distantFuture }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            readingUntil = Date().addingTimeInterval(4)
        }
    }
}

/// Ligne en cours des paroles, pour les points des passages sans voix (leurs cases ne sont pas refaites à chaque ligne).
@Observable
private final class LyricsNow {
    var line = -1
}

private extension Player {
    /// Maintenant, puis quand la lecture atteindra chacun de ces instants (en ms) : iOS ne réveille les paroles qu'à ces
    /// moments-là. Avant, position relue 4 fois par seconde : une ligne s'allumait jusqu'à 0,25 s en retard.
    /// En pause ou lecteur fermé : rien à attendre. Saut, pause, reprise : l'état change, la vue recalcule ces dates.
    func dates(reaching moments: [Double]) -> [Date] {
        let now = Date()
        guard status.playing, showFullPlayer, !loading else { return [now] }
        let ms = position(at: now) * 1000
        // 20 ms de marge : réveil jamais juste avant la ligne (elle ne s'allumerait qu'à la suivante).
        // Une date qui n'arrive jamais à la fin : iOS ne réveille pas la vue à la dernière. Avant, la dernière ligne et le 3e
        // point ne s'allumaient pas, et la vue était refaite en boucle.
        let next = moments.filter { $0 > ms }.sorted().map { now.addingTimeInterval(($0 - ms) / 1000 + 0.02) }
        return [now] + next + [Date.distantFuture]
    }

    /// Position (en ms) à un de ces réveils. Jamais une date passée : l'état a pu changer depuis (saut), et la position
    /// calculée pour avant lui serait fausse.
    func milliseconds(at wake: Date) -> Double { max(0, position(at: max(wake, Date()))) * 1000 }
}

/// Passage sans voix dans les paroles : trois points qui s'allument un à un jusqu'à la reprise du chant.
private struct BreakDots: View {
    let line: Int
    let start: UInt64
    let end: UInt64
    let now: LyricsNow
    private let player = Player.shared

    var body: some View {
        let on = now.line == line
        let from = Double(start)
        let length = Double(end - start)
        TimelineView(.explicit(player.dates(reaching: on ? [from + length / 3, from + length * 2 / 3] : []))) { ctx in
            let part = (player.milliseconds(at: ctx.date) - from) / length
            let lit = on ? Int(min(max(part, 0), 0.99) * 3) + 1 : 3
            HStack(spacing: 8) {
                ForEach(0..<3, id: \.self) { i in
                    Circle().fill(.white).frame(width: 10, height: 10).opacity(i < lit ? 1 : 0.3)
                }
            }
            .frame(height: 28) // hauteur d'une ligne de paroles
            .animation(.easeInOut(duration: 0.5), value: lit)
        }
    }
}

/// Prévient quand l'utilisateur déplace une liste à la main (`true`) et quand il la lâche (`false`). iOS 17 n'a pas de
/// suivi du défilement : un geste en parallèle, seulement pendant le glissement (jamais `false`).
struct ScrollWatch: ViewModifier {
    let onChange: (Bool) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollPhaseChange { old, new in
                if new == .interacting {
                    onChange(true)
                } else if old == .interacting {
                    onChange(false)
                }
            }
        } else {
            content.simultaneousGesture(DragGesture(minimumDistance: 10).onChanged { _ in onChange(true) })
        }
    }
}

/// Repère la ligne en cours, au moment où elle commence (voir `dates(reaching:)`) ; ne prévient que quand elle change.
private struct LyricsClock: View {
    @Environment(Player.self) private var player
    let lines: [LyricLine]
    let onLine: (Int) -> Void

    var body: some View {
        TimelineView(.explicit(player.dates(reaching: lines.map { Double($0.ms) }))) { ctx in
            let ms = UInt64(player.milliseconds(at: ctx.date))
            let index = lines.lastIndex { $0.ms <= ms } ?? -1
            Color.clear.onChange(of: index, initial: true) { _, i in onLine(i) }
        }
    }
}

/// Crédits d'un titre (artistes, composition, paroles, production…), selon Deezer.
struct CreditsView: View {
    @Environment(Player.self) private var player
    @Environment(\.dismiss) private var dismiss
    let track: Track
    @State private var credits: Credits?
    @State private var loaded = false
    @State private var tint: Color = Theme.accent

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    header
                    if !loaded {
                        ProgressView().padding(.top, 30)
                    } else if let credits, !credits.roles.isEmpty || credits.label != nil || credits.releaseDate != nil {
                        ForEach(credits.roles, id: \.role) { role in
                            CreditCard(title: tr(role.role)) {
                                ForEach(role.names, id: \.self) { name in
                                    Text(name).font(.body.weight(.medium))
                                }
                            }
                        }
                        if credits.label != nil || credits.releaseDate != nil {
                            CreditCard(title: tr("Sortie")) {
                                if let label = credits.label { LabeledContent(tr("Label"), value: label) }
                                if let date = credits.releaseDate { LabeledContent(tr("Date"), value: formatDay(date)) }
                            }
                        }
                    } else if credits == nil {
                        // Pas de réponse (réseau) : avant, l'app disait que Deezer n'en donnait pas.
                        RetryNote { await load() }
                    } else {
                        Label(tr("Deezer ne donne pas de crédits pour ce titre."), systemImage: "person.2.slash")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .padding(.top, 20)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
            .sheetBackground(tint, strength: 0.55)
            .navigationTitle(tr("Crédits"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("OK") { dismiss() }.fontWeight(.semibold) }
            .task {
                if let url = player.cover(track), let c = await CoverLoader.shared.color(url: url) { tint = Color(uiColor: c) }
            }
            .task { await load() }
        }
        .preferredColorScheme(.dark)
    }

    private func load() async {
        loaded = false
        credits = await player.credits(track.id)
        loaded = true
    }

    private var header: some View {
        VStack(spacing: 12) {
            CoverView(url: player.cover(track), side: 150, radius: 14)
                .shadow(color: .black.opacity(0.4), radius: 16, y: 8)
            VStack(spacing: 4) {
                Text(track.title).font(.title3.bold()).multilineTextAlignment(.center)
                Text(track.artist).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        }
        .padding(.top, 12)
        .padding(.bottom, 6)
    }
}

/// Carte d'un rôle : intitulé discret en couleur, puis les noms.
private struct CreditCard<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased())
                .font(.caption.weight(.bold))
                .tracking(0.8)
                .foregroundStyle(Theme.accent)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .surface(RoundedRectangle(cornerRadius: 16, style: .continuous), interactive: false)
    }
}

/// Menu du titre du grand lecteur (artistes, album, crédits, lien) : un bouton d'iOS invisible, posé sur le titre, dont
/// l'appui ouvre le menu. Rien n'est dessiné par SwiftUI autour : avant, avec un `Menu` SwiftUI, iOS 26 laissait un
/// rectangle gris sur la zone d'appui une fois le menu refermé. Le menu est construit à l'ouverture, pour le titre en cours.
private struct TitleMenuButton: UIViewRepresentable {
    let track: Track
    let player: Player

    @MainActor
    final class Coordinator {
        var track: Track?
        weak var player: Player?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIButton {
        let button = PointPreviewButton(type: .custom)
        button.backgroundColor = .clear
        button.showsMenuAsPrimaryAction = true
        let coordinator = context.coordinator
        button.menu = UIMenu(children: [UIDeferredMenuElement.uncached { done in
            MainActor.assumeIsolated { done(Self.items(coordinator)) }
        }])
        button.accessibilityLabel = tr("Plus d'actions")
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        context.coordinator.track = track
        context.coordinator.player = player
    }

    @MainActor
    private static func items(_ c: Coordinator) -> [UIMenuElement] {
        guard let t = c.track, let player = c.player else { return [] }
        var open: [UIMenuElement] = t.artistLinks.map { a in
            UIAction(title: a.name, image: UIImage(systemName: "music.mic")) { [weak player] _ in
                MainActor.assumeIsolated { player?.navigate(.detail(kind: "artist", id: a.id, title: a.name)) }
            }
        }
        if t.albumId != 0 {
            open.append(UIAction(title: t.album, image: UIImage(systemName: t.isEpisode ? "mic" : "square.stack")) { [weak player] _ in
                MainActor.assumeIsolated { player?.navigate(t.albumRoute) }
            })
        }
        // Épisode de podcast : pas de crédits chez Deezer.
        var more: [UIMenuElement] = t.isEpisode ? [] : [UIAction(title: tr("Voir les crédits"), image: UIImage(systemName: "person.2")) { [weak player] _ in
            MainActor.assumeIsolated { player?.creditsTrack = t }
        }]
        if let url = t.shareURL {
            more.append(UIAction(title: tr("Copier le lien"), image: UIImage(systemName: "link")) { [weak player] _ in
                MainActor.assumeIsolated { player?.copyLink(url) }
            })
        }
        return open + [UIMenu(options: .displayInline, children: more)]
    }
}

/// Bouton dont le menu sort d'un point invisible (coin haut gauche) et y retourne. Avant, iOS faisait sortir le menu de
/// tout le bouton et le refermait dans un rectangle gris de sa taille, visible un instant sur le titre.
private final class PointPreviewButton: UIButton {
    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                         previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        pointPreview()
    }

    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                         previewForDismissingMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        pointPreview()
    }

    private func pointPreview() -> UITargetedPreview {
        let parameters = UIPreviewParameters()
        parameters.backgroundColor = .clear
        let dot = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        dot.backgroundColor = .clear
        return UITargetedPreview(view: dot, parameters: parameters, target: UIPreviewTarget(container: self, center: CGPoint(x: 1, y: 1)))
    }
}

/// Icône Aléatoire dessinée (deux flèches qui se croisent, comme celle d'iOS), pour pouvoir l'animer vraiment : à
/// chaque appui, les flèches se démêlent (leurs départs se rejoignent, elles s'écartent en fourche) puis se
/// recroisent avec un petit ressort, comme l'icône de « Répéter » qui se transforme. Dessin dans un carré de 24 x 24,
/// mis à l'échelle.
struct ShuffleIcon: View {
    let on: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // « Réduire les animations » : l'icône reste croisée, sans animation.
        KeyframeAnimator(initialValue: 1.0, trigger: on && !reduceMotion) { cross in
            Canvas { ctx, size in
                let s = size.width / 24
                // Trait de gauche à droite, en S, de la hauteur `from` à `to` ; il s'arrête dans la pointe.
                func line(_ from: CGFloat, _ to: CGFloat) -> Path {
                    var p = Path()
                    p.move(to: CGPoint(x: 3 * s, y: from * s))
                    p.addCurve(to: CGPoint(x: 17.5 * s, y: to * s),
                               control1: CGPoint(x: 10.5 * s, y: from * s), control2: CGPoint(x: 11.5 * s, y: to * s))
                    return p
                }
                // Pointe pleine aux coins arrondis, comme celles des icônes d'iOS.
                func head(_ y: CGFloat) -> Path {
                    var p = Path()
                    p.move(to: CGPoint(x: 21.2 * s, y: y * s))
                    p.addLine(to: CGPoint(x: 16.6 * s, y: (y - 3.6) * s))
                    p.addLine(to: CGPoint(x: 16.6 * s, y: (y + 3.6) * s))
                    p.closeSubpath()
                    return p
                }
                // `cross` : 1 = croisées (haut gauche → bas droite et inversement), 0 = départs réunis (fourche) ; les
                // pointes ne bougent pas.
                let under = line(12 - 5 * cross, 17)
                let over = line(12 + 5 * cross, 7)
                let stroke = StrokeStyle(lineWidth: 2 * s, lineCap: .round)
                let corners = StrokeStyle(lineWidth: 0.9 * s, lineJoin: .round)
                ctx.stroke(under, with: .foreground, style: stroke)
                ctx.fill(head(17), with: .foreground)
                ctx.stroke(head(17), with: .foreground, style: corners)
                // La seconde passe par-dessus : un trait plus large, vide, coupe la première au croisement. Il
                // s'efface vite quand elles se démêlent, pour ne pas entamer la fourche.
                ctx.blendMode = .destinationOut
                let gap = min(max((cross - 0.2) / 0.3, 0), 1)
                ctx.stroke(over, with: .color(.black.opacity(gap)), style: StrokeStyle(lineWidth: 5 * s, lineCap: .round))
                ctx.blendMode = .normal
                ctx.stroke(over, with: .foreground, style: stroke)
                ctx.fill(head(7), with: .foreground)
                ctx.stroke(head(7), with: .foreground, style: corners)
            }
            .frame(width: 22, height: 22)
        } keyframes: { _ in
            KeyframeTrack {
                CubicKeyframe(0, duration: 0.16)
                SpringKeyframe(1, duration: 0.5, spring: .bouncy(duration: 0.45, extraBounce: 0.15))
            }
        }
    }
}

/// Contour sombre très léger autour du texte et des icônes du lecteur : sur un fond clair (pochette blanche), le blanc
/// et la couleur d'accent restent lisibles ; sur un fond sombre, il ne se voit pas. La pochette n'est pas modifiée.
private extension View {
    /// `grouped` : un seul contour pour tout le bloc, calculé une fois (moins de rendus hors écran à chaque image quand
    /// on glisse le lecteur). Seulement sans vue UIKit ni verre dedans : ils ne s'affichent pas normalement dans un groupe
    /// (le bouton AirPlay, quand il était dans les commandes ; l'indicateur de chargement de lecture / pause ; le fond en
    /// verre des boutons du bas).
    @ViewBuilder
    func legible(grouped: Bool = false) -> some View {
        if grouped {
            compositingGroup()
                .shadow(color: .black.opacity(0.45), radius: 1.5)
                .shadow(color: .black.opacity(0.2), radius: 6)
        } else {
            shadow(color: .black.opacity(0.45), radius: 1.5)
                .shadow(color: .black.opacity(0.2), radius: 6)
        }
    }
}
