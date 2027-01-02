import SwiftUI

/// « Mon mois » (Bibliothèque) : le récap mensuel officiel de Deezer (My Deezer Month) — temps d'écoute, titres,
/// artistes et genres du mois, avec les flèches pour passer d'un mois à l'autre.
struct MonthView: View {
    @Environment(Player.self) private var player
    /// Change à chaque « tirer pour actualiser » de la Bibliothèque : le mois est redemandé.
    var refresh = 0
    @Environment(\.openRoute) private var openRoute
    /// Mois affiché ; `nil` : le dernier disponible.
    @State private var which: StatMonth?
    /// Change quand le mois déjà demandé l'est de nouveau (voir `show`).
    @State private var tries = 0
    /// Dernier appui sur la bulle du récap pris en compte (voir `MonthRecap.opened`).
    @State private var opened = 0
    @State private var stats: MonthStats?
    @State private var phase = Phase.loading
    /// Mois en cours de chargement (le mois affiché reste, un peu estompé).
    @State private var loading = false
    /// Profil des données affichées : un autre profil repart de son dernier mois.
    @State private var epoch = -1
    /// Dernier mois chargé (voir la tâche plus bas).
    @State private var loaded: (key: String, at: Date)?
    /// Artistes du mois après le cinquième affichés (« Voir plus »).
    @State private var moreArtists = false

    private enum Phase { case loading, empty, failed(String), ready }

    /// Nom du mois (1 à 12) dans la langue de l'app, avec sa majuscule.
    static func monthName(_ month: UInt32) -> String {
        let formatter = DateFormatter()
        formatter.locale = LanguageStore.shared.locale
        return formatter.standaloneMonthSymbols[Int(max(1, min(12, month))) - 1].capitalized(with: formatter.locale)
    }

