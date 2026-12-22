import SwiftUI

/// Stats de la Bibliothèque : le récap du mois, celui de l'année ou tout depuis le début, au choix (le dernier choix est gardé).
struct StatsView: View {
    var refresh = 0
    @AppStorage("statsPeriod") private var period = "month"

    var body: some View {
        Picker(tr("Période"), selection: $period) {
            Text(tr("Mois")).tag("month")
            Text(tr("Année")).tag("year")
            Text(tr("Tout")).tag("all")
        }
        .pickerStyle(.segmented)
        switch period {
        case "year": YearView(refresh: refresh)
        case "all": HistoryView(refresh: refresh)
        default: MonthView(refresh: refresh)
        }
    }
}

/// « Mon année » : le récap annuel officiel de Deezer (My Deezer Year) de l'année en cours. Deezer le donne déjà
/// rédigé, dans la langue de l'app : chiffres, habitudes, top artistes, titres et albums, moments forts et genres.
/// Les années précédentes ne sont plus servies par Deezer.
struct YearView: View {
    @Environment(Player.self) private var player
    /// Change à chaque « tirer pour actualiser » de la Bibliothèque : le récap est redemandé.
    var refresh = 0
    @State private var stats: YearStats?
    @State private var phase = Phase.loading
    /// Profil des données affichées : un autre profil ne voit pas le récap du précédent pendant le chargement.
    @State private var epoch = -1
    /// Dernier récap chargé (voir la tâche plus bas).
    @State private var loaded: (key: String, at: Date)?
    /// Classement affiché : artistes, titres ou albums.
    @State private var ranking = 0

    private enum Phase { case loading, empty, failed(String), ready }

    var body: some View {
        let lang = LanguageStore.shared.current.rawValue
        VStack(alignment: .leading, spacing: 22) {
            switch phase {
            case .loading:
                ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
            case .empty:
                message(tr("Pas encore de récap de l'année : Deezer le publie en fin d'année."))
            case .failed(let text):
                message(text)
                Button(tr("Réessayer")) { Task { await load(lang) } }.frame(maxWidth: .infinity)
            case .ready:
                if let stats { content(stats) }
            }
        }
        // Rechargé au changement de profil (chaque profil a son récap), de langue (textes de Deezer) et à l'actualisation.
        .task(id: "\(player.profileEpoch)-\(lang)-\(refresh)") {
            // Retour sur la page (d'un artiste, d'un album) : déjà affiché, rien n'est redemandé pendant une heure.
            let key = "\(player.profileEpoch)-\(lang)-\(refresh)"
            if let loaded, loaded.key == key, stats != nil, Date().timeIntervalSince(loaded.at) < 3600 {
                phase = .ready
                return
            }
            await load(lang)
        }
    }

    private func load(_ lang: String) async {
        guard let core = player.core else { return }
        if epoch != player.profileEpoch {
            epoch = player.profileEpoch
            stats = nil
        }
        if stats == nil { phase = .loading }
        do {
            let s = try await core.yearStats(lang: lang)
            guard !Task.isCancelled else { return }
            stats = s
            loaded = ("\(player.profileEpoch)-\(lang)-\(refresh)", Date())
            phase = s == nil ? .empty : .ready
        } catch {
            guard !Task.isCancelled else { return }
            // Récap d'avant encore là (actualisation ratée) : il reste affiché.
            if stats == nil { phase = .failed(player.describe(error)) }
        }
    }

    private func message(_ text: String) -> some View {
        Text(text).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            .frame(maxWidth: .infinity).padding(.top, 30)
    }

    /// Dans l'ordre : le temps d'écoute en grand (heures et minutes, écart avec l'an dernier, classement), les chiffres,
    /// l'artiste n°1, les classements (un à la fois), le rythme (habitudes et calendrier), les moments forts et les genres.
    /// Avant : tout à la suite, minutes seulement, trois longues listes, on s'y retrouvait mal.
    @ViewBuilder
    private func content(_ s: YearStats) -> some View {
        hero(s)

        let numbers = s.figures + (s.calendar.map { [$0] } ?? [])
        if !numbers.isEmpty {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                ForEach(Array(numbers.enumerated()), id: \.offset) { _, f in tile(f) }
            }
        }

