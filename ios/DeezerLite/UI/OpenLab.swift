import SwiftUI
import UIKit

/// Diagnostic temporaire de fluidité à l'ouverture du grand lecteur (Réglages › Diagnostic de fluidité), à retirer une fois
/// la cause des images perdues trouvée (vidéo du 4 décembre : 58 et 75 ms vers la fin du zoom). Mesure activée, chaque
/// ouverture est suivie pendant 1,5 s : horloge de l'écran sautée, tours longs du fil principal, envois à l'écran (Core
/// Animation), parties du lecteur refaites et ce qui les a fait refaire (d'après SwiftUI), étapes du zoom. Rien n'est
/// mesuré en dehors de ces 1,5 s, ni quand la mesure est coupée.
@MainActor
@Observable
final class OpenLab {
    static let shared = OpenLab()

    /// Réglage du diagnostic : mesure des ouvertures (coupée à chaque lancement de l'app).
    var enabled = false
    /// Comptes rendus, un par ouverture.
    private(set) var reports: [String] = []

    @ObservationIgnored private var start: CFTimeInterval = 0
    @ObservationIgnored private var measuring = false
    @ObservationIgnored private var events: [(t: Double, text: String)] = []
    @ObservationIgnored private var link: CADisplayLink?
    @ObservationIgnored private var lastTick: CFTimeInterval = 0
    @ObservationIgnored private var period = 1.0 / 120
    @ObservationIgnored private var woke: CFTimeInterval = 0
    @ObservationIgnored private var committing: CFTimeInterval = 0
    @ObservationIgnored private var observers: [CFRunLoopObserver] = []
    @ObservationIgnored private var ticker: Ticker?
    /// Sortie standard envoyée dans un fichier pendant la mesure, relue à chaque partie refaite : `_printChanges` y écrit.
    @ObservationIgnored private var changesReader: FileHandle?
    @ObservationIgnored private var savedStdout: Int32 = -1

