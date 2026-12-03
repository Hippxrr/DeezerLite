import SwiftUI
import UIKit
import ReplayKit
import CoreMedia
import OSLog

/// Diagnostic temporaire de fluidité (Réglages › Diagnostic de fluidité), à retirer une fois la cause des images perdues
/// trouvée. Le grand lecteur s'ouvre sur un vrai titre en lecture, puis la file et les paroles s'ouvrent et se ferment
/// toutes seules, en alternant les ombres des textes et boutons d'avant (dessinées sur chaque élément), allégées (un dessin
/// par bloc) et coupées : le premier diagnostic (11 essais) n'a vu presque aucune image perdue sans elles. Les images vraiment affichées sont comptées sur l'écran
/// enregistré (ReplayKit) ; le fil principal est suivi en même temps (horloge de l'écran, tours longs, CPU), et le tour de
/// l'appui (26 ms à chaque fois) est découpé : notre `show`, les vues refaites (voir `saw`), puis la suite.
@Observable
final class PerfLab {
    static let shared = PerfLab()

    /// Ombres des textes et boutons du grand lecteur pendant l'essai en cours (voir `legible`) : allégées hors diagnostic.
    enum Shadows {
        case light, previous, off

        var label: String {
            switch self {
            case .light: "ombres allégées"
            case .previous: "ombres d'avant"
            case .off: "sans ombres"
            }
        }
    }

    private(set) var shadows = Shadows.light
    private(set) var running = false
    private(set) var status = ""
    private(set) var report = ""
    /// Compte rendu affiché par-dessus l'app à la fin (voir `RootView`) : les Réglages, d'où il est lancé, sont fermés pendant
    /// le diagnostic (iOS ne présente pas le grand lecteur par-dessus une feuille ouverte).
    var presentsReport = false
    /// Posé par le grand lecteur quand il apparaît : montre la pochette (0), la file (1) ou les paroles (2), comme un appui.
    @ObservationIgnored var drive: (@MainActor (Int) -> Void)?
    private let meter = PerfMeter()

    /// `player.current` requis (voir `PerfLabView`) : aucun titre n'est lancé à la place de l'utilisateur.
    @MainActor
    func start(player: Player) {
        guard !running, player.current != nil else { return }
        running = true
        report = ""
        presentsReport = false
        Task { @MainActor in await self.run(player) }
    }

    /// Au début du `body` des vues principales : leurs passages sont notés pendant le diagnostic. Rien d'observé n'est lu
    /// ni changé ici : noter ne redessine rien. `changes` : `Self.perfChanges` de la vue, l'outil de SwiftUI qui dit ce qui
    /// l'a fait refaire (seulement pendant la mesure).
    func saw(_ view: String, changes: (() -> Void)? = nil) { meter.saw(view, changes: changes) }

    /// Mesure de place du grand lecteur (gardée dans son état) qui change : elle le fait refaire. Notée comme une vue, même
    /// si SwiftUI n'écrit rien (voir `saw`).
    func measured(_ name: String, _ old: CGFloat, _ new: CGFloat) {
        if old != new { meter.saw("mesure \(name) changée") }
    }

