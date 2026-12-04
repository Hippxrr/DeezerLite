import SwiftUI
import UIKit

/// Ouverture et fermeture du grand lecteur en zoom depuis le mini-lecteur, comme Apple Music (iOS 18 et plus) : c'est la
/// transition d'iOS (UIKit) qui fait grandir le lecteur depuis le mini-lecteur et l'y fait rentrer, en suivant le doigt
/// quand on le tire vers le bas. On lui donne la vue du mini-lecteur elle-même. Avant (essai du 2 décembre, par SwiftUI),
/// iOS cherchait le mini-lecteur par un identifiant, ne le trouvait pas dans la barre d'onglets et partait d'un petit
/// carré au milieu de l'écran, sans geste de fermeture. iOS 17 : le lecteur monte du bas (voir `PlayerCover`).
enum PlayerZoom {
    static let native: Bool = {
        if #available(iOS 18, *) { return true }
        return false
    }()
    /// Mini-lecteur à l'écran (dans la barre d'onglets ou flottant) : départ et arrivée du zoom.
    static weak var source: UIView?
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
        /// Gardé (référence faible) même hors de l'écran : lecteur ouvert, iOS retire les pages de l'écran, mini-lecteur
        /// compris, et les y remet juste avant de le refermer. Effacé, le zoom de fermeture n'aurait plus de point d'arrivée.
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { PlayerZoom.source = self }
        }
    }
}

/// Présente le grand lecteur par UIKit quand `showFullPlayer` passe à vrai, et le retire quand il repasse à faux. Fermé
/// par le geste d'iOS : `showFullPlayer` remis à faux.
@available(iOS 18, *)
struct ZoomPresenter: UIViewRepresentable {
    let player: Player

    func makeCoordinator() -> Coordinator { Coordinator(player: player) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.anchor = uiView
        context.coordinator.sync(open: player.showFullPlayer)
    }

    @MainActor
    final class Coordinator {
        let player: Player
        weak var anchor: UIView?
        private var host: PlayerHost?
        /// Retiré par l'app (et non par le geste d'iOS).
        private var closing = false

        init(player: Player) { self.player = player }

        func sync(open: Bool) {
            if open {
                guard host == nil, var top = anchor?.window?.rootViewController else { return }
                while let next = top.presentedViewController { top = next }
                let host = PlayerHost(rootView: AnyView(PlayerScreen().environment(player).tint(Theme.accent)))
                // Noir sous le lecteur le temps que son fond (la pochette assombrie) soit prêt, jamais blanc.
                host.view.backgroundColor = .black
                host.modalPresentationStyle = .fullScreen
                let options = UIViewController.Transition.ZoomOptions()
                // Là où iOS le ferait de lui-même, mais seulement sur la pochette, et vers le bas surtout : glisser de côté
                // change de titre.
                options.interactiveDismissShouldBegin = { context in
                    context.willBegin && PlayerZoom.closable && context.velocity.dy > abs(context.velocity.dx)
                }
                host.preferredTransition = .zoom(options: options) { _ in PlayerZoom.source }
                host.onDismissed = { [weak self] in self?.dismissed() }
                self.host = host
                top.present(host, animated: true)
                // Présentation refusée par iOS (une autre en cours) : le lecteur reste fermé, l'app ne reste pas bloquée
                // derrière un lecteur absent.
                if top.presentedViewController !== host {
                    self.host = nil
                    Task { @MainActor in self.player.showFullPlayer = false }
                }
            } else if let host, !closing, !host.isBeingDismissed, host.presentingViewController != nil {
                closing = true
                host.dismiss(animated: true)
            }
        }

        private func dismissed() {
            host = nil
            if closing {
                closing = false
                // Rouvert pendant qu'il rentrait dans le mini-lecteur.
                if player.showFullPlayer { sync(open: true) }
            } else if player.showFullPlayer {
                player.showFullPlayer = false
            }
        }
    }
}

/// Contrôleur du grand lecteur : prévient quand il est retiré (geste d'iOS compris).
final class PlayerHost: UIHostingController<AnyView> {
    var onDismissed: (() -> Void)?

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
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
    /// Fluid Interfaces ») : l'équivalent de `predictedEndTranslation` du geste SwiftUI d'avant.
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
