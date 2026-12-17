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
    /// Page de la dernière version.
    static let page = URL(string: "https://github.com/Hippxrr/DeezerLite/releases/latest")!
    private static let api = URL(string: "https://api.github.com/repos/Hippxrr/DeezerLite/releases/latest")!
    /// Dernière version dont la fenêtre a été fermée, et quand la rappeler. Avant, les 5 jours d'attente bloquaient la vérification elle-même :
    /// une version sortie entre-temps n'était pas annoncée.
    private static let toldKey = "updateTold", remindKey = "updateRemindAt"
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
    /// Son IPA, téléchargée par Safari ; sa page si la release n'en a pas.
    private(set) var download: URL = UpdateCheck.page
    /// Version annoncée par la fenêtre du milieu de l'écran (vérification automatique), jusqu'à sa fermeture : les
    /// 5 jours partent de là. App quittée sans y répondre (fenêtre cachée sous le grand lecteur…) : elle revient au lancement.
    var announced: String? {
        didSet {
            guard announced == nil, let version = oldValue else { return }
            UserDefaults.standard.set(version, forKey: Self.toldKey)
            UserDefaults.standard.set(Date().timeIntervalSince1970 + 5 * 86_400, forKey: Self.remindKey)
        }
    }
    /// Heure de la dernière réponse : un nouvel appui juste après la redonne sans redemander. GitHub refuse au-delà de 60
    /// demandes par heure.
    @ObservationIgnored private var answeredAt: Date?
    /// Prochaine demande automatique. Pas enregistrée : chaque lancement vérifie.
    @ObservationIgnored private var nextCheck = Date.distantPast

    /// App ouverte à l'écran, si le réglage est allumé : à chaque lancement, puis au retour dans l'app toutes les 6 h au plus.
    /// Fenêtre fermée sans installer : rappel 5 jours après, à chaque fois ; une version plus récente est annoncée tout de suite.
    func automatic() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: Self.autoKey) as? Bool ?? true, state != .checking,
              UIApplication.shared.applicationState != .background, // lancée par CarPlay ou l'audio : pas maintenant
              Date() >= nextCheck else { return }
        Task {
            let found = await check()
            // Recherche à la main déjà en cours : elle répond seule, le prochain retour dans l'app redemandera.
            guard found != .checking else { return }
            let now = Date()
            nextCheck = now.addingTimeInterval(found == .failed ? 600 : 6 * 3_600) // hors ligne… : nouvel essai après 10 minutes
            guard case .newer(let version) = found, defaults.string(forKey: Self.toldKey) != version
                    || now.timeIntervalSince1970 >= defaults.double(forKey: Self.remindKey) else { return }
            announced = version
        }
    }

    /// « Rechercher les mises à jour » : redemandé au plus une fois par minute (10 s après un échec, le temps de retrouver
    /// le réseau).
    @discardableResult
    func check() async -> State {
        if state == .checking { return state }
        if let at = answeredAt, Date().timeIntervalSince(at) < (state == .failed ? 10 : 60) { return state }
        let before = state
        state = .checking
        let (found, text, ipa) = await Self.fetch()
        if case .newer = found {
            notes = text
            download = ipa ?? Self.page
        }
        // Sans réponse : une version déjà trouvée reste affichée dans les Réglages.
        if found == .failed, case .newer = before { state = before } else { state = found }
        answeredAt = Date()
        return state
    }

    private static func fetch() async -> (State, String, URL?) {
        var request = URLRequest(url: api)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        guard let answer = try? await session.data(for: request),
              (answer.1 as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: answer.0) as? [String: Any],
              let tag = json["tag_name"] as? String else { return (.failed, "", nil) }
        let latest = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        let text = (json["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let files = (json["assets"] as? [[String: Any]] ?? []).compactMap { $0["browser_download_url"] as? String }
        let ipa = files.first { $0.hasPrefix("https://github.com/Hippxrr/DeezerLite/") && $0.hasSuffix(".ipa") }.flatMap { URL(string: $0) }
        return (isNewer(latest, than: current) ? .newer(latest) : .upToDate, text, ipa)
    }

    /// Comparé nombre par nombre : « 2.10.0 » vient après « 2.9.1 ». Une version compilée plus récente que la dernière
    /// publiée est à jour.
    nonisolated static func isNewer(_ latest: String, than current: String) -> Bool {
        latest.compare(current, options: .numeric) == .orderedDescending
    }

    struct NoteLine {
        var text: String
        var bullet = false
        var title = false
    }

    /// Le texte de la release, ligne par ligne : « - » devient une puce, sa suite en retrait la rejoint (coupée à la largeur
    /// d'un ordinateur), et une ligne soulignée de tirets est un titre.
    nonisolated static func lines(_ notes: String) -> [NoteLine] {
        var out: [NoteLine] = []
        for raw in notes.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.allSatisfy({ $0 == "-" }) {
                if !out.isEmpty { out[out.count - 1].title = true }
            } else if line.hasPrefix("- ") {
                out.append(NoteLine(text: String(line.dropFirst(2)), bullet: true))
            } else if raw.hasPrefix(" "), out.last?.bullet == true {
                out[out.count - 1].text += " " + line
            } else {
                out.append(NoteLine(text: line))
            }
        }
        return out
    }
}

