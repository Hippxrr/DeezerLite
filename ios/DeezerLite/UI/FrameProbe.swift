import UIKit

/// Diagnostic temporaire de fluidité (passage pochette <-> paroles ou file), à retirer une fois la cause trouvée. Le
/// précédent a montré que le tour de l'appui (13 à 35 ms, des images sautées au départ) ne vient pas de notre code
/// (`NowPlayingView.show`, 0 ms) ; son découpage du rendu ne marchait pas sur iOS 27 (rendu ailleurs qu'avant la mise en
/// veille). Ici, chaque tour du fil principal de plus d'une image (8 ms) est découpé en notre code, SwiftUI (mise à jour et
/// mise en page de ses vues, mesurées dans leur `layoutSubviews`) et le reste (rendu d'iOS : dessin, images, calques), avec
/// les vues recalculées pendant ce tour. Compte rendu des 8 derniers passages copié dans le presse-papiers. Uniquement sur
/// le fil principal.
final class FrameProbe: NSObject {
    static let shared = FrameProbe()

    private var link: CADisplayLink?
    private var start: CFTimeInterval = 0
    private var last: CFTimeInterval = 0
    private var title = ""
    private var frames = 0
    private var holes: [String] = []
    private var heavy: [String] = []
    private var events: [String] = []
    private var reports: [String] = []
    /// Tour en cours : réveil du fil principal, temps passé dans `show`, dans SwiftUI, vues recalculées.
    private var woke: CFTimeInterval = 0
    private var ours: CFTimeInterval = 0
    private var oursFrom: CFTimeInterval = 0
    private var swiftUI: CFTimeInterval = 0
    private var bodies: [String: Int] = [:]
    /// Vues SwiftUI déjà suivies (par classe), et mise en page en cours (une imbriquée n'est pas comptée deux fois).
    private var hooked: Set<ObjectIdentifier> = []
    private var depth = 0

    /// Observateurs posés dès le premier affichage du lecteur (voir `count`) : le tour de l'appui est mesuré dès son début,
    /// jusqu'à la mise en veille (rien après).
    private override init() {
        super.init()
        let main = CFRunLoopGetMain()
        let wake = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue, true, CFIndex.min) { [weak self] _, _ in
            guard let self else { return }
            self.woke = CACurrentMediaTime()
            self.ours = 0
            self.swiftUI = 0
            self.bodies = [:]
        }
        let done = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max) { [weak self] _, _ in
            self?.close(CACurrentMediaTime())
        }
        for observer in [wake, done] { CFRunLoopAddObserver(main, observer, .commonModes) }
        // Le lecteur est à l'écran au tour suivant : ses vues SwiftUI sont alors suivies.
        DispatchQueue.main.async { [weak self] in self?.hookHostingViews() }
    }

    /// Début d'un passage (appui, au début de `show`) : `title` décrit le passage et les réglages du lecteur.
    func begin(_ title: String) {
        if link != nil { finish() }
        self.title = title
        frames = 0; holes = []; heavy = []; events = []
        start = CACurrentMediaTime(); last = 0
        oursFrom = start
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    /// Fin de `show` : son temps compte dans le tour de l'appui.
    func shown() {
        guard link != nil else { return }
        ours += CACurrentMediaTime() - oursFrom
    }

    /// Étape du passage (paroles posées, ressort fini…), avec son instant.
    func mark(_ event: String) {
        guard link != nil else { return }
        events.append("\(ms(CACurrentMediaTime())) \(event)")
    }

    /// Vue recalculée (ou liste construite) pendant le tour en cours.
    func count(_ view: String) {
        guard link != nil else { return }
        bodies[view, default: 0] += 1
    }

    /// Fin du tour (avant la mise en veille) : noté s'il a pris plus d'une image.
    private func close(_ now: CFTimeInterval) {
        defer { woke = 0; ours = 0; swiftUI = 0; bodies = [:] }
        guard link != nil, woke > 0, now - woke > 0.0083 else { return }
        let views = bodies.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        heavy.append("\(ms(woke)) \(r(now - woke)) (show \(r(ours)), SwiftUI \(r(swiftUI)), reste \(r(now - woke - ours - swiftUI))"
            + (views.isEmpty ? ")" : " ; \(views))"))
    }

    /// Mise en page de chaque vue SwiftUI à l'écran (lecteur, cellules des listes…) chronométrée : c'est là que SwiftUI
    /// recalcule ses vues et les place. Une classe à la fois, une seule fois.
    private func hookHostingViews() {
        for scene in UIApplication.shared.connectedScenes {
            guard let scene = scene as? UIWindowScene else { continue }
            for window in scene.windows { hook(window) }
        }
    }

    private func hook(_ view: UIView) {
        let type: AnyClass = object_getClass(view) ?? UIView.self
        if NSStringFromClass(type).contains("Hosting"), hooked.insert(ObjectIdentifier(type)).inserted,
           let method = class_getInstanceMethod(type, #selector(UIView.layoutSubviews)) {
            typealias Layout = @convention(c) (AnyObject, Selector) -> Void
            let original = unsafeBitCast(method_getImplementation(method), to: Layout.self)
            let timed: @convention(block) (AnyObject) -> Void = { [weak self] view in
                guard let self else { return original(view, #selector(UIView.layoutSubviews)) }
                self.depth += 1
                let from = CACurrentMediaTime()
                original(view, #selector(UIView.layoutSubviews))
                self.depth -= 1
                if self.depth == 0 { self.swiftUI += CACurrentMediaTime() - from }
            }
            class_replaceMethod(type, #selector(UIView.layoutSubviews), imp_implementationWithBlock(timed), method_getTypeEncoding(method))
        }
        for sub in view.subviews { hook(sub) }
    }

    @objc private func tick(_ l: CADisplayLink) {
        frames += 1
        let period = l.targetTimestamp - l.timestamp
        // Images entières sans rappel : le fil principal a bloqué plus d'une image.
        if last > 0, l.timestamp - last > period * 1.5 {
            holes.append("\(ms(last)) \(r(l.timestamp - last))")
        }
        last = l.timestamp
        if CACurrentMediaTime() - start > 0.8 { finish() }
    }

    private func finish() {
        link?.invalidate()
        link = nil
        // Vues apparues depuis (lecteur ouvert après, cellules des listes) : suivies pour les passages suivants.
        hookHostingViews()
        let info = ProcessInfo.processInfo
        let report = """
        [\(title)] iOS \(UIDevice.current.systemVersion), \(UIScreen.main.maximumFramesPerSecond) Hz, économie \(info.isLowPowerModeEnabled ? "oui" : "non"), chaleur \(info.thermalState.rawValue)
        \(frames) images ; fil principal bloqué : \(holes.isEmpty ? "jamais" : holes.joined(separator: ", "))
        tours lourds : \(heavy.isEmpty ? "aucun" : heavy.joined(separator: " | "))
        étapes : \(events.joined(separator: ", "))
        """
        reports.append(report)
        if reports.count > 8 { reports.removeFirst() }
        UIPasteboard.general.string = reports.joined(separator: "\n\n")
    }

    /// Instant depuis l'appui, en millisecondes.
    private func ms(_ t: CFTimeInterval) -> String { "\(Int(((t - start) * 1000).rounded()))ms" }

    /// Durée en millisecondes.
    private func r(_ d: CFTimeInterval) -> String { "\(Int((d * 1000).rounded()))ms" }
}
