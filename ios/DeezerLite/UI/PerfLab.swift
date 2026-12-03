import SwiftUI
import UIKit
import ReplayKit
import CoreMedia

/// Diagnostic temporaire de fluidité (Réglages › Diagnostic de fluidité), à retirer une fois la cause des images perdues
/// trouvée. Le grand lecteur s'ouvre sur un vrai titre en lecture, puis la file et les paroles s'ouvrent et se ferment
/// toutes seules, avec chaque fois un effet coupé (fond, ombres, app dessous…) ou une autre pochette. Les images vraiment
/// affichées sont comptées sur l'écran enregistré (ReplayKit, comme une vidéo d'enregistrement d'écran) ; le fil principal
/// est suivi en même temps (horloge de l'écran, tours longs, CPU). Une image perdue sans tour long du fil principal vient du
/// rendu (iOS, puce graphique), pas de SwiftUI : c'est ce que FrameProbe ne savait pas séparer. Compte rendu à copier.
@Observable
final class PerfLab {
    static let shared = PerfLab()

    enum Effect: CaseIterable {
        case appBehind, backdrop, shadows, coverShadow

        var label: String {
            switch self {
            case .appBehind: "app dessous masquée"
            case .backdrop: "image du fond coupée"
            case .shadows: "ombres des textes et boutons coupées"
            case .coverShadow: "ombre de la pochette coupée"
            }
        }
    }

    /// Effets coupés pendant l'essai en cours (vide hors diagnostic), lus par les vues concernées.
    private(set) var off: Set<Effect> = []
    private(set) var running = false
    private(set) var status = ""
    private(set) var report = ""
    /// Compte rendu affiché par-dessus l'app à la fin (voir `RootView`) : les Réglages, d'où il est lancé, sont fermés pendant
    /// le diagnostic (iOS ne présente pas le grand lecteur par-dessus une feuille ouverte).
    var presentsReport = false
    /// Posé par le grand lecteur quand il apparaît : montre la pochette (0), la file (1) ou les paroles (2), comme un appui.
    @ObservationIgnored var drive: (@MainActor (Int) -> Void)?
    /// Glissé vers le bas en cours (voir `swipes`) : doigt posé, puis lâcher.
    @ObservationIgnored private var pullStart: PerfMeter.Start?
    @ObservationIgnored private var pullRelease: PerfMeter.Start?
    private let meter = PerfMeter()

    func start(player: Player) {
        guard !running else { return }
        running = true
        report = ""
        presentsReport = false
        Task { @MainActor in await self.run(player) }
    }

    private struct Config {
        let name: String
        var off: Set<Effect> = []
        /// Pochette imposée (pleine largeur, hauteur) ; `nil` : celle des réglages.
        var mode: (bleed: Bool, shape: String?)?
    }

    @MainActor
    private func run(_ player: Player) async {
        let defaults = UserDefaults.standard
        let savedBleed = defaults.bool(forKey: "fullBleedCover")
        let savedShape = defaults.string(forKey: BleedShape.key)
        status = "Autorisation d'enregistrer l'écran…"
        await meter.startScreen()
        // Un vrai titre en lecture : celui en cours, sinon Flow.
        if player.current == nil {
            status = "Lancement de Flow…"
            player.tapFlow()
        } else if !player.isPlaying {
            player.toggle()
        }
        for _ in 0..<200 where !(player.current != nil && player.isPlaying) {
            try? await Task.sleep(for: .milliseconds(100))
        }
        var lines = context(player, bleed: savedBleed, shape: savedShape)
        guard player.current != nil else {
            finish(player, lines + ["Arrêté : aucun titre n'a pu être lancé."], bleed: savedBleed, shape: savedShape)
            return
        }
        status = "Ouverture du lecteur…"
        // Réglages (ou compte rendu précédent) fermés au lancement (voir `ProfileButton`, `RootView`) : leur fermeture finie
        // avant de présenter le lecteur.
        for _ in 0..<30 where player.settingsOpen { try? await Task.sleep(for: .milliseconds(100)) }
        try? await Task.sleep(for: .seconds(0.6))
        player.showFullPlayer = true
        // Ouverture finie et file préparée (0,7 s après l'ouverture).
        try? await Task.sleep(for: .seconds(1.5))
        meter.startMain()
        let configs: [Config] = [Config(name: "réglages actuels, rien de coupé")]
            + Effect.allCases.map { Config(name: $0.label, off: [$0]) }
            + [Config(name: "tout coupé", off: Set(Effect.allCases)),
               Config(name: "réglages actuels, contrôle (chaleur)"),
               Config(name: "pochette normale", mode: (false, nil)),
               Config(name: "pochette pleine largeur entière", mode: (true, BleedShape.whole.rawValue)),
               Config(name: "pochette pleine largeur haute", mode: (true, BleedShape.tall.rawValue))]
        var stopped = false
        essays: for (i, config) in configs.enumerated() {
            guard player.showFullPlayer, drive != nil else { stopped = true; break }
            status = "\(i + 1)/\(configs.count) · \(config.name)"
            off = config.off
            let mode: (bleed: Bool, shape: String?) = config.mode ?? (savedBleed, savedShape)
            defaults.set(mode.bleed, forKey: "fullBleedCover")
            if let shape = mode.shape { defaults.set(shape, forKey: BleedShape.key) } else { defaults.removeObject(forKey: BleedShape.key) }
            // Le temps de refaire le lecteur et son fond (plus long quand la pochette change).
            try? await Task.sleep(for: .seconds(config.mode == nil ? 1.2 : 2.5))
            var passages: [PerfMeter.Passage] = []
            for _ in 0..<3 {
                for (target, kind) in [(1, "file ↑"), (0, "file ↓"), (2, "paroles ↑"), (0, "paroles ↓")] {
                    guard player.showFullPlayer, let drive = self.drive else { stopped = true; break essays }
                    let start = meter.mark()
                    drive(target)
                    try? await Task.sleep(for: .seconds(1))
                    passages.append(meter.passage(kind: kind, from: start))
                }
            }
            lines += summary(i + 1, config.name, passages)
        }
        if !stopped { lines += await swipes(player, index: configs.count + 1, bleed: savedBleed, shape: savedShape) }
        lines.append("")
        lines.append("fin : chaleur \(thermal()), mémoire \(PerfMeter.memory()) Mo" + (stopped ? " ; arrêté avant la fin (lecteur fermé)" : ""))
        finish(player, lines, bleed: savedBleed, shape: savedShape)
    }