    @MainActor
    private func run(_ player: Player) async {
        status = "Autorisation d'enregistrer l'écran…"
        await meter.startScreen()
        // Titre en cours mis en pause pendant le diagnostic, relancé à la fin s'il jouait.
        let wasPlaying = player.isPlaying
        if wasPlaying { player.toggle() }
        var lines = context(player)
        status = "Ouverture du lecteur…"
        // Réglages (ou compte rendu précédent) fermés au lancement (voir `ProfileButton`, `RootView`) : leur fermeture finie
        // avant de présenter le lecteur.
        for _ in 0..<30 where player.settingsOpen { try? await Task.sleep(for: .milliseconds(100)) }
        try? await Task.sleep(for: .seconds(0.6))
        player.showFullPlayer = true
        // Ouverture finie et file préparée (0,7 s après l'ouverture).
        try? await Task.sleep(for: .seconds(1.5))
        meter.startMain()
        // Les trois en alternance : la chaleur et le hasard pèsent autant sur chacune.
        let order: [Shadows] = [.previous, .light, .off]
        let total = 12
        var byShadows: [Shadows: [PerfMeter.Passage]] = [:]
        var stopped = false
        essays: for i in 0..<total {
            guard player.showFullPlayer, drive != nil else { stopped = true; break }
            let mode = order[i % order.count]
            let name = mode.label
            status = "\(i + 1)/\(total) · \(name)"
            shadows = mode
            try? await Task.sleep(for: .seconds(1.2))
            var passages: [PerfMeter.Passage] = []
            for _ in 0..<3 {
                for (target, kind) in [(1, "file ↑"), (0, "file ↓"), (2, "paroles ↑"), (0, "paroles ↓")] {
                    guard player.showFullPlayer, let drive = self.drive else { stopped = true; break essays }
                    let start = meter.mark()
                    drive(target)
                    let driven = CACurrentMediaTime() - start.t
                    try? await Task.sleep(for: .seconds(1))
                    var passage = meter.passage(kind: kind, from: start)
                    passage.drive = driven
                    passages.append(passage)
                }
            }
            lines += summary(i + 1, name, passages)
            byShadows[mode, default: []] += passages
        }
        lines += ["", "Ombres des textes et boutons (essais alternés, réunis) :"] + order.map { comparison($0.label, byShadows[$0] ?? []) }
        lines += taps(order.flatMap { byShadows[$0] ?? [] })
        lines.append("")
        lines.append("fin : chaleur \(thermal()), mémoire \(PerfMeter.memory()) Mo" + (stopped ? " ; arrêté avant la fin (lecteur fermé)" : ""))
        finish(player, lines, resume: wasPlaying)
    }

