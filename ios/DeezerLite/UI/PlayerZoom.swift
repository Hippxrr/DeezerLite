import SwiftUI
import UIKit

/// Ouverture et fermeture du grand lecteur en zoom depuis le mini-lecteur, comme Apple Music (iOS 18 et plus) : c'est la
/// transition d'iOS (UIKit) qui fait grandir le lecteur depuis le mini-lecteur et l'y fait rentrer, et c'est son geste qui
/// le ferme en le tirant vers le bas. Avant (4 décembre), notre glisser le gardait en pleine taille puis passait la main au
/// zoom d'iOS au lâcher : iOS repartait de son propre état, la page de derrière passait d'un coup à 92 % de sa taille puis
/// regrossissait (vidéo du 4 décembre). On lui donne la vue du mini-lecteur elle-même. Avant (essai du 2 décembre, par SwiftUI),
/// iOS cherchait le mini-lecteur par un identifiant, ne le trouvait pas dans la barre d'onglets et partait d'un petit
/// carré au milieu de l'écran, sans geste de fermeture. iOS 17 : le lecteur monte du bas (voir `PlayerCover`).
enum PlayerZoom {
    static let native: Bool = {
        if #available(iOS 18, *) { return true }
        return false
    }()
    /// Mini-lecteur à l'écran (dans la barre d'onglets ou flottant) : départ et arrivée du zoom.
    static weak var source: UIView?
    /// Zoom d'ouverture en cours : les travaux prévus après l'ouverture attendent sa fin (voir `PullState.waitStill`).
    static var opening = false
    /// Fermeture en tirant vers le bas permise : pochette affichée. Paroles ou file ouvertes, la liste défile.
    static var closable = true
}

/// Repère posé sous le mini-lecteur, à sa taille : sa vue sert de départ et d'arrivée au zoom.
struct ZoomSourceMark: UIViewRepresentable {
    func makeUIView(context: Context) -> Mark {
        let mark = Mark()
        mark.isUserInteractionEnabled = false
        return mark
    }

    func updateUIView(_ uiView: Mark, context: Context) {}

    final class Mark: UIView {
        /// Gardé (référence faible) même hors de l'écran : effacé pendant un passage hors de l'écran, le zoom de fermeture
        /// n'aurait plus de point d'arrivée.
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { PlayerZoom.source = self }
        }
    }
}

/// Présente le grand lecteur par UIKit quand `showFullPlayer` passe à vrai, et le retire quand il repasse à faux.
@available(iOS 18, *)
struct ZoomPresenter: UIViewRepresentable {
    let player: Player
    /// `player.showFullPlayer`, lu par la vue qui le pose : elle est refaite, et lui avec, à chaque changement (la valeur
    /// suivie, elle, est relue dans `updateUIView`).
    let open: Bool
    /// Phase de l'app, redonnée au lecteur : iOS ne la transmet pas à une vue présentée par UIKit (problème connu, même
    /// solution que pour les lignes des listes, voir `RowEnvironment`). Avant, la pochette et le fond du lecteur ne
    /// voyaient pas le retour dans l'app : vidés de la mémoire en arrière-plan, ils restaient gris et noir.
    @Environment(\.scenePhase) private var phase

    func makeCoordinator() -> Coordinator { Coordinator(player: player) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.anchor = uiView
        context.coordinator.phase = phase
        // Relu ici aussi (suivi par SwiftUI), pas seulement `open` : une fermeture qui redonne la même valeur (lecteur
        // affiché mais déjà marqué fermé) ne change pas `open`, et SwiftUI peut alors sauter cette mise à jour ; le lecteur
        // ne partait plus. La version poussée le relisait ici.
        context.coordinator.sync(open: player.showFullPlayer)
    }

