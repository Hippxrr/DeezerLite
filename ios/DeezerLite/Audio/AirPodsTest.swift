import AVFoundation
import MediaPlayer
import SwiftUI

/// TEMPORAIRE (test AirPods, à retirer après) : pourquoi le retrait d'un seul AirPod ne met pas en pause, alors que la tige
/// marche et qu'une autre app de musique installée de la même façon se met bien en pause.
/// - un journal de ce qu'iOS envoie à l'app (commandes, sorties, coupures), dans Réglages › Son ;
/// - essai A (éteint au départ, appliqué au lancement) : écran verrouillé et commandes par `MPNowPlayingSession`. Elle n'accepte
///   que des `AVPlayer` : un lecteur muet joue donc pendant la musique.
/// Pour l'enlever : annuler son commit (`git revert`), qui ne contient que ce test. À la main : supprimer ce fichier, la ligne de
/// LibraryView.swift, et dans NowPlaying.swift remettre `.shared()` et `.default()` à la place de `commands` et `infoCenter`.
@MainActor @Observable
final class AirPodsTest {
    static let shared = AirPodsTest()
    nonisolated static let sessionKey = "testAirPodsSession"

    /// Essai A choisi au lancement de l'app (l'interrupteur touché ensuite ne change rien avant le prochain).
    private static let sessionOn = UserDefaults.standard.bool(forKey: sessionKey)

    /// `nil` : essai éteint, l'app garde ses commandes et son écran verrouillé habituels.
    private(set) static var session: MPNowPlayingSession? = makeSession()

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

    /// Commande reçue d'iOS, par son nom.
    func received(_ event: MPRemoteCommandEvent, _ cc: MPRemoteCommandCenter) {
        let names: [(MPRemoteCommand, String)] = [(cc.playCommand, "lecture"), (cc.pauseCommand, "pause"), (cc.togglePlayPauseCommand, "lecture/pause"),
                                                  (cc.stopCommand, "stop"), (cc.nextTrackCommand, "suivant"), (cc.previousTrackCommand, "précédent")]
        log("Commande reçue : \(names.first { $0.0 === event.command }?.1 ?? "autre")")
    }

    // MARK: Lancement

    func start() {
        log("Lancement · iOS \(UIDevice.current.systemVersion) · essai A \(Self.session != nil ? "ALLUMÉ" : Self.sessionOn ? "EN ÉCHEC" : "éteint") · sortie : \(Self.outputs(AVAudioSession.sharedInstance().currentRoute))")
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

    // MARK: Essai A

    private static let silent = AVQueuePlayer()
    private static var looper: AVPlayerLooper?
    private static let sessionLog = SessionLog()
    /// Dernier état de lecture annoncé par l'app.
    @ObservationIgnored private var wanted = false

    private static func makeSession() -> MPNowPlayingSession? {
        guard sessionOn, let url = silenceFile() else { return nil }
        looper = AVPlayerLooper(player: silent, templateItem: AVPlayerItem(url: url))
        silent.allowsExternalPlayback = false
        let session = MPNowPlayingSession(players: [silent])
        session.automaticallyPublishesNowPlayingInfo = false // l'app écrit elle-même le titre et la position
        session.delegate = sessionLog
        // iOS a pu mettre en pause le lecteur muet sans rien envoyer d'autre à l'app : la musique le suit. 0,3 s d'attente : une
        // vraie commande, ou les écouteurs débranchés, passent d'abord.
        NotificationCenter.default.addObserver(forName: AVPlayer.rateDidChangeNotification, object: silent, queue: .main) { n in
            let reason = n.userInfo?[AVPlayer.rateDidChangeReasonKey] as? AVPlayer.RateDidChangeReason
            let rate = MainActor.assumeIsolated { silent.rate }
            AirPodsTest.note("Lecteur muet : vitesse \(rate) · raison \(reason?.rawValue ?? "?")")
            // `setRateFailed` : le lecteur muet n'a pas pu démarrer, ce n'est pas une pause d'iOS (la musique continue).
            guard rate == 0, reason != .audioSessionInterrupted, reason != .appBackgrounded, reason != .setRateFailed else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                MainActor.assumeIsolated {
                    guard shared.wanted, silent.rate == 0, Player.shared.status.playing else { return }
                    shared.log("→ lecteur muet arrêté par iOS : la musique est mise en pause")
                    Player.shared.pause()
                }
            }
        }
        return session
    }

    /// État annoncé à iOS : noté, et suivi par le lecteur muet (essai A).
    func playing(_ on: Bool) {
        guard on != wanted else { return }
        wanted = on
        log("Annoncé à iOS : \(on ? "lecture" : "pause")")
        guard let session = Self.session else { return }
        if on {
            Self.silent.play()
            session.becomeActiveIfPossible { ok in AirPodsTest.note("Session de lecture active : \(ok ? "oui" : "NON")") }
        } else {
            Self.silent.pause()
        }
    }

    /// Une minute de silence (WAV mono 16 bits, 8 kHz, environ 1 Mo), écrite une fois.
    private static func silenceFile() -> URL? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("silence-airpods.wav")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let rate: UInt32 = 8_000, size = rate * 2 * 60
        var d = Data()
        func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); put(36 + size)
        d.append(contentsOf: Array("WAVEfmt ".utf8)); put(UInt32(16)); put(UInt16(1)); put(UInt16(1))
        put(rate); put(rate * 2); put(UInt16(2)); put(UInt16(16))
        d.append(contentsOf: Array("data".utf8)); put(size)
        d.append(Data(count: Int(size)))
        return (try? d.write(to: url, options: .atomic)) != nil ? url : nil
    }
}

/// TEMPORAIRE (test AirPods) : iOS choisit ou lâche la session de lecture.
private final class SessionLog: NSObject, MPNowPlayingSessionDelegate {
    func nowPlayingSessionDidChangeActive(_ session: MPNowPlayingSession) {
        AirPodsTest.note("Session de lecture : \(session.isActive ? "active" : "plus active")")
    }

    func nowPlayingSessionDidChangeCanBecomeActive(_ session: MPNowPlayingSession) {
        AirPodsTest.note("Session de lecture : \(session.canBecomeActive ? "peut" : "ne peut pas") être active")
    }
}

/// TEMPORAIRE (test AirPods) : interrupteur et journal, en bas de Réglages › Son.
struct AirPodsTestView: View {
    @AppStorage(AirPodsTest.sessionKey) private var sessionOn = false

    var body: some View {
        let test = AirPodsTest.shared
        VStack(alignment: .leading, spacing: 14) {
            Text("Test AirPods (temporaire)").font(.headline)
            Toggle("Essai A : session de lecture d'Apple", isOn: $sessionOn).tint(Theme.accent)
            Text("Après un changement : ferme l'app (glisser vers le haut) puis relance-la.").font(.caption).foregroundStyle(.secondary)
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