    private static var periods: [String: String] { ["morning": tr("le matin"), "afternoon": tr("l'après-midi"), "evening": tr("le soir"), "night": tr("la nuit")] }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            switch phase {
            case .loading:
                ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
            case .empty:
                message(tr("Pas encore de récap : Deezer le prépare après au moins un quart d'heure d'écoute dans le mois."))
            case .failed(let text):
                message(text)
                Button(tr("Réessayer")) { Task { await load() } }.frame(maxWidth: .infinity)
                // Mois d'avant encore là : affiché avec ses flèches (avant, on restait bloqué sur le mois en erreur).
                if let stats { content(stats) }
            case .ready:
                if let stats {
                    content(stats)
                        .opacity(loading ? 0.5 : 1)
                        .overlay(alignment: .top) { if loading { ProgressView().padding(.top, 60) } }
                        .allowsHitTesting(!loading)
                }
            }
        }
        // Rechargé au changement de mois, de profil (chaque profil a ses statistiques) et à l'actualisation.
        .task(id: key) {
            // iOS relance la tâche à chaque retour sur la page (d'un artiste, d'un album) : déjà affiché, rien n'est redemandé
            // pendant une heure. Avant, le mois se grisait à chaque retour, ou laissait place à une erreur sans réseau.
            if let loaded, loaded.key == key, stats != nil, Date().timeIntervalSince(loaded.at) < 3600 {
                loading = false
                phase = .ready
                return
            }
            await load()
        }
    }

    private var key: String {
        "\(which?.year ?? 0)-\(which?.month ?? 0)-\(player.profileEpoch)-\(refresh)-\(MonthRecap.shared.opened)-\(tries)"
    }

    /// Flèches. Mois déjà demandé, mais pas chargé (réseau coupé) : redemandé. Avant, la même flèche ne faisait plus rien.
    private func show(_ month: StatMonth?) {
        if which == month { tries += 1 } else { which = month }
    }

    private func load() async {
        guard let core = player.core else { return }
        // Autre profil : ses données à lui, à partir de son dernier mois (celui affiché n'existe peut-être pas pour lui).
        if epoch != player.profileEpoch {
            if epoch != -1 {
                epoch = player.profileEpoch
                stats = nil
                if which != nil { which = nil; return } // la tâche repart avec le nouveau mois
            }
            epoch = player.profileEpoch
        }
        // Ouverte par la bulle : le dernier mois. Avant, la page restée sur un ancien mois le montrait encore.
        if opened != MonthRecap.shared.opened {
            opened = MonthRecap.shared.opened
            if which != nil { which = nil; return }
        }
        if stats == nil { phase = .loading } else if case .failed = phase { phase = .ready }
        loading = true
        let asked = key
        // Demande remplacée (deux appuis rapides sur les flèches) : l'indicateur reste, celle d'après l'enlève.
        defer { if !Task.isCancelled { loading = false } }
        do {
            let s = try await core.monthStats(year: which?.year ?? 0, month: which?.month ?? 0)
            // Réponse d'une demande remplacée (autre mois, autre profil) : ignorée.
            guard !Task.isCancelled else { return }
            stats = s
            loaded = (asked, Date())
            phase = s == nil ? .empty : .ready
            // Dernier récap affiché : sa bulle sous la photo de profil n'a plus lieu d'être.
            if which == nil, let s { MonthRecap.shared.seen(Int(s.year) * 100 + Int(s.month)) }
        } catch {
            guard !Task.isCancelled else { return }
            phase = .failed(player.describe(error))
        }
    }

    private func message(_ text: String) -> some View {
        Text(text).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            .frame(maxWidth: .infinity).padding(.top, 30)
    }

    @ViewBuilder
    private func content(_ s: MonthStats) -> some View {
        let at = s.months.firstIndex { $0.year == s.year && $0.month == s.month }
        let older = at.flatMap { s.months.indices.contains($0 + 1) ? s.months[$0 + 1] : nil }
        let newer = at.flatMap { $0 > 0 ? s.months[$0 - 1] : nil }

        HStack {
            Button { show(older) } label: { Image(systemName: "chevron.left").frame(width: 44, height: 44) }
                .disabled(older == nil)
                .opacity(older == nil ? 0 : 1)
                .accessibilityLabel(tr("Mois précédent"))
            Spacer()
            Text("\(Self.monthName(s.month)) \(String(s.year))")
                .font(.title3.weight(.semibold))
                .contentTransition(.opacity)
                .animation(.easeOut(duration: 0.2), value: s.month) // sans elle, le fondu ne se faisait pas
            Spacer()
            Button { show(newer) } label: { Image(systemName: "chevron.right").frame(width: 44, height: 44) }
                .disabled(newer == nil)
                .opacity(newer == nil ? 0 : 1)
                .accessibilityLabel(tr("Mois suivant"))
        }
        .buttonStyle(.pressable)
        .foregroundStyle(.primary)
        .sensoryFeedback(.selection, trigger: s.month)

        VStack(spacing: 0) {
            StatHero(Self.duration(s.minutes), tr("d'écoute"), note: listenNote(s))
            StatLine(tr("écoutes"), number(s.streams))
            StatLine(tr("titres différents"), number(s.tracks), note: s.discovered > 0 ? tr("dont %@ découverts", "\(s.discovered)") : nil)
            StatLine(tr("artistes"), number(s.artists))
        }

        if let p = s.period {
            Text(tr("Tu écoutes surtout %@.", Self.periods[p] ?? p)).font(.subheadline).foregroundStyle(.secondary)
        }

        if !s.topArtists.isEmpty {
            StatSection(tr("Tes artistes du mois")) {
                VStack(alignment: .leading, spacing: 14) {
                    artistRow(s.topArtists, from: 0, to: min(5, s.topArtists.count))
                    if s.topArtists.count > 5 {
                        // Sur une deuxième rangée : ajoutés au bout de la première, ils arriveraient hors de l'écran.
                        if moreArtists { artistRow(s.topArtists, from: 5, to: s.topArtists.count) }
                        Button(moreArtists ? tr("Voir moins") : tr("Voir plus")) {
                            withAnimation(.snappy(duration: 0.3)) { moreArtists.toggle() }
                        }
                        .font(.subheadline.weight(.semibold))
                    }
                }
            }
        }

        if let fan = s.fan {
            StatSection(tr("Ton rang de fan")) { fanCard(fan) }
        }

        if !s.newArtists.isEmpty {
            StatSection(tr("Tes découvertes du mois")) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(s.newArtists, id: \.id) { a in
                            artist(a.id, a.name, a.pictureUrl, title: a.name, note: "\(Self.day(a.date)) · \(Self.duration(a.minutes))")
                        }
                    }
                }
            }
        }

        if !s.topTracks.isEmpty {
            StatSection(tr("Tes titres du mois")) {
                VStack(spacing: 4) {
                    ForEach(Array(s.topTracks.enumerated()), id: \.element.id) { i, t in
                        Button {
                            if t.albumId != 0 { openRoute(.detail(kind: "album", id: t.albumId, title: t.title)) }
                        } label: {
                            HStack(spacing: 12) {
                                Text("\(i + 1)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary).frame(width: 22, alignment: .trailing)
                                CoverView(url: t.coverUrl, side: 48, radius: Theme.cover)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(t.title).font(.subheadline.weight(.medium)).lineLimit(1)
                                    Text(t.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer(minLength: 8)
                                Text(t.streams > 1 ? tr("%@ écoutes", "\(t.streams)") : tr("%@ écoute", "\(t.streams)")).font(.caption).foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.pressable)
                        .disabled(t.albumId == 0)
                    }
                }
            }
        }

        if !s.topGenres.isEmpty {
            let top = Double(max(1, s.topGenres.map(\.minutes).max() ?? 1))
            StatSection(tr("Tes genres")) {
                VStack(spacing: 14) {
                    ForEach(s.topGenres, id: \.name) { g in
                        VStack(spacing: 6) {
                            HStack {
                                Text(g.name).font(.subheadline.weight(.medium))
                                Spacer()
                                Text(Self.duration(g.minutes)).font(.caption).foregroundStyle(.secondary)
                            }
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color.primary.opacity(0.1))
                                    Capsule().fill(Theme.accent).frame(width: geo.size.width * Double(g.minutes) / top)
                                }
                            }
                            .frame(height: 4)
                        }
                    }
                }
            }
        }
    }

    private func artistRow(_ list: [StatArtist], from: Int, to: Int) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 14) {
                ForEach(from..<to, id: \.self) { i in
                    artist(list[i].id, list[i].name, list[i].pictureUrl, title: "\(i + 1). \(list[i].name)", note: Self.duration(list[i].minutes))
                }
            }
        }
    }

    private func artist(_ id: UInt64, _ name: String, _ picture: String?, title: String, note: String) -> some View {
        Button { openRoute(.detail(kind: "artist", id: id, title: name)) } label: {
            VStack(spacing: 6) {
                CoverView(url: picture, side: 96, round: true)
                Text(title).font(.subheadline.weight(.medium)).lineLimit(1)
                Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(width: 104)
        }
        .buttonStyle(.pressable)
    }

    private func fanCard(_ fan: StatFan) -> some View {
        Button { openRoute(.detail(kind: "artist", id: fan.id, title: fan.name)) } label: {
            HStack(spacing: 14) {
                CoverView(url: fan.pictureUrl, side: 56, round: true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(fan.name).fontWeight(.medium).lineLimit(1)
                    Text(tr("N° %@ sur %@ fans", number(fan.rank), number(fan.fans))).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
    }

    /// « 2026-10-01 » → « 1 oct. », dans la langue de l'app.
    private static func day(_ iso: String) -> String {
        let parts = iso.split(separator: "-").compactMap { Int($0) }
        let calendar = Calendar(identifier: .gregorian)
        guard parts.count == 3, let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) else { return iso }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = LanguageStore.shared.locale
        formatter.setLocalizedDateFormatFromTemplate("dMMM")
        return formatter.string(from: date)
    }

    private func listenNote(_ s: MonthStats) -> String? {
        var parts: [String] = []
        if let prev = s.previousMinutes, prev > 0 {
            let diff = Int((Double(s.minutes) - Double(prev)) / Double(prev) * 100)
            parts.append(tr("%@ sur un mois", (diff >= 0 ? "+" : "−") + percent(abs(diff))))
        }
        if s.averageMinutes > 0 { parts.append(tr("Moyenne Deezer : %@", Self.duration(s.averageMinutes))) }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    /// 3 660 min → « 61 h » ; moins d'une heure → « 42 min ».
    static func duration(_ minutes: UInt32) -> String {
        minutes >= 60 ? "\(number(Int((Double(minutes) / 60).rounded()))) h" : "\(minutes) min"
    }
}

/// Temps d'écoute, seul grand chiffre des stats ; les autres suivent en lignes (voir `StatLine`). Avant, tous en gras à la couleur
/// du thème, chacun dans sa carte : aucun ne ressortait.
struct StatHero: View {
    let value: String
    let label: String
    let note: String?

    init(_ value: String, _ label: String, note: String? = nil) {
        self.value = value
        self.label = label
        self.note = note
    }

    var body: some View {
        HStack(spacing: 14) {
            Text(value).font(.system(size: 46, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.6).layoutPriority(1)
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.subheadline)
                if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 0)
        }
        .padding(.bottom, 14)
    }
}

/// Chiffre des stats : son intitulé (et une précision dessous), la valeur à droite. Sans valeur : l'intitulé seul.
struct StatLine: View {
    let label: String
    let value: String
    let note: String?

    init(_ label: String, _ value: String, note: String? = nil) {
        self.label = label
        self.value = value
        self.note = note
    }

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    // Majuscule au début seulement (« L'après-midi », pas « L'Après-Midi »).
                    Text(label.prefix(1).uppercased() + label.dropFirst())
                    if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 0)
                Text(value.prefix(1).uppercased() + value.dropFirst()).fontWeight(.semibold).multilineTextAlignment(.trailing)
            }
            .font(.subheadline)
            .padding(.vertical, 11)
        }
    }
}

/// Partie des stats : son titre, puis son contenu.
struct StatSection<Content: View>: View {
    let title: String
    let content: Content

    init(_ title: String, @ViewBuilder _ content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title3.weight(.semibold))
            content
        }
    }
}

/// Nombre écrit dans la langue de l'app (séparateur des milliers), pas celle de l'iPhone.
func number<T: BinaryInteger>(_ n: T) -> String {
    Int(n).formatted(.number.locale(LanguageStore.shared.locale))
}

/// 45 → « 45 % » (« 45% » en anglais).
func percent(_ n: Int) -> String {
    n.formatted(.percent.locale(LanguageStore.shared.locale))
}

/// « 12,3 Mo » (« 12.3 MB » en anglais). Avant, dans la langue qu'iOS donnait à l'app, pas celle choisie dedans.
func fileSize<T: BinaryInteger>(_ bytes: T, style: ByteCountFormatStyle.Style = .file) -> String {
    Int64(bytes).formatted(.byteCount(style: style).locale(LanguageStore.shared.locale))
}