    @MainActor
    final class Coordinator {
        let player: Player
        weak var anchor: UIView?
        private var host: PlayerHost?
        /// Retrait voulu par l'app ou geste d'iOS lâché pour fermer (sinon : retiré sans que l'app l'ait vu, voir `dismissed`).
        private var closing = false
        /// Changée : le lecteur affiché la reçoit (même vue, rien n'est reconstruit).
        var phase: ScenePhase = .active {
            didSet { if phase != oldValue, let host { host.rootView = root() } }
        }

        private func root() -> AnyView {
            AnyView(PlayerScreen().environment(player).environment(\.scenePhase, phase).tint(Theme.accent))
        }

        init(player: Player) { self.player = player }

        func sync(open: Bool) {
            if open {
                guard host == nil, var top = anchor?.window?.rootViewController else { return }
                while let next = top.presentedViewController { top = next }
                let host = PlayerHost(rootView: root())
                // Noir sous le lecteur le temps que son fond (la pochette assombrie) soit prêt, jamais blanc.
                host.view.backgroundColor = .black
                // Pages laissées à l'écran sous le lecteur : visibles quand on le tire vers le bas. Avant (`.fullScreen`), iOS
                // les retirait à la fin de l'ouverture et les remettait au début de la fermeture : une image sautée à chaque
                // fois (82 ms et 48 ms sur la vidéo du 4 décembre), pile à ces deux moments.
                host.modalPresentationStyle = .overFullScreen
                // Barre d'état réglée par le lecteur, comme avec `.fullScreen`.
                host.modalPresentationCapturesStatusBarAppearance = true
                let options = UIViewController.Transition.ZoomOptions()
                // Geste d'iOS, là où il le ferait de lui-même, mais pochette affichée seulement et vers le bas surtout :
                // glisser de côté change de titre.
                options.interactiveDismissShouldBegin = { context in
                    context.willBegin && PlayerZoom.closable && context.velocity.dy > abs(context.velocity.dx)
                }
                host.preferredTransition = .zoom(options: options) { _ in PlayerZoom.source }
                host.onDismissed = { [weak self] in self?.dismissed() }
                host.onClosing = { [weak self] in
                    self?.closing = true
                    self?.player.showFullPlayer = false
                }
                host.onPresented = { [weak self] in self?.presented() }
                self.host = host
                OpenLab.shared.note("zoom : lecteur créé") // diagnostic (voir `OpenLab`)
                PlayerZoom.opening = true
                top.present(host, animated: true)
                OpenLab.shared.note("zoom : présentation lancée") // diagnostic (voir `OpenLab`)
                // Présentation refusée par iOS (une autre en cours) : le lecteur reste fermé, l'app ne reste pas bloquée
                // derrière un lecteur absent.
                if top.presentedViewController !== host {
                    PlayerZoom.opening = false
                    self.host = nil
                    Task { @MainActor in self.player.showFullPlayer = false }
                }
            } else if let host, !host.isBeingPresented, !host.isBeingDismissed, host.presentingViewController != nil {
                closing = true
                host.dismiss(animated: true)
            }
        }

        /// Fermé pendant le zoom d'ouverture (tiré vers le bas, poignée touchée) : retiré maintenant. iOS ignore un retrait
        /// demandé en pleine présentation ; avant, le lecteur restait donc à l'écran alors qu'il était marqué fermé, et
        /// sans téléchargement (lecteur fermé) : pochette et fond restaient vides jusqu'au titre suivant.
        private func presented() {
            if !player.showFullPlayer { sync(open: false) }
        }

        private func dismissed() {
            host = nil
            PlayerZoom.opening = false // présentation jamais finie (coupée par iOS) : rien n'attend pour toujours
            defer { closing = false }
            guard player.showFullPlayer else { return }
            // Mini-lecteur touché pendant qu'il y rentrait : rouvert maintenant, l'appui n'est pas perdu. Retiré par le geste
            // d'iOS sans que le lâcher ait été signalé : marqué fermé (sinon l'app le croirait encore ouvert).
            if closing { sync(open: true) } else { player.showFullPlayer = false }
        }
    }
}

