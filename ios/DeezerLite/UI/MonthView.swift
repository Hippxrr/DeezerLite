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
    /// Image du mois prête à partager.
    @State private var shared: SharedImage?
    @State private var preparing = false
    /// Artistes du mois après le cinquième affichés (« Voir plus »).
    @State private var moreArtists = false

    private struct SharedImage: Identifiable {
        let id = UUID()
        let image: UIImage
    }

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
        .sheet(item: $shared) { ActivitySheet(items: [$0.image]).modifier(ClosesForShortcut()).environment(player).presentationDetents([.medium, .large]) }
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
        "\(which?.year ?? 0)-\(which?.month ?? 0)-\(player.profileEpoch)-\(refresh)-\(MonthRecap.shared.opened)"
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

    /// Prépare l'image du mois (format story) puis ouvre le partage.
    private func shareImage(_ s: MonthStats, title: String) async {
        preparing = true
        defer { preparing = false }
        let loader = CoverLoader.shared
        var face: UIImage?
        if let url = s.topArtists.first?.pictureUrl { face = await loader.image(url: url, pixels: 500) }
        var covers: [UIImage?] = []
        for t in s.topTracks.prefix(5) {
            var cover: UIImage?
            if let url = t.coverUrl { cover = await loader.image(url: url, pixels: 250) }
            covers.append(cover)
        }
        let card = MonthCard(stats: s, title: title, time: Self.duration(s.minutes), accent: Theme.accent, face: face, covers: covers)
        let renderer = ImageRenderer(content: card)
        renderer.scale = 3
        if let image = renderer.uiImage { shared = SharedImage(image: image) }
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
            Button { which = older } label: { Image(systemName: "chevron.left").frame(width: 44, height: 44) }
                .disabled(older == nil)
                .opacity(older == nil ? 0 : 1)
                .accessibilityLabel(tr("Mois précédent"))
            Spacer()
            Text("\(Self.monthName(s.month)) \(String(s.year))")
                .font(.title2.weight(.bold))
                .contentTransition(.opacity)
                .animation(.easeOut(duration: 0.2), value: s.month) // sans elle, le fondu ne se faisait pas
            Spacer()
            Button { which = newer } label: { Image(systemName: "chevron.right").frame(width: 44, height: 44) }
                .disabled(newer == nil)
                .opacity(newer == nil ? 0 : 1)
                .accessibilityLabel(tr("Mois suivant"))
        }
        .buttonStyle(.pressable)
        .foregroundStyle(.primary)
        .sensoryFeedback(.selection, trigger: s.month)

        LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
            StatTile(Self.duration(s.minutes), tr("d'écoute"), note: listenNote(s))
            StatTile(number(s.streams), tr("écoutes"))
            StatTile(number(s.tracks), tr("titres différents"), note: s.discovered > 0 ? tr("dont %@ découverts", "\(s.discovered)") : nil)
            StatTile(number(s.artists), tr("artistes"))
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
                                Text("\(i + 1)").font(.subheadline.weight(.bold).monospacedDigit()).foregroundStyle(.secondary).frame(width: 22, alignment: .trailing)
                                CoverView(url: t.coverUrl, side: 48, radius: 5)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(t.title).font(.subheadline.weight(.semibold)).lineLimit(1)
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
                                Text(g.name).font(.subheadline.weight(.semibold))
                                Spacer()
                                Text(Self.duration(g.minutes)).font(.caption).foregroundStyle(.secondary)
                            }
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color.primary.opacity(0.1))
                                    Capsule().fill(Theme.accent).frame(width: geo.size.width * Double(g.minutes) / top)
                                }
                            }
                            .frame(height: 8)
                        }
                    }
                }
            }
        }

        Button {
            let name = Self.monthName(s.month)
            Task { await shareImage(s, title: "\(name) \(String(s.year))") }
        } label: {
            Label(preparing ? tr("Préparation…") : tr("Partager mon mois"), systemImage: "square.and.arrow.up")
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.pressable)
        .disabled(preparing)

        Text(tr("Statistiques officielles de Deezer (My Deezer Month), mises à jour par Deezer."))
            .font(.caption).foregroundStyle(.tertiary)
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
                Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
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
                    Text(fan.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(tr("N° %@ sur %@ fans", number(fan.rank), number(fan.fans))).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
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

/// Chiffre des stats : la valeur en grand, son intitulé, une précision.
struct StatTile: View {
    let value: String
    let label: String
    let note: String?

    init(_ value: String, _ label: String, note: String? = nil) {
        self.value = value
        self.label = label
        self.note = note
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value).font(.title.weight(.heavy)).foregroundStyle(Theme.accent).lineLimit(1).minimumScaleFactor(0.6)
            Text(label).font(.subheadline.weight(.semibold))
            if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, minHeight: 92, alignment: .topLeading)
        .padding(14)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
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
            Text(title).font(.title3.weight(.bold))
            content
        }
    }
}