        if let top = s.topArtist {
            StatSection(tr("Ton artiste n°1")) { topArtist(top) }
        }

        if !s.topArtists.isEmpty || !s.topTracks.isEmpty || !s.topAlbums.isEmpty { rankings(s) }

        if !s.habits.isEmpty || !s.days.isEmpty {
            StatSection(tr("Ton rythme")) {
                VStack(spacing: 12) {
                    if !s.habits.isEmpty {
                        VStack(spacing: 0) {
                            ForEach(Array(s.habits.enumerated()), id: \.offset) { i, h in
                                if i > 0 { Divider().padding(.leading, 14) }
                                HStack {
                                    Text(h.label).font(.subheadline).foregroundStyle(.secondary)
                                    Spacer(minLength: 12)
                                    // Majuscule au début seulement (« L'après-midi », pas « L'Après-Midi »).
                                    Text(h.value.prefix(1).uppercased() + h.value.dropFirst()).font(.subheadline.weight(.semibold))
                                }
                                .padding(14)
                            }
                        }
                        .background(Theme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    if !s.days.isEmpty { calendar(s) }
                }
            }
        }

        if !s.moments.isEmpty {
            StatSection(tr("Tes moments forts")) {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(Array(s.moments.enumerated()), id: \.offset) { _, m in moment(m).frame(width: 270) }
                    }
                    .padding(.horizontal, 16)
                }
                .padding(.horizontal, -16) // rangée bord à bord
            }
        }