    /// Appelés par `PullState` : doigt posé sur le lecteur, puis lâcher.
    func pullBegan() {
        guard running else { return }
        pullStart = meter.mark()
        pullRelease = nil
    }

    func pullEnded() {
        if running, pullStart != nil { pullRelease = meter.mark() }
    }

    /// Fermetures par glissé, faites par toi : un vrai geste ne se simule pas. Mesurées du doigt posé au lâcher (« doigt »),
    /// puis pendant le ressort qui emporte le lecteur en bas (« lâcher »), avec la pochette des réglages.
    @MainActor
    private func swipes(_ player: Player, index: Int, bleed: Bool, shape: String?) async -> [String] {
        off = []
        let defaults = UserDefaults.standard
        defaults.set(bleed, forKey: "fullBleedCover")
        if let shape { defaults.set(shape, forKey: BleedShape.key) } else { defaults.removeObject(forKey: BleedShape.key) }
        try? await Task.sleep(for: .seconds(2.5))
        var passages: [PerfMeter.Passage] = []
        var done = 0
        while done < 5 {
            if !player.showFullPlayer {
                player.showFullPlayer = true
                try? await Task.sleep(for: .seconds(1.5))
            }
            status = "À toi : glisse le lecteur vers le bas d'un seul geste (\(done + 1)/5)"
            pullStart = nil
            pullRelease = nil
            var waited = 0
            while player.showFullPlayer, waited < 300 {
                try? await Task.sleep(for: .milliseconds(100))
                waited += 1
            }
            guard !player.showFullPlayer else { break } // 30 s sans glissé : fin
            guard let start = pullStart, let release = pullRelease else { continue } // fermé autrement : redemandé
            // Ressort fini et fenêtre de mesure du lâcher passée.
            try? await Task.sleep(for: .seconds(0.6))
            passages.append(meter.passage(kind: "doigt", from: start, to: release))
            passages.append(meter.passage(kind: "lâcher", from: release))
            done += 1
        }
        return summary(index, "glissés vers le bas (toi), \(done)/5", passages)
    }

