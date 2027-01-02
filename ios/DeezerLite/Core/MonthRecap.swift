import SwiftUI

/// Nouveau récap du mois de Deezer (My Deezer Month) : une bulle sous la photo de profil, jusqu'à ce qu'on l'ouvre.
/// Deezer le publie au début du mois, sans jour fixe : une petite requête par jour au plus, du 1er au 10, tant qu'il n'est
/// pas arrivé (au-delà : pas de récap ce mois-ci, moins d'un quart d'heure d'écoute). Ensuite rien jusqu'au mois suivant.
/// Réglage coupé : aucune demande. Chaque profil a son récap, donc sa bulle.
@MainActor
@Observable
final class MonthRecap {
    static let shared = MonthRecap()
    nonisolated static let autoKey = "monthRecapAuto"
    /// Mois du récap prêt et pas encore ouvert, écrit 202611 pour novembre 2026.
    private(set) var ready: Int?
    /// Change à chaque appui sur la bulle : la page Stats, restée sur un autre mois, revient au dernier (voir `MonthView`).
    private(set) var opened = 0
    @ObservationIgnored private var asking = false

    /// « Ton mois de décembre », dans la langue de l'app.
    static func title(_ code: Int) -> String {
        let month = max(1, min(12, code % 100))
        let formatter = DateFormatter()
        formatter.locale = LanguageStore.shared.locale
        let name = formatter.standaloneMonthSymbols[month - 1]
        return [4, 8, 10].contains(month) ? tr("Ton mois d'%@", name) : tr("Ton mois de %@", name) // avril, août, octobre
    }

    /// App à l'écran, profil chargé : la bulle d'un récap déjà trouvé, sinon la question à Deezer si c'est le moment.
    func refresh(_ player: Player) async {
        let defaults = UserDefaults.standard
        let calendar = Calendar(identifier: .gregorian) // année 2026 même avec un calendrier bouddhiste ou japonais
        let now = calendar.dateComponents([.year, .month, .day], from: Date())
        guard defaults.object(forKey: Self.autoKey) as? Bool ?? true,
              let year = now.year, let month = now.month, let day = now.day else { return }
        // Le récap attendu : celui du mois dernier.
        let expected = month == 1 ? (year - 1) * 100 + 12 : year * 100 + month - 1
        let seenKey = ProfileData.key("recapSeen"), readyKey = ProfileData.key("recapReady"), askedKey = ProfileData.key("recapAsked")
        guard defaults.integer(forKey: seenKey) < expected else { ready = nil; return }
        let found = defaults.integer(forKey: readyKey)
        guard found < expected else { ready = found; return }
        ready = nil
        let today = year * 10_000 + month * 100 + day
        guard day <= 10, defaults.integer(forKey: askedKey) != today, !asking, let core = player.core else { return }
        let profile = player.currentProfile?.id
        asking = true
        defer { asking = false }
        let latest: StatMonth?
        do { latest = try await core.latestMonthRecap() } catch { return } // hors ligne : redemandé au prochain retour
        defaults.set(today, forKey: askedKey)
        guard let latest, Int(latest.year) * 100 + Int(latest.month) >= expected else { return }
        defaults.set(expected, forKey: readyKey)
        // Autre profil ouvert pendant la question : la bulle est celle de l'ancien, gardée pour lui.
        // Récap ouvert entre-temps dans la page Stats : plus de bulle.
        if player.currentProfile?.id == profile, defaults.integer(forKey: seenKey) < expected { ready = expected }
    }

    /// Récap ouvert (bulle touchée, ou page Stats sur le dernier mois) : la bulle ne revient qu'au mois suivant.
    func seen(_ code: Int) {
        let key = ProfileData.key("recapSeen")
        if code > UserDefaults.standard.integer(forKey: key) { UserDefaults.standard.set(code, forKey: key) }
        if let ready, code >= ready { self.ready = nil }
    }

    /// Appui sur la bulle : la page Stats sur ce mois, dans l'onglet affiché. Avant, dans la Bibliothèque : l'onglet et la page
    /// changeaient au même instant, la page se perdait et on restait sur la Bibliothèque.
    func open(_ player: Player) {
        if let ready { seen(ready) }
        opened += 1
        UserDefaults.standard.set("month", forKey: "statsPeriod")
        player.requestedSection = .stats
    }
}

/// Bulle du nouveau récap, sous la photo de profil et accrochée à elle par une flèche : un appui ouvre la page Stats. Avant,
/// une simple pilule, qui paraissait détachée de la photo.
struct RecapBubble: View {
    @Environment(Player.self) private var player
    @AppStorage(MonthRecap.autoKey) private var on = true

    var body: some View {
        let month = on ? MonthRecap.shared.ready : nil
        ZStack {
            if let month {
                Button { MonthRecap.shared.open(player) } label: {
                    // Une ligne. Avant, un graphique dans un rond de couleur et deux lignes de texte.
                    HStack(spacing: 9) {
                        Image(systemName: "calendar").font(.system(size: 17, weight: .medium)).foregroundStyle(Theme.accentText)
                        Text(MonthRecap.title(month)).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 11)
                    .padding(.top, ArrowBubble.arrow)
                    .surface(ArrowBubble(), material: true)
                    .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
                }
                .buttonStyle(.pressable)
                .padding(.top, 1) // la pointe touche presque la photo
                .transition(.scale(scale: 0.4, anchor: .topTrailing).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: month)
    }
}

/// Rectangle arrondi avec une flèche en haut, sous le milieu de la photo de profil (22 pt du bord, voir `ProfileButton`).
private struct ArrowBubble: Shape {
    static let arrow: CGFloat = 8

    func path(in rect: CGRect) -> Path {
        let box = CGRect(x: rect.minX, y: rect.minY + Self.arrow, width: rect.width, height: rect.height - Self.arrow)
        let x = rect.maxX - 22
        var tip = Path()
        tip.move(to: CGPoint(x: x - 11, y: box.minY + 3)) // un peu dans la bulle : aucun creux au raccord
        tip.addLine(to: CGPoint(x: x - 2, y: rect.minY + 2))
        tip.addQuadCurve(to: CGPoint(x: x + 2, y: rect.minY + 2), control: CGPoint(x: x, y: rect.minY))
        tip.addLine(to: CGPoint(x: x + 11, y: box.minY + 3))
        tip.closeSubpath()
        return Path(roundedRect: box, cornerRadius: Theme.radius, style: .continuous).union(tip)
    }
}