/// Contrôleur du grand lecteur : prévient quand il est retiré, une fois rentré dans le mini-lecteur. Il est marqué fermé
/// dès le début du zoom (`showFullPlayer` à faux avant le retrait), et dès le lâcher avec le geste d'iOS (`onClosing`) :
/// le mini-lecteur répond tout de suite. Avant, fermé par le geste d'iOS, il ne l'était qu'à la toute fin du zoom : d'ici
/// là, les pages ignoraient les appuis (`allowsHitTesting` dans `RootView`), d'où le délai avant de pouvoir le rouvrir.
final class PlayerHost: UIHostingController<AnyView> {
    override init(rootView: AnyView) {
        super.init(rootView: rootView)
        OpenLab.hosts.withLock { $0 += 1 } // diagnostic (voir `OpenLab`)
    }

    required init?(coder: NSCoder) { nil }

    deinit { OpenLab.hosts.withLock { $0 -= 1 } } // diagnostic (voir `OpenLab`)

    var onDismissed: (() -> Void)?
    /// Geste d'iOS lâché pour fermer (pas revenu en place).
    var onClosing: (() -> Void)?
    /// Présentation finie (voir `ZoomPresenter.Coordinator.presented`).
    var onPresented: (() -> Void)?

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        OpenLab.shared.note("zoom : début") // diagnostic (voir `OpenLab`)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        PlayerZoom.opening = false
        PullState.moving = false
        OpenLab.shared.note("zoom : fini") // diagnostic (voir `OpenLab`)
        // Au tour suivant : pendant cet appel, iOS compte encore la présentation comme en cours.
        DispatchQueue.main.async { [weak self] in self?.onPresented?() }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        guard isBeingDismissed, let transition = transitionCoordinator, transition.isInteractive else { return }
        // Tiré par le geste d'iOS : les travaux prévus après l'ouverture attendent (voir `PullState.waitStill`).
        PullState.moving = true
        // Revenu en place (geste annulé) : `viewDidAppear` le dit immobile.
        transition.notifyWhenInteractionChanges { [weak self] context in
            if !context.isCancelled { self?.onClosing?() }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        PullState.moving = false
        if isBeingDismissed { onDismissed?() }
    }
}

/// Glissement de côté des grandes pochettes, iOS 18 et plus : geste UIKit qui ne démarre qu'à l'horizontale. Vers le bas,
/// rien : c'est le geste d'iOS qui ferme le lecteur en zoom (un geste SwiftUI démarre dans tous les sens et le lui
/// disputerait).
@available(iOS 18, *)
struct SidePan: UIGestureRecognizerRepresentable {
    let onChanged: (CGFloat) -> Void
    /// Arrivée prévue avec l'élan, vitesse, et `true` si iOS a annulé le geste (appel, Centre de contrôle).
    let onEnded: (CGFloat, CGFloat, Bool) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.delegate = context.coordinator
        return pan
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        let window = pan.view?.window
        let x = pan.translation(in: window).x
        switch pan.state {
        case .began, .changed:
            onChanged(x)
        case .ended:
            let v = pan.velocity(in: window).x
            onEnded(x + Self.projection(v), v, false)
        case .cancelled, .failed:
            onEnded(0, 0, true)
        default:
            break
        }
    }

    /// Distance que l'élan ferait encore parcourir en ralentissant comme une liste d'iOS (formule d'Apple, « Designing
    /// Fluid Interfaces ») : l'équivalent de `predictedEndTranslation` du geste SwiftUI.
    static func projection(_ velocity: CGFloat) -> CGFloat {
        let rate = UIScrollView.DecelerationRate.normal.rawValue
        return velocity / 1000 * rate / (1 - rate)
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return false }
            let v = pan.velocity(in: pan.view)
            return abs(v.x) > abs(v.y)
        }
    }
}
