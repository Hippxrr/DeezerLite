import AVFoundation
import MediaPlayer
import SwiftUI

/// TEMPORAIRE (test AirPods, à retirer après) : pourquoi le retrait d'un seul AirPod ne met pas en pause, alors que la tige
/// marche et qu'une autre app de musique installée de la même façon se met bien en pause.
/// - un journal de ce qu'iOS envoie à l'app (commandes, sorties, coupures), dans Réglages › Son ;
/// - essai B : une petite mélodie lue par le lecteur d'Apple (`AVPlayer`), sans notre moteur. Si la pause arrive ici, c'est notre
///   façon de jouer le son qui est en cause ; sinon, c'est autre chose dans l'app ;
/// - essai C (éteint au départ, appliqué au lancement) : session audio sans le mode « audio long ».
/// Essai A (`MPNowPlayingSession` et lecteur muet) retiré : aucun effet.
/// Pour l'enlever : annuler ses commits (`git revert`), qui ne contiennent que ce test. À la main : supprimer ce fichier et les
/// lignes « TEMPORAIRE (test AirPods) » de NowPlaying.swift, AudioSession.swift et LibraryView.swift.
@MainActor @Observable
final class AirPodsTest {
    static let shared = AirPodsTest()
    nonisolated static let plainKey = "testAirPodsPlain"

    /// Essai C choisi au lancement de l'app (l'interrupteur touché ensuite ne change rien avant le prochain).
    nonisolated static let plain = UserDefaults.standard.bool(forKey: plainKey)

    // MARK: Journal

    private(set) var lines: [String] = []
    @ObservationIgnored private let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    func log(_ text: String) {
        lines.insert("\(clock.string(from: Date()))  \(text)", at: 0)
        if lines.count > 120 { lines.removeLast() }
    }

    func clear() { lines = [] }
    func copy() { UIPasteboard.general.string = lines.reversed().joined(separator: "\n") }

    /// Depuis n'importe quel fil.
    nonisolated static func note(_ text: String) {
        Task { @MainActor in shared.log(text) }
    }

    // MARK: Lancement

