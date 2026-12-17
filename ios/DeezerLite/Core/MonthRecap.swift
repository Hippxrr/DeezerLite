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

    /// Nom du mois, dans la langue de l'app.
    static func name(_ code: Int) -> String { MonthView.monthName(UInt32(code % 100)) }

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

    /// Appui sur la bulle : la page Stats sur ce mois.
    func open(_ player: Player) {
        if let ready { seen(ready) }
        opened += 1
        UserDefaults.standard.set("month", forKey: "statsPeriod")
        player.openLibrarySection = .stats
    }
}

/// Bulle du nouveau récap, sous la photo de profil et accrochée à elle par une flèche : un appui ouvre la page Stats. Avant,
/// une simple pilule, qui paraissait détachée de la photo.
struct RecapBubble: View {
    @Environment(Player.self) private var player
    @AppStorage(MonthRecap.autoKey) private var on = true
    /// L'icône rebondit à chaque fois que la bulle arrive à l'écran.
    @State private var hops = 0

    var body: some View {
        let month = on ? MonthRecap.shared.ready : nil
        ZStack {
            if let month {
                Button { MonthRecap.shared.open(player) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "chart.bar.fill")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(Theme.onAccent)
                            .symbolEffect(.bounce, value: hops)
                            .frame(width: 34, height: 34)
                            .background(Theme.accent.gradient, in: Circle())
                        VStack(alignment: .leading, spacing: 1) {
                            Text(tr("%@, c'est bouclé !", MonthRecap.name(month))).font(.subheadline.weight(.bold))
                            Text(tr("Viens voir ce que tu as le plus écouté")).font(.caption).foregroundStyle(.secondary)
                        }
                        .lineLimit(1)
                    }
                    .padding(.leading, 10)
                    .padding(.trailing, 16)
                    .padding(.vertical, 9)
                    .padding(.top, ArrowBubble.arrow)
                    .surface(ArrowBubble(), material: true)
                    .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
                }
                .buttonStyle(.pressable)
                .padding(.top, 1) // la pointe touche presque la photo
                .onAppear { hops += 1 }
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
        return Path(roundedRect: box, cornerRadius: 18, style: .continuous).union(tip)
    }
}
