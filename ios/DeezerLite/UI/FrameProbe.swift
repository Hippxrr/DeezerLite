import UIKit

/// Diagnostic temporaire de fluidité (passage pochette <-> paroles ou file), à retirer une fois la cause trouvée. Pendant
/// 0,8 s après chaque appui : chaque image de l'écran est suivie (120 Hz) pour voir si le fil principal a bloqué (images
/// sautées de son côté) ou non (alors c'est le rendu), avec le nombre de fois où chaque vue lourde a été recalculée. Le
/// compte rendu des 8 derniers passages est copié dans le presse-papiers, à coller tel quel.
/// Uniquement sur le fil principal (vues, `NowPlayingView.show`).
final class FrameProbe: NSObject {
    static let shared = FrameProbe()

    private var link: CADisplayLink?
    private var start: CFTimeInterval = 0
    private var last: CFTimeInterval = 0
    private var title = ""
    private var frames = 0
    private var holes: [String] = []
    private var late: [String] = []
    private var bodies: [String: Int] = [:]
    private var events: [String] = []
    private var reports: [String] = []

    /// Début d'un passage (appui) : `title` décrit le passage et les réglages du lecteur.
    func begin(_ title: String) {
        if link != nil { finish() }
        self.title = title
        frames = 0; holes = []; late = []; bodies = [:]; events = []
        start = CACurrentMediaTime(); last = 0
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    /// Étape du passage (paroles posées, ressort fini…), avec son instant.
    func mark(_ event: String) {
        guard link != nil else { return }
        events.append("\(ms(CACurrentMediaTime())) \(event)")
    }

    /// Vue recalculée pendant un passage.
    func count(_ view: String) {
        guard link != nil else { return }
        bodies[view, default: 0] += 1
    }

    @objc private func tick(_ l: CADisplayLink) {
        let now = CACurrentMediaTime()
        frames += 1
        let period = l.targetTimestamp - l.timestamp
        // Rappel en retard sur l'image : le fil principal était occupé juste avant.
        let delay = (now - l.timestamp) * 1000
        if delay > 4 { late.append("\(ms(l.timestamp)) +\(Int(delay))ms") }
        // Images entières sans rappel : le fil principal a bloqué plus d'une image.
        if last > 0, l.timestamp - last > period * 1.5 {
            holes.append("\(ms(last)) \(Int(((l.timestamp - last) * 1000).rounded()))ms")
        }
        last = l.timestamp
        if now - start > 0.8 { finish() }
    }

    private func finish() {
        link?.invalidate()
        link = nil
        let info = ProcessInfo.processInfo
        let fps = UIScreen.main.maximumFramesPerSecond
        let views = bodies.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        let report = """
        [\(title)] iOS \(UIDevice.current.systemVersion), \(fps) Hz, économie \(info.isLowPowerModeEnabled ? "oui" : "non"), chaleur \(info.thermalState.rawValue)
        \(frames) images ; fil principal bloqué : \(holes.isEmpty ? "jamais" : holes.joined(separator: ", "))
        rappels en retard : \(late.isEmpty ? "aucun" : late.joined(separator: ", "))
        vues recalculées : \(views.isEmpty ? "aucune" : views)
        étapes : \(events.joined(separator: ", "))
        """
        reports.append(report)
        if reports.count > 8 { reports.removeFirst() }
        UIPasteboard.general.string = reports.joined(separator: "\n\n")
    }

    /// Instant depuis l'appui, en millisecondes.
    private func ms(_ t: CFTimeInterval) -> String { "\(Int(((t - start) * 1000).rounded()))ms" }
}