    /// Grand lecteur demandé (voir `Player.showFullPlayer`) : début de la mesure.
    func opened() {
        guard enabled, !measuring else { return }
        measuring = true
        start = CACurrentMediaTime()
        events = [(0, "ouverture demandée")]
        startMain()
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            self.finish()
        }
    }

    /// Étape notée (zoom, mesure de place changée…).
    func note(_ text: String) {
        guard measuring else { return }
        events.append((CACurrentMediaTime() - start, text))
    }

    /// Au début du `body` des vues suivies : notée avec ce qui l'a fait refaire. Rien d'observé n'est lu ni changé ici.
    func saw(_ view: String, changes: (() -> Void)? = nil) {
        guard measuring else { return }
        let t = CACurrentMediaTime()
        var text = view
        if let changes, let reader = changesReader {
            changes()
            fflush(stdout)
            // Ex. « NowPlayingView: _titleTop changed. »
            let said = String(decoding: reader.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !said.isEmpty { text = said.split(separator: "\n").joined(separator: " | ") }
        }
        events.append((t - start, "refait : " + text))
    }

    /// Mesure de place gardée dans l'état du lecteur : changée, elle le fait refaire.
    func measured(_ name: String, _ old: CGFloat, _ new: CGFloat) {
        if old != new { note("mesure \(name) : \(Int(old)) → \(Int(new))") }
    }

    func clear() { reports = [] }

    var text: String { ([Self.context()] + reports).joined(separator: "\n\n") }

    private func startMain() {
        let ticker = Ticker { [weak self] l in self?.tick(l) }
        let link = CADisplayLink(target: ticker, selector: #selector(Ticker.tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.ticker = ticker
        self.link = link
        lastTick = 0
        // Fichier ouvert deux fois (écriture pour la sortie standard, lecture pour nous) : chacun sa position.
        let path = NSTemporaryDirectory() + "openlab-changes.txt"
        let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        if fd >= 0 {
            fflush(stdout)
            savedStdout = dup(STDOUT_FILENO)
            dup2(fd, STDOUT_FILENO)
            close(fd)
            changesReader = FileHandle(forReadingAtPath: path)
        }
        // Tour du fil principal : du réveil à la mise en veille.
        let wake = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue, true, CFIndex.min) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.woke = CACurrentMediaTime() }
        }
        let done = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self, self.woke > 0 else { return }
                let now = CACurrentMediaTime()
                if now - self.woke > 0.004 {
                    self.events.append((self.woke - self.start, "tour du fil principal \(Self.ms(now - self.woke)) (jusqu'à \(Self.ms(now - self.start)))"))
                }
                self.woke = 0
            }
        }
        // Juste avant et juste après l'envoi à l'écran de Core Animation (son observateur est à l'ordre 2 000 000).
        let sending = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue
        let sendStart = CFRunLoopObserverCreateWithHandler(nil, sending, true, 1_999_999) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.committing = CACurrentMediaTime() }
        }
        let sendEnd = CFRunLoopObserverCreateWithHandler(nil, sending, true, 2_000_001) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self, self.committing > 0 else { return }
                let now = CACurrentMediaTime()
                if now - self.committing > 0.002 {
                    self.events.append((self.committing - self.start, "envoi à l'écran \(Self.ms(now - self.committing))"))
                }
                self.committing = 0
            }
        }
        observers = [wake, done, sendStart, sendEnd].compactMap { $0 }
        for observer in observers { CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes) }
    }

    private func tick(_ l: CADisplayLink) {
        period = l.targetTimestamp - l.timestamp
        if lastTick > 0, l.timestamp - lastTick > period * 1.5 {
            let skipped = Int(((l.timestamp - lastTick) / period).rounded()) - 1
            events.append((lastTick - start, "horloge de l'écran sautée : \(skipped) image(s), \(Self.ms(l.timestamp - lastTick))"))
        }
        lastTick = l.timestamp
    }

    private func finish() {
        link?.invalidate()
        link = nil
        ticker = nil
        for observer in observers { CFRunLoopObserverInvalidate(observer) }
        observers = []
        if savedStdout >= 0 {
            fflush(stdout)
            dup2(savedStdout, STDOUT_FILENO)
            close(savedStdout)
            savedStdout = -1
        }
        try? changesReader?.close()
        changesReader = nil
        try? FileManager.default.removeItem(atPath: NSTemporaryDirectory() + "openlab-changes.txt")
        measuring = false
        let skips = events.filter { $0.text.hasPrefix("horloge") }.count
        let lines = events.sorted { $0.t < $1.t }.map { "+\(Self.ms($0.t)) \($0.text)" }
        reports.append((["Ouverture \(reports.count + 1) : \(skips) saut(s) d'horloge, écran \(Int((1 / period).rounded())) Hz"] + lines)
            .joined(separator: "\n"))
    }

    private static func ms(_ d: Double) -> String { String(format: "%.1f ms", d * 1000) }

    private static func context() -> String {
        let info = Bundle.main.infoDictionary
        let version = "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
        var system = utsname()
        uname(&system)
        let machine = withUnsafeBytes(of: &system.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let defaults = UserDefaults.standard
        let bleed = defaults.bool(forKey: "fullBleedCover") ? "pleine largeur \(defaults.string(forKey: BleedShape.key) ?? BleedShape.saved.rawValue)" : "normale"
        let thermal = ["normale", "tiède", "chaude", "critique"][min(ProcessInfo.processInfo.thermalState.rawValue, 3)]
        return [
            "Diagnostic d'ouverture — Deezer Lite \(version)",
            "\(machine), iOS \(UIDevice.current.systemVersion), écran \(UIScreen.main.maximumFramesPerSecond) Hz, économie \(ProcessInfo.processInfo.isLowPowerModeEnabled ? "oui" : "non"), chaleur \(thermal)",
            "réduire les animations \(UIAccessibility.isReduceMotionEnabled ? "oui" : "non"), réduire la transparence \(UIAccessibility.isReduceTransparencyEnabled ? "oui" : "non"), pochette \(bleed)",
        ].joined(separator: "\n")
    }

    /// Cible de l'horloge de l'écran (`CADisplayLink` garde sa cible : pas le diagnostic lui-même).
    private final class Ticker: NSObject {
        let action: @MainActor (CADisplayLink) -> Void
        init(_ action: @escaping @MainActor (CADisplayLink) -> Void) { self.action = action }
        @objc func tick(_ l: CADisplayLink) { MainActor.assumeIsolated { action(l) } }
    }
}

/// Réglages › Diagnostic de fluidité : activer la mesure, copier le compte rendu.
struct OpenLabView: View {
    @State private var copied = false

    var body: some View {
        @Bindable var lab = OpenLab.shared
        Form {
            Section {
                Toggle(tr("Mesurer les ouvertures du lecteur"), isOn: $lab.enabled)
            } footer: {
                Text(tr("Active la mesure, ferme les Réglages, puis ouvre le grand lecteur depuis le mini-lecteur 5 fois (attends 2 secondes avant de le refermer). Reviens ici et copie le compte rendu."))
            }
            Section {
                LabeledContent(tr("Ouvertures mesurées"), value: "\(lab.reports.count)")
                Button {
                    UIPasteboard.general.string = lab.text
                    copied = true
                } label: {
                    Label(copied ? tr("Copié") : tr("Copier le diagnostic"), systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .disabled(lab.reports.isEmpty)
                Button(tr("Effacer"), role: .destructive) {
                    lab.clear()
                    copied = false
                }
                .disabled(lab.reports.isEmpty)
            }
        }
        .navigationTitle(tr("Diagnostic de fluidité"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

extension View {
    /// Ce qui a fait refaire la vue, d'après SwiftUI (diagnostic, voir `OpenLab.saw`), écrit sur la sortie standard.
    @MainActor
    static func perfChanges() { _printChanges() }
}