    @MainActor
    private func finish(_ player: Player, _ lines: [String], resume: Bool) {
        meter.stop()
        shadows = .light
        player.showFullPlayer = false
        if resume, !player.isPlaying { player.toggle() }
        report = lines.joined(separator: "\n")
        status = ""
        running = false
        // Une fois le lecteur fermé : le compte rendu et son bouton « Copier ».
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(0.8))
            self.presentsReport = true
        }
    }

    @MainActor
    private func context(_ player: Player) -> [String] {
        let info = Bundle.main.infoDictionary
        let version = "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
        var system = utsname()
        uname(&system)
        let machine = withUnsafeBytes(of: &system.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let defaults = UserDefaults.standard
        let bleed = defaults.bool(forKey: "fullBleedCover") ? "pleine largeur \(defaults.string(forKey: BleedShape.key) ?? BleedShape.saved.rawValue)" : "normale"
        return [
            "Diagnostic de fluidité — Deezer Lite \(version)",
            "\(machine), iOS \(UIDevice.current.systemVersion), écran \(UIScreen.main.maximumFramesPerSecond) Hz, économie \(ProcessInfo.processInfo.isLowPowerModeEnabled ? "oui" : "non"), chaleur \(thermal()), mémoire \(PerfMeter.memory()) Mo",
            "réduire les animations \(UIAccessibility.isReduceMotionEnabled ? "oui" : "non"), réduire la transparence \(UIAccessibility.isReduceTransparencyEnabled ? "oui" : "non")",
            "pochette : \(bleed), recadrage auto \(defaults.bool(forKey: "autoCrop") ? "oui" : "non")",
            "titre en cours : en pause pendant le diagnostic\(player.isFlow ? " (Flow)" : "")",
            "écran enregistré : \(meter.screenState)",
            "",
            "Par essai : 12 passages (3 fois file ↑ ↓ puis paroles ↑ ↓, un par seconde), ombres d'avant, allégées, sans, à tour de rôle. Écran :",
            "images vraiment affichées dans les 0,35 s après l'appui (enregistrement à 60 images/s : un trou = au moins une image",
            "figée) ; « rendu » = perdue sans tour long du fil principal (iOS, puce graphique). Fil principal : horloge de l'écran",
            "sautée et tours > 8 ms, sur 0,6 s.",
        ]
    }

    /// Images perdues avec ces ombres, tous essais réunis.
    private func comparison(_ name: String, _ ps: [PerfMeter.Passage]) -> String {
        let drops = ps.reduce(0) { $0 + $1.drops }
        let touched = ps.filter { $0.drops > 0 }.count
        let early = ps.reduce(0) { $0 + $1.dropTimes.filter { $0 < 0.06 }.count }
        return "  \(name) : \(drops) images perdues sur \(ps.count) passages (\(f(Double(drops) / Double(max(ps.count, 1))))/passage, \(touched) passages touchés, \(early) trous au départ)"
    }

    /// Tour de l'appui découpé, par sens (tous essais) : `show` (notre code), jusqu'à la 1re vue refaite, des vues refaites
    /// (du début de la 1re au début de la dernière), puis la suite (mise en page, mesures, envoi à l'écran). Et les vues
    /// refaites pendant l'appui et sur toute la seconde (images de l'animation comprises), par appui.
    private func taps(_ ps: [PerfMeter.Passage]) -> [String] {
        var lines = ["", "Appui découpé (moyennes par appui, tous essais ; pour le lecteur, ce qui l'a fait refaire d'après SwiftUI) :"]
        for kind in ["file ↑", "file ↓", "paroles ↑", "paroles ↓"] {
            let all = ps.filter { $0.kind == kind }
            guard !all.isEmpty else { continue }
            let n = Double(all.count)
            let turns = all.map(\.tapTurn).filter { $0 > 0 }
            let turn = turns.isEmpty ? 0 : turns.reduce(0, +) / Double(turns.count)
            let drive = all.reduce(0) { $0 + $1.drive } / n
            var line = "  \(kind) : tour \(fine(turn)) (\(turns.count)/\(all.count) > 8 ms), show() \(fine(drive))"
            let splits = all.compactMap(\.split)
            if !splits.isEmpty {
                let k = Double(splits.count)
                let before = splits.reduce(0) { $0 + $1.before } / k
                let views = splits.reduce(0) { $0 + $1.views } / k
                let after = splits.reduce(0) { $0 + $1.after } / k
                line += " ; jusqu'à la 1re vue \(fine(before)) (show() compris), vues \(fine(views)), après les vues \(fine(after))"
            }
            lines.append(line)
            lines.append("    vues refaites pendant l'appui : " + views(all.map(\.tapViews), n))
            lines.append("    vues refaites sur la seconde : " + views(all.map(\.secondViews), n))
            // Seulement si SwiftUI n'a rien écrit sur la sortie standard (voir `PerfMeter.passage`).
            let logged = all.map(\.loggedCauses)
            if logged.contains(where: { !$0.isEmpty }) || !all.contains(where: { $0.tapViews.keys.contains { $0.contains(" changed") } }) {
                lines.append("    causes d'après le journal de SwiftUI, pendant l'appui : " + views(logged, n))
            }
            // Moyenne du 1er passage, du 2e… (sur les appuis qui en ont eu autant).
            let passes = all.map(\.playerPasses)
            if let most = passes.map(\.count).max(), most > 0 {
                let at = (0..<most).map { i -> String in
                    let ts = passes.compactMap { i < $0.count ? $0[i] : nil }
                    return "\(fine(ts.reduce(0, +) / Double(ts.count))) (\(ts.count)/\(all.count))"
                }
                lines.append("    passages du lecteur pendant l'appui, à (depuis l'appui) : " + at.joined(separator: ", "))
            }
        }
        return lines
    }

    /// Passages de chaque vue, par appui, les plus nombreux d'abord.
    private func views(_ counts: [[String: Int]], _ n: Double) -> String {
        var total: [String: Int] = [:]
        for count in counts { for (view, times) in count { total[view, default: 0] += times } }
        guard !total.isEmpty else { return "aucune" }
        return total.sorted { $0.value > $1.value }.map { "\($0.key) \(String(format: "%.1f", Double($0.value) / n))" }.joined(separator: ", ")
    }

    private func summary(_ index: Int, _ name: String, _ ps: [PerfMeter.Passage]) -> [String] {
        guard !ps.isEmpty else { return ["", "[\(index)] \(name) : aucun passage"] }
        let n = Double(ps.count)
        var drops = 0, render = 0, early = 0, touched = 0, shots = 0, stalls = 0, long = 0
        var worstGap = 0.0, worstStall = 0.0, worstTurn = 0.0, cpuMain = 0.0, cpuApp = 0.0
        var firsts: [Double] = [], taps: [Double] = [], cadences: [Double] = []
        for p in ps {
            drops += p.drops
            render += p.renderDrops
            early += p.dropTimes.filter { $0 < 0.06 }.count
            if p.drops > 0 { touched += 1 }
            shots += p.shots
            stalls += p.stalls
            long += p.longTurns
            worstGap = max(worstGap, p.worstGap)
            worstStall = max(worstStall, p.worstStall)
            worstTurn = max(worstTurn, p.worstTurn)
            cpuMain += p.cpuMain
            cpuApp += p.cpuApp
            if let first = p.firstFrame { firsts.append(first) }
            if p.tapTurn > 0 { taps.append(p.tapTurn) }
            if p.shots >= 4 { cadences.append(p.cadence) }
        }
        var kinds: [String] = []
        for kind in ["file ↑", "file ↓", "paroles ↑", "paroles ↓"] {
            let count = ps.filter { $0.kind == kind }.reduce(0) { $0 + $1.drops }
            kinds.append("\(kind) \(count)")
        }
        let firstAverage = firsts.isEmpty ? 0 : firsts.reduce(0, +) / Double(firsts.count)
        let cadence = cadences.sorted().dropFirst(cadences.count / 2).first ?? 0
        let tapText = taps.isEmpty ? "≤ 8 ms" : "\(ms(taps.reduce(0, +) / Double(taps.count))) en moyenne (\(taps.count)/\(ps.count) > 8 ms)"
        var lines = ["", "[\(index)] \(name)"]
        if shots == 0 {
            lines.append("  écran : aucune image reçue (enregistrement refusé ou indisponible)")
        } else {
            lines.append("  écran : \(drops) images perdues (\(f(Double(drops) / n))/passage, \(touched)/\(ps.count) passages touchés), pire trou \(ms(worstGap)), dont rendu \(render) ; au départ (< 60 ms) \(early) trous")
            lines.append("  1re image après \(ms(firstAverage)) en moyenne (max \(ms(firsts.max() ?? 0))) ; enregistrement à \(cadence > 0 ? Int((1 / cadence).rounded()) : 0) images/s")
        }
        lines.append("  par sens : " + kinds.joined(separator: ", "))
        lines.append("  fil principal : \(stalls) images d'horloge sautées (pire \(ms(worstStall))), \(long) tours > 8 ms (pire \(ms(worstTurn))), tour de l'appui \(tapText)")
        lines.append("  CPU : fil principal \(pct(cpuMain / n)), app entière \(pct(cpuApp / n))")
        return lines
    }

    private func thermal() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: "normale"
        case .fair: "tiède"
        case .serious: "chaude"
        case .critical: "critique"
        @unknown default: "?"
        }
    }

    private func ms(_ d: Double) -> String { "\(Int((d * 1000).rounded())) ms" }
    private func fine(_ d: Double) -> String { String(format: "%.1f ms", d * 1000) }
    private func pct(_ d: Double) -> String { "\(Int((d * 100).rounded())) %" }
    private func f(_ d: Double) -> String { String(format: "%.2f", d) }
}