/// Vérification automatique (lancement, retour dans l'app), et sa fenêtre au milieu de l'écran quand une version sort :
/// version installée → nouvelle, ses nouveautés (à faire défiler), et le téléchargement de son IPA.
struct UpdateNotice: ViewModifier {
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL

    func body(content: Content) -> some View {
        let check = UpdateCheck.shared
        content
            .onChange(of: phase) { _, now in if now == .active { check.automatic() } }
            .task { check.automatic() } // au lancement, l'app peut déjà être active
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
        let shape = RoundedRectangle(cornerRadius: 28, style: .continuous)
        let box = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return VStack(spacing: 16) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 30))
                .foregroundStyle(Theme.onAccent)
                .frame(width: 60, height: 60)
                .background(Theme.accent.gradient, in: Circle())
            Text(tr("Mise à jour disponible")).font(.title3.bold())
            HStack(spacing: 8) {
                Text(UpdateCheck.current)
                Image(systemName: "arrow.right")
                Text(version)
            }
            .font(.footnote.weight(.bold).monospacedDigit())
            .foregroundStyle(Theme.accent)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Theme.accent.opacity(0.18), in: Capsule())
            if !notes.isEmpty {
                Text(tr("Voici ce qui a changé :")).font(.subheadline).foregroundStyle(.secondary)
                // Court : à sa taille ; long : il défile dans la place qui reste. Hauteur bornée sur la fenêtre, pas ici : une
                // hauteur maximale étirerait le cadre, avec du vide autour d'un texte court.
                let text = notesText(version, notes)
                ViewThatFits(in: .vertical) {
                    text
                    ScrollView { text }
                }
                .background(Theme.card, in: box)
                .clipShape(box)
            }
            Button {
                UpdateCheck.shared.announced = nil
                openURL(UpdateCheck.shared.download)
            } label: {
                Text(tr("Mettre à jour"))
                    .font(.headline)
                    .foregroundStyle(Theme.onAccent)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 15)
                    .background(Theme.accent, in: box)
            }
            .buttonStyle(.pressable)
            Button { UpdateCheck.shared.announced = nil } label: {
                Text(tr("Plus tard"))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(22)
        .background(Color(uiColor: .secondarySystemBackground), in: shape) // plein : lisible par-dessus n'importe quelle page
        .overlay(shape.strokeBorder(Theme.accent.opacity(0.3)))
        .frame(maxWidth: 350, maxHeight: 620)
        .padding(24)
    }

    private func notesText(_ version: String, _ notes: String) -> some View {
        let lines = UpdateCheck.lines(notes)
        return VStack(alignment: .leading, spacing: 8) {
            Text(version).fontWeight(.bold).foregroundStyle(Theme.accent)
            ForEach(lines.indices, id: \.self) { i in
                let line = lines[i]
                if line.bullet {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: "•").foregroundStyle(Theme.accent)
                        Text(verbatim: line.text)
                    }
                } else {
                    Text(verbatim: line.text).fontWeight(.bold).foregroundStyle(line.title ? Theme.accent : Color.primary)
                }
            }
        }
        .font(.footnote)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
    }
}
