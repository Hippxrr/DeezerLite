import SwiftUI
import UIKit

/// Ouverture et fermeture du grand lecteur en zoom depuis le mini-lecteur, comme Apple Music (iOS 18 et plus) : c'est la
/// transition d'iOS (UIKit) qui fait grandir le lecteur depuis le mini-lecteur et l'y fait rentrer. Tiré vers le bas, il
/// reste en pleine taille et suit le doigt (notre glisser, voir `PullState`), puis, lâché, iOS le fait rentrer dans le
/// mini-lecteur. On lui donne la vue du mini-lecteur elle-même. Avant (essai du 2 décembre, par SwiftUI),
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

    func makeCoordinator() -> Coordinator { Coordinator(player: player) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.anchor = uiView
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

        init(player: Player) { self.player = player }

        func sync(open: Bool) {
            if open {
                guard host == nil, var top = anchor?.window?.rootViewController else { return }
                while let next = top.presentedViewController { top = next }
                let host = PlayerHost(rootView: AnyView(PlayerScreen().environment(player).tint(Theme.accent)))
                // Noir sous le lecteur le temps que son fond (la pochette assombrie) soit prêt, jamais blanc.
                host.view.backgroundColor = .black
                // Pages laissées à l'écran sous le lecteur : visibles quand on le tire vers le bas. Avant (`.fullScreen`), iOS
                // les retirait à la fin de l'ouverture et les remettait au début de la fermeture : une image sautée à chaque
                // fois (82 ms et 48 ms sur la vidéo du 4 décembre), pile à ces deux moments.
                host.modalPresentationStyle = .overFullScreen
                // Barre d'état réglée par le lecteur, comme avec `.fullScreen`.
                host.modalPresentationCapturesStatusBarAppearance = true
                let options = UIViewController.Transition.ZoomOptions()
                // Pas de geste d'iOS : il réduisait le lecteur en carte flottante dès que le doigt tirait. Apple Music le
                // laisse en pleine taille et le fait descendre avec le doigt : c'est notre glisser (voir `PullState`).
                options.interactiveDismissShouldBegin = { _ in false }
                host.preferredTransition = .zoom(options: options) { _ in PlayerZoom.source }
                host.onDismissed = { [weak self] in self?.dismissed() }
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
            // Mini-lecteur touché pendant qu'il y rentrait : rouvert maintenant, l'appui n'est pas perdu.
            if player.showFullPlayer { sync(open: true) }
        }
    }
}

/// Contrôleur du grand lecteur : prévient quand il est retiré, une fois rentré dans le mini-lecteur. Il est marqué fermé
/// dès le début du zoom (`showFullPlayer` à faux avant le retrait) : le mini-lecteur répond tout de suite. Avant, fermé par
/// le geste d'iOS, il ne l'était qu'à la toute fin du zoom : d'ici là, les pages ignoraient les appuis (`allowsHitTesting`
/// dans `RootView`), d'où le délai avant de pouvoir le rouvrir.
final class PlayerHost: UIHostingController<AnyView> {
    override init(rootView: AnyView) {
        super.init(rootView: rootView)
        OpenLab.hosts.withLock { $0 += 1 } // diagnostic (voir `OpenLab`)
    }

    required init?(coder: NSCoder) { nil }

    deinit { OpenLab.hosts.withLock { $0 -= 1 } } // diagnostic (voir `OpenLab`)

    var onDismissed: (() -> Void)?
    /// Présentation finie (voir `ZoomPresenter.Coordinator.presented`).
    var onPresented: (() -> Void)?

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        OpenLab.shared.note("zoom : début") // diagnostic (voir `OpenLab`)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        PlayerZoom.opening = false
        OpenLab.shared.note("zoom : fini") // diagnostic (voir `OpenLab`)
        // Au tour suivant : pendant cet appel, iOS compte encore la présentation comme en cours.
        DispatchQueue.main.async { [weak self] in self?.onPresented?() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed { onDismissed?() }
    }
}