/// Mesures du diagnostic : écran enregistré (images reçues) et fil principal (horloge de l'écran, tours de la boucle, CPU).
final class PerfMeter: NSObject {
    struct Start {
        let t: Double
        let cpuMain: Double
        let cpuApp: Double
        /// Même instant, à l'heure du journal d'iOS (voir `loggedChanges`).
        let date: Date
    }

    struct Passage {
        let kind: String
        var shots = 0
        var drops = 0
        var renderDrops = 0
        var dropTimes: [Double] = []
        var worstGap = 0.0
        var firstFrame: Double?
        var stalls = 0
        var worstStall = 0.0
        var longTurns = 0
        var worstTurn = 0.0
        var tapTurn = 0.0
        var cpuMain = 0.0
        var cpuApp = 0.0
        /// Intervalle habituel entre deux images enregistrées.
        var cadence = 1.0 / 60
        /// Durée de `show` (notre code, appelé par l'appui simulé).
        var drive = 0.0
        /// Tour de l'appui : jusqu'à la 1re vue refaite, des vues refaites, après la dernière.
        var split: (before: Double, views: Double, after: Double)?
        /// Vues refaites (passages de leur `body`) pendant le tour de l'appui, et sur toute la seconde.
        var tapViews: [String: Int] = [:]
        var secondViews: [String: Int] = [:]
        /// Débuts des passages du grand lecteur pendant le tour de l'appui, depuis l'appui : ce que coûte chacun.
        var playerPasses: [Double] = []
        /// Ce qui a refait les vues pendant l'appui, lu dans le journal d'iOS : seulement si rien n'est venu de la sortie standard.
        var loggedCauses: [String: Int] = [:]
    }