    @MainActor
    private func finish(_ player: Player, _ lines: [String], bleed: Bool, shape: String?) {
        meter.stop()
        off = []
        let defaults = UserDefaults.standard
        defaults.set(bleed, forKey: "fullBleedCover")
        if let shape { defaults.set(shape, forKey: BleedShape.key) } else { defaults.removeObject(forKey: BleedShape.key) }
        player.showFullPlayer = false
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
    private func context(_ player: Player, bleed: Bool, shape: String?) -> [String] {
        let info = Bundle.main.infoDictionary
        let version = "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
        var system = utsname()
        uname(&system)
        let machine = withUnsafeBytes(of: &system.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return [
            "Diagnostic de fluidité — Deezer Lite \(version)",
            "\(machine), iOS \(UIDevice.current.systemVersion), écran \(UIScreen.main.maximumFramesPerSecond) Hz, économie \(ProcessInfo.processInfo.isLowPowerModeEnabled ? "oui" : "non"), chaleur \(thermal()), mémoire \(PerfMeter.memory()) Mo",
            "réduire les animations \(UIAccessibility.isReduceMotionEnabled ? "oui" : "non"), réduire la transparence \(UIAccessibility.isReduceTransparencyEnabled ? "oui" : "non")",
            "pochette des réglages : \(bleed ? "pleine largeur \(shape ?? BleedShape.saved.rawValue)" : "normale"), recadrage auto \(UserDefaults.standard.bool(forKey: "autoCrop") ? "oui" : "non")",
            "titre en lecture : \(player.isPlaying ? "oui" : "non")\(player.isFlow ? " (Flow)" : "")",
            "écran enregistré : \(meter.screenState)",
            "",
            "Par essai : 12 passages (3 fois file ↑ ↓ puis paroles ↑ ↓, un par seconde). Écran : images vraiment affichées dans les",
            "0,35 s après l'appui (enregistrement à 60 images/s : un trou = au moins une image figée) ; « rendu » = perdue sans",
            "tour long du fil principal (iOS, puce graphique). Fil principal : horloge de l'écran sautée et tours > 8 ms, sur 0,6 s.",
            "Glissés : « doigt » = du doigt posé au lâcher (doigt immobile = écran inchangé, compté comme trou) ; « lâcher » = 0,35 s.",
        ]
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
        var order: [String] = []
        for p in ps where !order.contains(p.kind) { order.append(p.kind) }
        var kinds: [String] = []
        for kind in order {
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
    private func pct(_ d: Double) -> String { "\(Int((d * 100).rounded())) %" }
    private func f(_ d: Double) -> String { String(format: "%.2f", d) }
}

/// Mesures du diagnostic : écran enregistré (images reçues) et fil principal (horloge de l'écran, tours de la boucle, CPU).
final class PerfMeter: NSObject {
    struct Start {
        let t: Double
        let cpuMain: Double
        let cpuApp: Double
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
    }

    @objc private func tick(_ l: CADisplayLink) {
        period = l.targetTimestamp - l.timestamp
        ticks.append(l.timestamp)
    }

    /// Juste avant l'appui simulé.
    func mark() -> Start {
        Start(t: CACurrentMediaTime(), cpuMain: Self.threadCPU(), cpuApp: Self.processCPU())
    }

    /// Une seconde après l'appui : ce qu'il a coûté. `end` : fin de la mesure (lâcher d'un glissé) ; sinon 0,6 s pour le fil
    /// principal et 0,35 s pour l'écran.
    func passage(kind: String, from s: Start, to end: Start? = nil) -> Passage {
        let now = end?.t ?? CACurrentMediaTime()
        let span = max(now - s.t, 0.001)
        var p = Passage(kind: kind)
        p.cpuMain = ((end?.cpuMain ?? Self.threadCPU()) - s.cpuMain) / span
        p.cpuApp = ((end?.cpuApp ?? Self.processCPU()) - s.cpuApp) / span
        let mainEnd = end?.t ?? s.t + 0.6
        let screenEnd = end?.t ?? s.t + 0.35
        let long = turns.filter { $0.end > s.t && $0.start < mainEnd }
        p.longTurns = long.count
        p.worstTurn = long.map { $0.end - $0.start }.max() ?? 0
        p.tapTurn = long.first { $0.start <= s.t && $0.end >= s.t }.map { $0.end - $0.start } ?? 0
        let tk = ticks.filter { $0 >= s.t - 0.02 && $0 <= mainEnd }
        for (a, b) in zip(tk, tk.dropFirst()) where b - a > period * 1.5 {
            p.stalls += Int(((b - a) / period).rounded()) - 1
            p.worstStall = max(p.worstStall, b - a)
        }
        let all = lock.withLock { shots }
        guard let last = all.last else { return p }
        // Horodatage à l'horloge de l'app en principe ; sinon, l'heure d'arrivée.
        let usePts = abs(last.arrival - last.pts) < 0.5
        let times = all.map { usePts ? $0.pts : $0.arrival }.filter { $0 > s.t && $0 <= screenEnd }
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

    var body: some View {
        let lab = PerfLab.shared
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(tr("Le grand lecteur s'ouvre sur un titre en lecture, puis la file et les paroles s'ouvrent et se ferment toutes seules, avec un effet coupé à chaque essai (environ 3 minutes). Ne touche à rien, sauf à la fin : il te demande de fermer le lecteur toi-même, 5 fois, en le glissant vers le bas d'un seul geste. iOS demande d'abord l'autorisation d'enregistrer l'écran : elle sert seulement à compter les images affichées, rien n'est gardé."))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button {
                    copied = false
                    lab.start(player: player)
                } label: {
                    Text(lab.running ? lab.status : tr("Lancer le diagnostic")).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(lab.running)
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