        if !s.genres.isEmpty || s.topGenre != nil {
            StatSection(s.genresTitle ?? tr("Tes genres")) {
                VStack(alignment: .leading, spacing: 10) {
                    if let top = s.topGenre {
                        Text(tr("Ton genre n°1 : %@", top)).font(.subheadline.weight(.semibold))
                    }
                    if !s.genres.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(s.genres, id: \.self) { g in
                                    Text(g).font(.footnote.weight(.semibold))
                                        .padding(.horizontal, 12).padding(.vertical, 7)
                                        .background(g == s.topGenre ? Theme.accent.opacity(0.3) : Theme.card, in: Capsule())
                                }
                            }
                            .padding(.horizontal, 16)
                        }
                        .padding(.horizontal, -16)
                    }
                }
            }
        }

        Text(tr("Statistiques officielles de Deezer (My Deezer Year), mises à jour par Deezer."))
            .font(.caption).foregroundStyle(.tertiary)
    }

    /// Le temps d'écoute en grand : heures, puis minutes exactes, écart avec l'an dernier et classement parmi les auditeurs.
    private func hero(_ s: YearStats) -> some View {
        let locale = LanguageStore.shared.locale
        let hours = Int((Double(s.minutes) / 60).rounded()).formatted(.number.locale(locale))
        let minutes = Int(s.minutes).formatted(.number.locale(locale))
        return VStack(alignment: .leading, spacing: 6) {
            Text(s.year > 0 ? "MY DEEZER YEAR \(String(s.year))" : "MY DEEZER YEAR")
                .font(.caption.weight(.heavy)).tracking(1.2).opacity(0.85)
            if s.minutes > 0 {
                Text("\(hours) h").font(.system(size: 58, weight: .black)).lineLimit(1).minimumScaleFactor(0.6)
                Text(tr("d'écoute · %@ minutes", minutes)).font(.subheadline.weight(.semibold)).opacity(0.9)
            }
            if let note = s.minutesNote { Text(note).font(.footnote).opacity(0.8) }
            if let rank = s.rank {
                Text(rank).font(.footnote.weight(.bold))
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Theme.onAccent.opacity(0.2), in: Capsule())
                    .padding(.top, 6)
            }
        }
        .foregroundStyle(Theme.onAccent) // avant, blanc : illisible sur les accents très clairs (Graphite, Ambre…)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .background(LinearGradient(colors: [Theme.accent, Theme.accent.opacity(0.55)], startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    /// Classements : artistes, titres ou albums, un à la fois (choix en haut). Avant, les trois à la suite.
    @ViewBuilder
    private func rankings(_ s: YearStats) -> some View {
        // Nom, lignes, et photos rondes (artistes).
        let lists: [(String, [YearItem], Bool)] = [(tr("Artistes"), s.topArtists, true), (tr("Titres"), s.topTracks, false),
                                                   (tr("Albums"), s.topAlbums, false)].filter { !$0.1.isEmpty }
        let shown = min(ranking, lists.count - 1)
        StatSection(tr("Tes classements")) {
            VStack(spacing: 10) {
                if lists.count > 1 {
                    Picker(tr("Tes classements"), selection: $ranking) {
                        ForEach(Array(lists.enumerated()), id: \.offset) { i, l in Text(l.0).tag(i) }
                    }
                    .pickerStyle(.segmented)
                }
                let round = lists[shown].2
                VStack(spacing: 4) {
                    ForEach(Array(lists[shown].1.enumerated()), id: \.offset) { i, t in
                        HStack(spacing: 12) {
                            Text("\(i + 1)").font(.subheadline.weight(.bold).monospacedDigit()).foregroundStyle(.secondary).frame(width: 22, alignment: .trailing)
                            CoverView(url: t.pictureUrl, side: 48, radius: 8, round: round)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(t.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                                if !t.subtitle.isEmpty { Text(t.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                            }
                            Spacer(minLength: 8)
                            Text(t.detail).font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
        }
    }

    /// Chiffre de l'année : l'intitulé de Deezer au-dessus, la valeur en grand, sa précision dessous.
    private func tile(_ f: YearFigure) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if !f.label.isEmpty { Text(f.label).font(.caption.weight(.semibold)).foregroundStyle(.secondary).lineLimit(2) }
            Text(f.value).font(.title3.weight(.heavy)).foregroundStyle(Theme.accent).lineLimit(2).minimumScaleFactor(0.7)
            if let note = f.note { Text(note).font(.caption).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, minHeight: 92, alignment: .topLeading)
        .padding(14)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    /// Calendrier de l'année : un carré par jour depuis le 1er janvier, une ligne par mois. Écouté : couleur du thème ;
    /// jour record : entouré ; sans écoute : grisé ; pas encore compté par Deezer (derniers jours) : à peine visible.
    private func calendar(_ s: YearStats) -> some View {
        let months = Self.months(of: s.year, count: s.days.count)
        let codes = Set(s.days)
        // Lue ici, pas dans le dessin : le calendrier suit un changement de thème. Lue dans le dessin, elle n'était pas
        // suivie : les carrés gardaient l'ancienne couleur jusqu'au rechargement, quand les cartes avaient la nouvelle.
        let accent = Theme.accent
        return VStack(alignment: .leading, spacing: 12) {
            if !s.days.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(months, id: \.month) { m in
                        HStack(spacing: 6) {
                            Text(s.monthNames.indices.contains(m.month - 1) ? s.monthNames[m.month - 1] : Self.shortMonth(m.month))
                                .font(.caption2).foregroundStyle(.secondary)
                                .frame(width: 34, alignment: .leading)
                                .lineLimit(1)
                            // Une seule image par mois (pas une vue par jour).
                            Canvas { ctx, _ in
                                for i in 0..<m.length {
                                    // Marge de 2 points : le contour du jour record n'est pas coupé au bord.
                                    let rect = CGRect(x: 2 + CGFloat(i) * Self.step, y: 2, width: Self.square, height: Self.square)
                                    let path = Path(roundedRect: rect, cornerRadius: 2)
                                    switch s.days[m.start + i] {
                                    case 1: ctx.fill(path, with: .color(accent))
                                    case 2:
                                        ctx.fill(path, with: .color(accent))
                                        ctx.stroke(Path(roundedRect: rect.insetBy(dx: -1, dy: -1), cornerRadius: 3), with: .color(.primary), lineWidth: 1.5)
                                    case 0: ctx.fill(path, with: .color(.primary.opacity(0.14)))
                                    default: ctx.fill(path, with: .color(.primary.opacity(0.05)))
                                    }
                                }
                            }
                            .frame(width: CGFloat(31) * Self.step + 4, height: Self.square + 4)
                        }
                    }
                }
                .padding(.vertical, 2)
                // Sur deux colonnes : les quatre côte à côte ne tenaient pas sur un petit écran.
                LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)], alignment: .leading, spacing: 6) {
                    legend(accent, tr("Écouté"))
                    if codes.contains(2) { legend(accent, tr("Jour record"), ring: true) }
                    if codes.contains(0) { legend(.primary.opacity(0.14), tr("Sans écoute")) }
                    if codes.contains(3) { legend(.primary.opacity(0.05), tr("Pas encore compté")) }
                }
                .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    /// Taille d'un jour et pas d'un jour au suivant : 31 jours et le nom du mois tiennent sur un iPhone de 375 points.
    static let square: CGFloat = 6.5
    static let step: CGFloat = 8.5

    /// Mois du calendrier : son numéro (1 à 12), la place de son premier jour dans l'année et son nombre de jours.
    struct CalendarMonth {
        let month: Int
        let start: Int
        let length: Int
    }

    /// Mois couverts par les `count` premiers jours de l'année.
    static func months(of year: UInt32, count: Int) -> [CalendarMonth] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        var result: [CalendarMonth] = []
        var start = 0
        for month in 1...12 where start < count {
            let date = calendar.date(from: DateComponents(year: Int(year), month: month, day: 1))
            let days = date.flatMap { calendar.range(of: .day, in: .month, for: $0)?.count } ?? 30
            result.append(CalendarMonth(month: month, start: start, length: min(days, count - start)))
            start += days
        }
        return result
    }

    /// Nom court du mois dans la langue de l'app, si Deezer n'en a pas donné.
    private static func shortMonth(_ month: Int) -> String {
        let formatter = DateFormatter()
        formatter.locale = LanguageStore.shared.locale
        return formatter.shortStandaloneMonthSymbols[max(1, min(12, month)) - 1]
    }

    private func legend(_ color: Color, _ text: String, ring: Bool = false) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: Self.square, height: Self.square)
                .overlay { if ring { RoundedRectangle(cornerRadius: 3).stroke(Color.primary, lineWidth: 1.5).padding(-1) } }
            Text(text)
        }
    }

    /// Artiste n°1 : sa photo, son temps d'écoute, puis son album et son titre les plus écoutés.
    private func topArtist(_ t: YearTopArtist) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                CoverView(url: t.artist.pictureUrl, side: 72, round: true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(t.artist.title).font(.title3.weight(.heavy)).lineLimit(1)
                    if !t.artist.subtitle.isEmpty { Text(t.artist.subtitle).font(.caption).foregroundStyle(Theme.accent) }
                }
            }
            ForEach(Array([t.album, t.track].compactMap { $0 }.enumerated()), id: \.offset) { _, part in
                HStack(spacing: 12) {
                    CoverView(url: part.pictureUrl, side: 44, radius: 6)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(part.label).font(.caption).foregroundStyle(.secondary)
                        Text(part.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    /// Moment de l'année (premier titre, titre en boucle, superfan…), avec les mots de Deezer.
    private func moment(_ m: YearItem) -> some View {
        HStack(spacing: 14) {
            CoverView(url: m.pictureUrl, side: 64, radius: 10)
            VStack(alignment: .leading, spacing: 2) {
                if !m.label.isEmpty { Text(m.label).font(.caption.weight(.semibold)).foregroundStyle(.secondary) }
                Text(m.title).font(.subheadline.weight(.bold)).lineLimit(2)
                if !m.subtitle.isEmpty { Text(m.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                if !m.detail.isEmpty { Text(m.detail).font(.caption).foregroundStyle(Theme.accent) }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}