    private let lock = NSLock()
    /// Réponse d'iOS à la demande d'enregistrement reçue.
    private var answered = false
    /// Images de l'écran : leur horodatage et leur heure d'arrivée (au cas où l'horloge ne serait pas celle de l'app).
    private var shots: [(pts: Double, arrival: Double)] = []
    private(set) var screenState = "pas demandé"
    private var link: CADisplayLink?
    private var ticks: [Double] = []
    private var period = 1.0 / 120
    private var turns: [(start: Double, end: Double)] = []
    private var woke = 0.0
    private var observers: [CFRunLoopObserver] = []
    /// Passages au début du `body` des vues principales (voir `PerfLab.saw`), seulement pendant la mesure.
    private var bodies: [(view: String, t: Double)] = []
    /// Sortie standard envoyée dans un fichier pendant la mesure, relue à chaque passage : `_printChanges` y écrit.
    private var changesReader: FileHandle?
    private var savedStdout: Int32 = -1

    func saw(_ view: String, changes: (() -> Void)? = nil) {
        guard link != nil else { return }
        let t = CACurrentMediaTime()
        var name = view
        if let changes, let reader = changesReader {
            changes()
            fflush(stdout)
            // Ex. « NowPlayingView: _panel, _titleUp changed. » (un `print` ailleurs dans l'app, au même moment, y serait aussi).
            let text = String(decoding: reader.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { name = text.split(separator: "\n").joined(separator: " | ") }
        }
        bodies.append((name, t))
    }

    /// Enregistrement de l'écran (iOS demande l'autorisation) : chaque image affichée arrive ici, rien n'est gardé.
    func startScreen() async {
        let recorder = RPScreenRecorder.shared()
        guard recorder.isAvailable else {
            screenState = "indisponible"
            return
        }
        lock.withLock { answered = false }
        recorder.startCapture(handler: { [weak self] buffer, type, error in
            guard type == .video, error == nil, let self else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
            let arrival = CACurrentMediaTime()
            self.lock.withLock { self.shots.append((pts, arrival)) }
        }, completionHandler: { [weak self] error in
            guard let self else { return }
            self.lock.withLock {
                self.screenState = error.map { "refusé (\($0.localizedDescription))" } ?? "oui"
                self.answered = true
            }
        })
        // Réponse d'iOS (autorisation comprise) attendue 30 s au plus : sans elle, le diagnostic continue sans l'écran
        // au lieu de rester bloqué.
        for _ in 0..<300 {
            if lock.withLock({ answered }) { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
        lock.withLock { screenState = "pas de réponse d'iOS" }
    }

    /// Horloge de l'écran à 120 Hz et tours de la boucle du fil principal (du réveil à la mise en veille).
    func startMain() {
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
        // Fichier ouvert deux fois (écriture pour la sortie standard, lecture pour nous) : chacun sa position.
        let path = NSTemporaryDirectory() + "perflab-changes.txt"
        let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        if fd >= 0 {
            fflush(stdout)
            savedStdout = dup(STDOUT_FILENO)
            dup2(fd, STDOUT_FILENO)
            close(fd)
            changesReader = FileHandle(forReadingAtPath: path)
        }
        let wake: CFRunLoopObserver = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue, true, CFIndex.min) { [weak self] _, _ in
            self?.woke = CACurrentMediaTime()
        }
        let done: CFRunLoopObserver = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max) { [weak self] _, _ in
            guard let self, self.woke > 0 else { return }
            let now = CACurrentMediaTime()
            if now - self.woke > 0.0083 { self.turns.append((self.woke, now)) }
            self.woke = 0
        }
        observers = [wake, done]
        for observer in observers { CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes) }
    }

