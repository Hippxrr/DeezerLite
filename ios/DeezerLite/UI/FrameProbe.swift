import UIKit

/// Diagnostic temporaire de fluidité (passage pochette <-> paroles ou file), à retirer une fois la cause trouvée. Le
/// précédent a montré des images sautées au tout début du passage (le tour de l'appui) sans dire qui prend ce temps : ici,
/// chaque tour du fil principal de plus d'une image (8 ms) est découpé en notre code (`NowPlayingView.show`), le reste
/// avant le rendu (SwiftUI, gestes) et le rendu (mise en page, dessin), avec les vues recalculées pendant ce tour. Compte
/// rendu des 8 derniers passages copié dans le presse-papiers. Uniquement sur le fil principal.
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
    /// Tour en cours : réveil du fil principal, temps passé dans `show`, début du rendu, vues recalculées.
    private var woke: CFTimeInterval = 0
    private var ours: CFTimeInterval = 0
    private var oursFrom: CFTimeInterval = 0
    private var renderFrom: CFTimeInterval = 0
    private var bodies: [String: Int] = [:]

    /// Observateurs posés dès le premier affichage du lecteur (voir `count`) : le tour de l'appui est mesuré dès son début.
    /// Le rendu de Core Animation se fait juste avant la mise en veille (ordre 2 000 000) : un observateur juste avant, un
    /// juste après.
    private override init() {
        super.init()
        let main = CFRunLoopGetMain()
        let wake = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue, true, CFIndex.min) { [weak self] _, _ in
            guard let self else { return }
            self.woke = CACurrentMediaTime()
            self.ours = 0
            self.bodies = [:]
        }
        let render = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 1_999_999) { [weak self] _, _ in
            self?.renderFrom = CACurrentMediaTime()
        }
        let done = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 2_000_001) { [weak self] _, _ in
            self?.close(CACurrentMediaTime())
        }
        for observer in [wake, render, done] { CFRunLoopAddObserver(main, observer, .commonModes) }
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

    /// Fin du tour (rendu fait) : noté s'il a pris plus d'une image.
    private func close(_ now: CFTimeInterval) {
        defer { woke = 0; ours = 0; bodies = [:] }
        guard link != nil, woke > 0, now - woke > 0.0083 else { return }
        let render = renderFrom >= woke ? now - renderFrom : 0
        let views = bodies.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        heavy.append("\(ms(woke)) \(r(now - woke)) (show \(r(ours)), avant rendu \(r(now - woke - render - ours)), rendu \(r(render))"
            + (views.isEmpty ? ")" : " ; \(views))"))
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