    func start() {
        // Restes de l'essai A.
        UserDefaults.standard.removeObject(forKey: "testAirPodsSession")
        try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent("silence-airpods.wav"))
        log("Lancement · iOS \(UIDevice.current.systemVersion) · essai C \(Self.plain ? "ALLUMÉ" : "éteint") · sortie : \(Self.outputs(AVAudioSession.sharedInstance().currentRoute))")
        let center = NotificationCenter.default
        center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { n in
            let reason = n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
            let before = (n.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription).map { AirPodsTest.outputs($0) } ?? "?"
            AirPodsTest.note("Sortie changée : raison \(reason) · avant \(before) · après \(AirPodsTest.outputs(AVAudioSession.sharedInstance().currentRoute))")
        }
        center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { n in
            let type = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let reason = n.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt
            AirPodsTest.note("Coupure : \(type == 1 ? "début" : "fin") · raison \(reason.map { "\($0)" } ?? "-")")
        }
        if #available(iOS 27.0, *) {
            center.addObserver(forName: AVAudioSession.didBecomeInactiveNotification, object: nil, queue: .main) { n in
                let context = n.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
                AirPodsTest.note("Session arrêtée : par \(context?.source == .system ? "iOS" : "l'app") · raison \(context?.interruptionContext.map { "\($0.reason.rawValue)" } ?? "-")")
            }
        }
    }

    /// Type des sorties seulement : le nom des AirPods contient souvent celui de leur propriétaire.
    nonisolated private static func outputs(_ route: AVAudioSessionRouteDescription) -> String {
        route.outputs.isEmpty ? "aucune" : route.outputs.map(\.portType.rawValue).joined(separator: ", ")
    }

    // MARK: Essai B

    /// Mélodie de l'essai B en cours (en lecture ou en pause) : elle tient l'écran verrouillé et reçoit les commandes.
    private(set) var toneOn = false
    @ObservationIgnored private var tone: AVPlayer?
    @ObservationIgnored private var toneObserver: NSObjectProtocol?
    @ObservationIgnored private var wanted = false

    func startTone() {
        guard let url = Self.toneFile() else { return log("Essai B : fichier de la mélodie impossible à créer") }
        if Player.shared.status.playing { Player.shared.pause() }
        let player = AVPlayer(url: url)
        player.allowsExternalPlayback = false
        toneObserver = NotificationCenter.default.addObserver(forName: AVPlayer.rateDidChangeNotification, object: player, queue: .main) { n in
            let reason = (n.userInfo?[AVPlayer.rateDidChangeReasonKey] as? AVPlayer.RateDidChangeReason)?.rawValue ?? "?"
            MainActor.assumeIsolated {
                let test = AirPodsTest.shared
                guard let rate = test.tone?.rate else { return }
                test.log("Essai B : vitesse \(rate) · raison \(reason.replacingOccurrences(of: "AVPlayerRateDidChangeReason", with: ""))")
                test.showTone()
            }
        }
        tone = player
        toneOn = true
        log("Essai B : mélodie lancée")
        player.play()
        showTone()
    }

    func stopTone() {
        guard toneOn else { return }
        toneOn = false
        if let toneObserver { NotificationCenter.default.removeObserver(toneObserver) }
        toneObserver = nil
        tone?.pause()
        tone = nil
        try? FileManager.default.removeItem(at: Self.toneURL)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil // réécrit par l'app à sa prochaine lecture
        log("Essai B : arrêté")
    }

    /// Écran verrouillé pendant l'essai B, rempli comme le ferait une app de musique ordinaire.
    private func showTone() {
        guard let tone else { return }
        let elapsed = tone.currentTime().seconds
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: "Essai B",
            MPMediaItemPropertyArtist: "Test AirPods",
            MPMediaItemPropertyPlaybackDuration: Double(Self.notes.count) * Self.noteLength * Double(Self.repeats),
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed.isFinite ? elapsed : 0,
            MPNowPlayingInfoPropertyPlaybackRate: Double(tone.rate),
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
    }

    /// Commande reçue d'iOS : notée. `true` : elle était pour la mélodie de l'essai B, l'app ne doit pas y répondre.
    func handled(_ event: MPRemoteCommandEvent) -> Bool {
        let cc = MPRemoteCommandCenter.shared()
        let names: [(MPRemoteCommand, String)] = [(cc.playCommand, "lecture"), (cc.pauseCommand, "pause"), (cc.togglePlayPauseCommand, "lecture/pause"),
                                                  (cc.nextTrackCommand, "suivant"), (cc.previousTrackCommand, "précédent")]
        let name = names.first { $0.0 === event.command }?.1 ?? "autre"
        log("Commande reçue : \(name)")
        guard toneOn, let tone else { return false }
        switch name {
        case "lecture": tone.play()
        case "pause": tone.pause()
        case "lecture/pause": if tone.rate == 0 { tone.play() } else { tone.pause() }
        default: break
        }
        return true
    }

    /// État de l'app, annoncé à iOS. `true` : l'essai B tient l'écran verrouillé, l'app n'y écrit pas. Un titre lancé dans l'app
    /// arrête l'essai.
    func keepsLockScreen(appPlaying on: Bool) -> Bool {
        if on { stopTone() }
        if on != wanted {
            wanted = on
            log("Annoncé à iOS : \(on ? "lecture" : "pause")")
        }
        return toneOn
    }

    private static let notes: [Double] = [261.63, 329.63, 392.00, 523.25, 392.00, 329.63, 293.66, 349.23, 440.00, 587.33, 440.00, 349.23]
    private static let noteLength = 0.5
    private static let repeats = 30
    private static let toneURL = FileManager.default.temporaryDirectory.appendingPathComponent("essai-airpods.wav")

    /// Trois minutes de mélodie douce (WAV mono 16 bits, 22 050 Hz, environ 8 Mo), effacées à la fin de l'essai.
    private static func toneFile() -> URL? {
        let rate = 22_050
        let perNote = Int(Double(rate) * noteLength)
        var samples: [Int16] = []
        for note in notes {
            for i in 0..<perNote {
                let t = Double(i) / Double(rate)
                // Attaque courte puis extinction jusqu'à zéro : aucun clic entre les notes.
                let volume = min(t / 0.02, 1) * (1 - Double(i) / Double(perNote))
                let wave: Double = sin(2 * Double.pi * note * t)
                samples.append(Int16(wave * volume * 6_000).littleEndian)
            }
        }
        let melody = samples.withUnsafeBytes { Data($0) }
        let size = UInt32(melody.count * repeats)
        var d = Data()
        func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); put(36 + size)
        d.append(contentsOf: Array("WAVEfmt ".utf8)); put(UInt32(16)); put(UInt16(1)); put(UInt16(1))
        put(UInt32(rate)); put(UInt32(rate * 2)); put(UInt16(2)); put(UInt16(16))
        d.append(contentsOf: Array("data".utf8)); put(size)
        for _ in 0..<repeats { d.append(melody) }
        return (try? d.write(to: toneURL, options: .atomic)) != nil ? toneURL : nil
    }
}

/// TEMPORAIRE (test AirPods) : les essais et le journal, en bas de Réglages › Son.
struct AirPodsTestView: View {
    @AppStorage(AirPodsTest.plainKey) private var plain = false

    var body: some View {
        let test = AirPodsTest.shared
        VStack(alignment: .leading, spacing: 14) {
            Text("Test AirPods (temporaire)").font(.headline)
            Button(test.toneOn ? "Essai B : arrêter la mélodie" : "Essai B : lancer la mélodie") {
                if test.toneOn { test.stopTone() } else { test.startTone() }
            }
            .buttonStyle(.borderless)
            Toggle("Essai C : sans le mode audio long", isOn: $plain).tint(Theme.accent)
            Text("Essai C : après un changement, ferme l'app (glisser vers le haut) puis relance-la.").font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Copier le journal") {
                    test.copy()
                    Player.shared.showToast("Journal copié")
                }
                Spacer()
                Button("Effacer", role: .destructive) { test.clear() }
            }
            .buttonStyle(.borderless)
            VStack(alignment: .leading, spacing: 6) {
                if test.lines.isEmpty { Text("Rien pour l'instant").foregroundStyle(.secondary) }
                ForEach(Array(test.lines.enumerated()), id: \.offset) { _, line in
                    Text(line).fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.caption2.monospaced())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}