    func stop() {
        link?.invalidate()
        link = nil
        for observer in observers { CFRunLoopObserverInvalidate(observer) }
        observers = []
        RPScreenRecorder.shared().stopCapture { _ in } // sans effet s'il n'avait pas démarré
        lock.withLock { shots = [] }
        ticks = []
        turns = []
        bodies = []
        if savedStdout >= 0 {
            fflush(stdout)
            dup2(savedStdout, STDOUT_FILENO)
            close(savedStdout)
            savedStdout = -1
        }
        try? changesReader?.close()
        changesReader = nil
        try? FileManager.default.removeItem(atPath: NSTemporaryDirectory() + "perflab-changes.txt")
    }

    @objc private func tick(_ l: CADisplayLink) {
        period = l.targetTimestamp - l.timestamp
        ticks.append(l.timestamp)
    }

    /// Juste avant l'appui simulé.
    func mark() -> Start {
        Start(t: CACurrentMediaTime(), cpuMain: Self.threadCPU(), cpuApp: Self.processCPU(), date: Date())
    }

    /// Une seconde après l'appui : ce qu'il a coûté.
    func passage(kind: String, from s: Start) -> Passage {
        let now = CACurrentMediaTime()
        var p = Passage(kind: kind)
        p.cpuMain = (Self.threadCPU() - s.cpuMain) / (now - s.t)
        p.cpuApp = (Self.processCPU() - s.cpuApp) / (now - s.t)
        let mainEnd = s.t + 0.6
        let long = turns.filter { $0.end > s.t && $0.start < mainEnd }
        p.longTurns = long.count
        p.worstTurn = long.map { $0.end - $0.start }.max() ?? 0
        let tap = long.first { $0.start <= s.t && $0.end >= s.t }
        p.tapTurn = tap.map { $0.end - $0.start } ?? 0
        let seen = bodies.filter { $0.t >= s.t && $0.t <= now }
        p.secondViews = Self.count(seen)
        if let tap {
            let inTap = seen.filter { $0.t <= tap.end }
            p.tapViews = Self.count(inTap)
            p.playerPasses = inTap.filter { $0.view.hasPrefix("NowPlayingView") }.map { $0.t - s.t }
            // Lu après la seconde de mesure, hors de toute fenêtre mesurée (la lecture du journal est lente).
            if !inTap.contains(where: { $0.view.contains(" changed") }) {
                p.loggedCauses = Self.count(Self.loggedChanges(from: s.date, to: s.date.addingTimeInterval(tap.end - s.t)).map { (view: $0, t: 0.0) })
            }
            if let first = inTap.first, let last = inTap.last {
                p.split = (first.t - s.t, last.t - first.t, tap.end - last.t)
            }
        }
        bodies.removeAll { $0.t <= now } // déjà comptés
        let tk = ticks.filter { $0 >= s.t - 0.02 && $0 <= mainEnd }
        for (a, b) in zip(tk, tk.dropFirst()) where b - a > period * 1.5 {
            p.stalls += Int(((b - a) / period).rounded()) - 1
            p.worstStall = max(p.worstStall, b - a)
        }
        let all = lock.withLock { shots }
        guard let last = all.last else { return p }
        // Horodatage à l'horloge de l'app en principe ; sinon, l'heure d'arrivée.
        let usePts = abs(last.arrival - last.pts) < 0.5
        let times = all.map { usePts ? $0.pts : $0.arrival }.filter { $0 > s.t && $0 <= s.t + 0.35 }
        p.shots = times.count
        p.firstFrame = times.first.map { $0 - s.t }
        // Intervalle habituel de l'enregistrement (médiane), pour ne pas compter comme perdues des images jamais envoyées.
        let steps = zip(times, times.dropFirst()).map { $1 - $0 }.filter { $0 < 0.05 }.sorted()
        let frame = steps.count >= 3 ? max(steps[steps.count / 2], 1.0 / 120) : 1.0 / 60
        p.cadence = frame
        for (a, b) in zip(times, times.dropFirst()) where b - a > frame * 1.5 {
            let missed = Int(((b - a) / frame).rounded()) - 1
            p.drops += missed
            p.dropTimes.append(a - s.t)
            p.worstGap = max(p.worstGap, b - a)
            if !turns.contains(where: { $0.start < b && $0.end > a }) { p.renderDrops += missed }
        }
        return p
    }

