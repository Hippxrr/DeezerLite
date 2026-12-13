import SwiftUI
import UIKit

/// Nouvelle version de l'app sur GitHub. Installée hors App Store : rien d'autre ne prévient. Une seule petite requête, sans
/// compte ni cookie : GitHub ne voit que l'adresse IP, comme tout site. Réglage coupé : aucune demande automatique.
/// Comparée à la dernière release publiée (pas aux builds de main) : seule une release est annoncée.
@MainActor
@Observable
final class UpdateCheck {
    static let shared = UpdateCheck()
    nonisolated static let autoKey = "updateCheckAuto"
    /// Page de la dernière version, ouverte pour l'installer.
    static let page = URL(string: "https://github.com/Hippxrr/DeezerLite/releases/latest")!
    private static let api = URL(string: "https://api.github.com/repos/Hippxrr/DeezerLite/releases/latest")!
    /// Heure de la dernière demande automatique, et dernière version annoncée (une seule fois chacune).
    private static let lastKey = "updateCheckAt"
    private static let toldKey = "updateToldFor"
    /// Session éphémère : ni cookie ni cache gardés sur le téléphone.
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        return URLSession(configuration: config)
    }()

    /// Version installée (« 2.6.9 »).
    static var current: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "" }

    enum State: Equatable { case idle, checking, upToDate, newer(String), failed }
    private(set) var state = State.idle
    /// Version plus récente trouvée, s'il y en a une.
    var newer: String? {
        if case .newer(let version) = state { return version }
        return nil
    }
    /// Nouveautés de la dernière release (son texte sur GitHub).
    private(set) var notes = ""
    /// Version annoncée par la fenêtre du milieu de l'écran (vérification automatique), jusqu'à sa fermeture.
    var announced: String?
    /// Heure de la dernière réponse : un nouvel appui juste après la redonne sans redemander. GitHub refuse au-delà de 60
    /// demandes par heure.
    @ObservationIgnored private var answeredAt: Date?

    /// App ouverte à l'écran : une fois par jour au plus, si le réglage est allumé. Une version nouvelle s'annonce une seule fois.
    func daily() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: Self.autoKey) as? Bool ?? true, state != .checking,
              UIApplication.shared.applicationState != .background, // lancée par CarPlay ou l'audio : pas maintenant
              Date().timeIntervalSince1970 - defaults.double(forKey: Self.lastKey) >= 86_400 else { return }
        Task {
            let found = await check()
            // Recherche à la main déjà en cours : elle répond seule, le prochain retour dans l'app redemandera.
            guard found != .checking else { return }
            // Échec (hors ligne…) : nouvel essai dans une heure plutôt que le lendemain.
            defaults.set(Date().timeIntervalSince1970 - (found == .failed ? 82_800 : 0), forKey: Self.lastKey)
            guard case .newer(let version) = found, defaults.string(forKey: Self.toldKey) != version else { return }
            defaults.set(version, forKey: Self.toldKey)
            announced = version
        }
    }

    /// « Rechercher les mises à jour » : redemandé au plus une fois par minute (10 s après un échec, le temps de retrouver
    /// le réseau).
    @discardableResult
    func check() async -> State {
        if state == .checking { return state }
        if let at = answeredAt, Date().timeIntervalSince(at) < (state == .failed ? 10 : 60) { return state }
        state = .checking
        let (found, text) = await Self.fetch()
        if case .newer = found { notes = text }
        state = found
        answeredAt = Date()
        return state
    }

    private static func fetch() async -> (State, String) {
        var request = URLRequest(url: api)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        guard let answer = try? await session.data(for: request),
              (answer.1 as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: answer.0) as? [String: Any],
              let tag = json["tag_name"] as? String else { return (.failed, "") }
        let latest = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        let text = (json["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return (isNewer(latest, than: current) ? .newer(latest) : .upToDate, text)
    }

    /// Comparé nombre par nombre : « 2.10.0 » vient après « 2.9.1 ». Une version compilée plus récente que la dernière
    /// publiée est à jour.
    nonisolated static func isNewer(_ latest: String, than current: String) -> Bool {
        latest.compare(current, options: .numeric) == .orderedDescending
    }
}

/// Vérification automatique (lancement, retour dans l'app), et sa fenêtre au milieu de l'écran quand une version sort :
/// version installée → nouvelle, ses nouveautés, et le lien vers la release.
struct UpdateNotice: ViewModifier {
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL

    func body(content: Content) -> some View {
        let check = UpdateCheck.shared
        content
            .onChange(of: phase) { _, now in if now == .active { check.daily() } }
            .task { check.daily() } // au lancement, l'app peut déjà être active
            .overlay {
                if let version = check.announced {
                    ZStack {
                        Color.black.opacity(0.5).ignoresSafeArea().onTapGesture { check.announced = nil }
                        card(version, notes: check.notes)
                    }
                    .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.2), value: check.announced)
    }

    private func card(_ version: String, notes: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        return VStack(spacing: 16) {
            Image(systemName: "arrow.down.app.fill").font(.system(size: 40)).foregroundStyle(Theme.accent)
            Text(tr("Nouvelle version")).font(.title3.bold())
            HStack(spacing: 10) {
                Text(UpdateCheck.current).foregroundStyle(.secondary)
                Image(systemName: "arrow.right").foregroundStyle(Theme.accent)
                Text(version)
            }
            .font(.headline.monospacedDigit())
            if !notes.isEmpty {
                // Court : à sa taille ; long : il défile dans son cadre.
                let text = Text(verbatim: notes).font(.footnote).frame(maxWidth: .infinity, alignment: .leading).padding(12)
                ViewThatFits(in: .vertical) {
                    text
                    ScrollView { text }
                }
                .frame(maxHeight: 260)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.accent.opacity(0.35)))
            }
            Button {
                UpdateCheck.shared.announced = nil
                openURL(UpdateCheck.page)
            } label: {
                Label(tr("Voir la release"), systemImage: "arrow.up.right")
                    .font(.headline)
                    .foregroundStyle(Theme.onAccent)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(Theme.accent, in: Capsule())
            }
            .buttonStyle(.pressable)
            Button(tr("Plus tard")) { UpdateCheck.shared.announced = nil }
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding(22)
        // Fond plein (lisible par-dessus n'importe quelle page), teinté en haut de la couleur du thème, comme les fenêtres de l'app.
        .background {
            ZStack {
                Theme.background
                LinearGradient(colors: [Theme.accent.opacity(0.3), .clear], startPoint: .top, endPoint: .center)
            }
            .clipShape(shape)
        }
        .overlay(shape.strokeBorder(Theme.accent.opacity(0.4)))
        .frame(maxWidth: 360)
        .padding(24)
    }
}