/// Feuille de partage d'iOS pour une image (ShareLink ne peut pas attendre qu'elle soit préparée).
private struct ActivitySheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// Image du mois à partager, au format story (360 x 640 points, rendus à 1080 x 1920).
private struct MonthCard: View {
    let stats: MonthStats
    let title: String
    let time: String
    let accent: Color
    let face: UIImage?
    let covers: [UIImage?]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(tr("Mon mois")).font(.system(size: 19, weight: .semibold)).foregroundStyle(.white.opacity(0.85))
            Text(title).font(.system(size: 31, weight: .heavy)).lineLimit(1).minimumScaleFactor(0.6)
            Text(time).font(.system(size: 50, weight: .heavy)).foregroundStyle(accent).padding(.top, 18)
            Text(tr("d'écoute")).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white.opacity(0.85))
            Text(tr("%@ écoutes · %@ titres · %@ artistes", number(stats.streams), number(stats.tracks), number(stats.artists)))
                .font(.system(size: 12.5, weight: .medium)).foregroundStyle(.white.opacity(0.8)).padding(.top, 8)
            if let artist = stats.topArtists.first {
                HStack(spacing: 14) {
                    picture(face, side: 66, radius: 33)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tr("Artiste du mois")).font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.75))
                        Text(artist.name).font(.system(size: 20, weight: .heavy)).lineLimit(1).minimumScaleFactor(0.6)
                    }
                }
                .padding(.top, 20)
            }
            if !stats.topTracks.isEmpty {
                Text(tr("Mes titres du mois")).font(.system(size: 15, weight: .bold)).padding(.top, 22).padding(.bottom, 10)
            }
            ForEach(Array(stats.topTracks.prefix(5).enumerated()), id: \.offset) { i, t in
                HStack(spacing: 11) {
                    Text("\(i + 1)").font(.system(size: 14, weight: .heavy)).foregroundStyle(.white.opacity(0.6)).frame(width: 14)
                    picture(covers.indices.contains(i) ? covers[i] : nil, side: 42, radius: 4)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(t.title).font(.system(size: 14, weight: .bold)).lineLimit(1)
                        Text(t.artist).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.white.opacity(0.7)).lineLimit(1)
                    }
                }
                .padding(.bottom, 8)
            }
            Spacer(minLength: 0)
            if let genre = stats.topGenres.first {
                Text(tr("Genre du mois : %@", genre.name)).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.white.opacity(0.8))
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 26)
        .padding(.vertical, 34)
        .frame(width: 360, height: 640, alignment: .topLeading)
        .background(Color(white: 0.07))
        .environment(\.colorScheme, .dark) // fond toujours sombre : la couleur du thème aussi dans sa version sombre
    }

    @ViewBuilder
    private func picture(_ image: UIImage?, side: CGFloat, radius: CGFloat) -> some View {
        Group {
            if let image { Image(uiImage: image).resizable().scaledToFill() } else { Color.white.opacity(0.12) }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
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