    /// Messages « … changed. » de `_logChanges` (journal d'iOS, sous-système SwiftUI) entre ces deux instants.
    private static func loggedChanges(from start: Date, to end: Date) -> [String] {
        guard let store = try? OSLogStore(scope: .currentProcessIdentifier),
              let entries = try? store.getEntries(at: store.position(date: start),
                                                  matching: NSPredicate(format: "subsystem == %@", "com.apple.SwiftUI"))
        else { return [] }
        var found: [String] = []
        for entry in entries {
            if entry.date > end { break }
            if entry.date >= start, entry.composedMessage.contains(" changed") { found.append(entry.composedMessage) }
        }
        return found
    }

    private static func count(_ list: [(view: String, t: Double)]) -> [String: Int] {
        list.reduce(into: [:]) { $0[$1.view, default: 0] += 1 }
    }

    /// Temps de calcul du fil appelant (le fil principal ici), en secondes.
    private static func threadCPU() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e9 }

    /// Temps de calcul de toute l'app (tous ses fils : son, téléchargements…), en secondes.
    private static func processCPU() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
    }

    /// Mémoire de l'app (celle qu'iOS compte), en Mo.
    static func memory() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : -1
    }
}

/// Avancement du diagnostic, en haut du grand lecteur pendant qu'il tourne.
struct PerfLabBadge: View {
    var body: some View {
        let lab = PerfLab.shared
        if lab.running {
            Text(lab.status)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.black.opacity(0.6), in: Capsule())
                .allowsHitTesting(false)
        }
    }
}

/// Réglages › Diagnostic de fluidité : lancer, suivre, copier le compte rendu.
struct PerfLabView: View {
    @Environment(Player.self) private var player
    @State private var copied = false
    /// Appui sur « Lancer » sans titre en cours : rien n'est lancé à sa place.
    @State private var noTrack = false

    var body: some View {
        let lab = PerfLab.shared
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(tr("Le grand lecteur s'ouvre sur le titre en cours, mis en pause, puis la file et les paroles s'ouvrent et se ferment toutes seules, en alternant les ombres des textes d'avant, allégées et coupées (environ 3 minutes). Ne touche à rien. iOS demande d'abord l'autorisation d'enregistrer l'écran : elle sert seulement à compter les images affichées, rien n'est gardé."))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button {
                    copied = false
                    noTrack = player.current == nil
                    lab.start(player: player)
                } label: {
                    Text(lab.running ? lab.status : tr("Lancer le diagnostic")).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(lab.running)
                if noTrack && player.current == nil {
                    Text(tr("Lance d'abord un titre : il sera mis en pause pendant le diagnostic."))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.red)
                }
                if !lab.report.isEmpty {
                    Button {
                        UIPasteboard.general.string = lab.report
                        copied = true
                    } label: {
                        Label(copied ? tr("Copié") : tr("Copier le diagnostic"), systemImage: copied ? "checkmark" : "doc.on.doc")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    Text(lab.report)
                        .font(.caption2.monospaced())
                        .textSelection(.enabled)
                }
            }
            .padding(16)
        }
        .navigationTitle(tr("Diagnostic de fluidité"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

extension View {
    /// Ce qui a fait refaire la vue, d'après SwiftUI (diagnostic, voir `PerfMeter.saw`) : sur la sortie standard et, au cas
    /// où iOS ne l'y écrirait plus, dans son journal.
    @MainActor
    static func perfChanges() {
        _printChanges()
        if #available(iOS 17.1, *) { _logChanges() }
    }
}
