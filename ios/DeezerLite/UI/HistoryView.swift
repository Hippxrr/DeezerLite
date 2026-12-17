import Charts
import SwiftUI
import UniformTypeIdentifiers

/// Stats › Tout : les écoutes depuis le début, lues dans l'export de données du compte. Deezer ne donne autrement que les
/// 100 dernières écoutes et les récaps. Tout est calculé sur l'iPhone ; seules les images viennent de Deezer.
struct HistoryView: View {
    @Environment(Player.self) private var player
    /// Change à chaque « tirer pour actualiser » de la Bibliothèque.
    var refresh = 0
    @State private var stats: HistoryStats?
    @State private var loaded = false
    /// Année choisie ; 0 : toutes.
    @State private var year: UInt32 = 0
    /// Classements et graphiques en temps d'écoute, sinon en nombre d'écoutes (le dernier choix est gardé).
    @AppStorage("historyByTime") private var byTime = true
    /// Graphiques affichés, sinon le résumé et les classements.
    @State private var charting = false
    /// Choix auxquels correspondent les chiffres affichés : ceux d'avant ne sont jamais lus avec la nouvelle unité.
    @State private var shown: (year: UInt32, byTime: Bool) = (0, true)
    /// Classement affiché : artistes, titres ou albums.
    @State private var ranking = 0
    /// Classement en entier, sinon ses premières lignes.
    @State private var allRows = false
    /// Change après une suppression : les chiffres sont recalculés (comme après un import, voir `Player.historyImports`).
    @State private var changes = 0
    /// Profil des chiffres affichés : un autre ne voit pas ceux du précédent.
    @State private var epoch = -1
    @State private var updating = false
    @State private var confirmDelete = false

    private static let firstRows = 10

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            if let stats {
                content(stats)
            } else if loaded {
                HistoryExport(first: true, refresh: refresh)
            } else {
                ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
            }
        }
        .task(id: "\(player.profileEpoch)-\(refresh)-\(year)-\(byTime)-\(changes)-\(player.historyImports)") { await load() }
        .onChange(of: player.historyImports) { updating = false }
    }

    private func load() async {
        guard let core = player.core else { return }
        if epoch != player.profileEpoch {
            epoch = player.profileEpoch
            stats = nil
            loaded = false
            updating = false
            if year != 0 { year = 0; return } // la tâche repart avec toutes les années
        }
        let asked = (year: year, byTime: byTime)
        let s = await core.historyStats(year: asked.year, byTime: asked.byTime, zone: Self.zone)
        // Réponse d'une demande remplacée (autre année, autre profil) : ignorée.
        guard !Task.isCancelled else { return }
        stats = s
        shown = asked
        loaded = true
    }

    /// Décalages de l'heure de l'iPhone depuis 2007 (année de Deezer) : les dates du fichier sont en heure universelle.
    private static var zone: [ZoneShift] {
        let zone = TimeZone.current
        var at = Date(timeIntervalSince1970: 1_167_609_600)
        var list = [ZoneShift(from: 0, offset: Int32(zone.secondsFromGMT(for: at)))]
        while let next = zone.nextDaylightSavingTimeTransition(after: at), next > at, next < Date() {
            list.append(ZoneShift(from: UInt64(next.timeIntervalSince1970), offset: Int32(zone.secondsFromGMT(for: next))))
            at = next
        }
        return list
    }

    @ViewBuilder
    private func content(_ s: HistoryStats) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                // Le titre choisit l'année. Avant, un menu de plus à côté du titre, qui répétait la même chose.
                Menu {
                    Picker(tr("Année"), selection: $year) {
                        Text(tr("Toutes les années")).tag(UInt32(0))
                        ForEach(s.years.reversed(), id: \.self) { Text(String($0)).tag($0) }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(shown.year == 0 ? tr("Depuis le début") : String(shown.year)).font(.title2.weight(.bold)).lineLimit(1).minimumScaleFactor(0.7)
                        Image(systemName: "chevron.down").font(.subheadline.weight(.bold)).foregroundStyle(Theme.accent)
                    }
                    .foregroundStyle(Color.primary)
                    .contentShape(Rectangle())
                }
                Spacer(minLength: 0)
                Picker(tr("Compter"), selection: $byTime) {
                    Text(tr("Temps")).tag(true)
                    Text(tr("Écoutes")).tag(false)
                }
                .pickerStyle(.segmented)
                .fixedSize()
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(tr("Stats au %@", Self.day(s.imported, zone: .current))).font(.subheadline.weight(.semibold))
                // Ce que le fichier contient vraiment : un vieux fichier importé aujourd'hui s'arrête bien avant.
                if s.plays > 0 {
                    Text(tr("Écoutes du %@ au %@", Self.day(s.first), Self.day(s.last))).font(.caption).foregroundStyle(.secondary)
                }
            }
            if s.plays > 0 {
                Picker(tr("Affichage"), selection: $charting) {
                    Text(tr("Résumé")).tag(false)
                    Text(tr("Graphiques")).tag(true)
                }
                .pickerStyle(.segmented)
            }
        }
        .onChange(of: year) { allRows = false }

        if s.plays == 0 {
            Text(tr("Aucune écoute cette année-là.")).font(.subheadline).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity).padding(.vertical, 30)
        } else if charting {
            charts(s)
        } else {
            numbers(s)
            rankings(s)
        }
        data(s)
        VStack(alignment: .leading, spacing: 6) {
            if s.untimed > 0 {
                Text(tr("Deezer n'a pas donné la durée de %@ écoutes : elles sont comptées, mais pas dans le temps d'écoute.", number(s.untimed)))
            }
            Text(tr("Calculé sur l'iPhone à partir de tes données Deezer. Une écoute compte à partir de 30 secondes."))
        }
        .font(.caption).foregroundStyle(.secondary)
    }

    /// Mise à jour (dépliée ou repliée au même endroit) et suppression du fichier importé.
    private func data(_ s: HistoryStats) -> some View {
        StatSection(tr("Tes données")) {
            VStack(spacing: 0) {
                Button { withAnimation(.snappy) { updating.toggle() } } label: {
                    HStack {
                        Label(tr("Mettre à jour mes données"), systemImage: "arrow.clockwise")
                        Spacer()
                        Image(systemName: "chevron.down").foregroundStyle(.secondary).rotationEffect(.degrees(updating ? 180 : 0))
                    }
                    .padding(14)
                    .contentShape(Rectangle())
                }
                .disabled(updating && player.historyBusy) // repliée pendant l'envoi du code, elle ne le demandait plus
                Divider()
                Button { confirmDelete = true } label: {
                    HStack {
                        Label(tr("Supprimer ces données"), systemImage: "trash").foregroundStyle(.red)
                        Spacer()
                        Text(Self.size(s.size)).foregroundStyle(.secondary)
                    }
                    .padding(14)
                    .contentShape(Rectangle())
                }
                .disabled(player.historyBusy) // un import en cours les remettrait juste après
            }
            .font(.subheadline.weight(.semibold))
            .buttonStyle(.plain)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            if updating { HistoryExport(first: false, refresh: refresh) }
        }
        // Alerte au milieu de l'écran : le fichier met des jours à revenir de chez Deezer.
        .alert(tr("Supprimer ces données ?"), isPresented: $confirmDelete) {
            Button(tr("Annuler"), role: .cancel) {}
            Button(tr("Supprimer"), role: .destructive) {
                player.core?.deleteHistory()
                year = 0
                updating = false
                changes += 1
            }
        } message: {
            Text(tr("Les écoutes sont effacées de l'iPhone, pas de Deezer."))
        }
    }

    private static func size(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    private func numbers(_ s: HistoryStats) -> some View {
        VStack(spacing: 12) {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                StatTile(MonthView.duration(s.minutes), tr("d'écoute"))
                StatTile(Self.precise(s.minutesPerDay), tr("par jour en moyenne"), note: tr("%@ les jours d'écoute", Self.precise(s.minutes / max(1, s.listenedDays))))
                StatTile(number(s.plays), tr("écoutes"), note: tr("%@ par jour d'écoute", number(s.plays / max(1, s.listenedDays))))
                StatTile(number(s.artists), tr("artistes"), note: shown.year == 0 ? nil : tr("dont %@ découverts", number(s.discovered)))
                StatTile(number(s.tracks), tr("titres différents"), note: tr("%@ albums", number(s.albums)))
                StatTile(number(s.listenedDays), tr("jours d'écoute"), note: tr("%@ d'affilée au plus", number(s.streak)))
            }
            StatTile(value(s.bestDayValue), tr("Jour record"), note: Self.day(s.bestDay)) // seule sur sa ligne : toute la largeur
        }
    }

    /// « 1 h 08 » : arrondie à l'heure, une moyenne par jour ne dirait plus rien.
    private static func precise(_ minutes: UInt32) -> String {
        minutes >= 60 ? "\(minutes / 60) h " + String(format: "%02d", Int(minutes % 60)) : "\(minutes) min"
    }

    @ViewBuilder
    private func charts(_ s: HistoryStats) -> some View {
        let formatter = Self.formatter
        if shown.year == 0 {
            if s.years.count > 1 {
                let short = s.years.count > 9 // « 19 » au lieu de « 2019 » : tous les noms tiennent
                StatSection(tr("Par année")) {
                    StatBars(values: s.byYear, names: s.years.map { String($0) }, byTime: shown.byTime) { short ? String(String(s.years[$0]).suffix(2)) : String(s.years[$0]) }
                }
            }
        } else {
            StatSection(tr("Par mois")) {
                StatBars(values: s.byMonth, names: formatter.standaloneMonthSymbols, byTime: shown.byTime) { formatter.veryShortStandaloneMonthSymbols[$0] }
            }
            StatSection(tr("Jour par jour")) { calendar([UInt8](s.days)) }
        }
        StatSection(tr("Par heure")) {
            StatBars(values: s.byHour, names: (0..<24).map { "\($0) h – \($0 + 1) h" }, byTime: shown.byTime) { $0 % 4 == 0 ? "\($0) h" : nil }
        }
        // iOS compte à partir du dimanche, le cœur à partir du lundi.
        StatSection(tr("Par jour de la semaine")) {
            StatBars(values: s.byWeekday, names: (0..<7).map { formatter.standaloneWeekdaySymbols[($0 + 1) % 7] }, byTime: shown.byTime) { formatter.shortStandaloneWeekdaySymbols[($0 + 1) % 7] }
        }
    }

    /// Un carré par jour, une ligne par mois (comme le récap de l'année) : plus la couleur est forte, plus le jour a été écouté.
    private func calendar(_ days: [UInt8]) -> some View {
        let accent = Theme.accent // lue ici, pas dans le dessin : suit un changement de thème
        let names = Self.formatter.shortStandaloneMonthSymbols ?? []
        return VStack(alignment: .leading, spacing: 4) {
            ForEach(YearView.months(of: shown.year, count: days.count), id: \.month) { m in
                HStack(spacing: 6) {
                    Text(names[m.month - 1]).font(.caption2).foregroundStyle(.secondary).frame(width: 34, alignment: .leading).lineLimit(1)
                    Canvas { ctx, _ in
                        for i in 0..<m.length {
                            let rect = CGRect(x: 2 + CGFloat(i) * YearView.step, y: 2, width: YearView.square, height: YearView.square)
                            let color: Color = switch days[m.start + i] {
                            case 0: .primary.opacity(0.12)
                            case 5: .primary.opacity(0.04)
                            case let level: accent.opacity(Double(level) * 0.25)
                            }
                            ctx.fill(Path(roundedRect: rect, cornerRadius: 2), with: .color(color))
                        }
                    }
                    .frame(width: 31 * YearView.step + 4, height: YearView.square + 4)
                }
            }
            HStack(spacing: 4) {
                Text(tr("Moins"))
                ForEach(0..<5, id: \.self) { level in
                    RoundedRectangle(cornerRadius: 2).fill(level == 0 ? Color.primary.opacity(0.12) : accent.opacity(Double(level) * 0.25))
                        .frame(width: YearView.square, height: YearView.square)
                }
                Text(tr("Plus"))
            }
            .font(.caption2).foregroundStyle(.secondary).padding(.top, 8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func rankings(_ s: HistoryStats) -> some View {
        let lists: [(String, String, [HistoryTop])] = [("artist", tr("Artistes"), s.topArtists), ("track", tr("Titres"), s.topTracks),
                                                       ("album", tr("Albums"), s.topAlbums)]
        let (kind, _, list) = lists[ranking]
        let lines = list.prefix(allRows ? list.count : Self.firstRows).enumerated().map { (rank: $0 + 1, item: $1, key: $1.key(kind)) }
        return StatSection(tr("Tes classements")) {
            VStack(spacing: 10) {
                Picker(tr("Tes classements"), selection: $ranking) {
                    ForEach(lists.indices, id: \.self) { Text(lists[$0].1).tag($0) }
                }
                .pickerStyle(.segmented)
                .onChange(of: ranking) { allRows = false }
                LazyVStack(spacing: 4) {
                    ForEach(lines, id: \.key) { line in
                        HistoryRow(rank: line.rank, kind: kind, key: line.key, item: line.item, values: both(line.item))
                    }
                }
                if list.count > Self.firstRows {
                    Button(allRows ? tr("Voir moins") : tr("Voir plus")) { allRows.toggle() }.font(.subheadline.weight(.semibold)).padding(.top, 4)
                }
            }
        }
    }

    /// Valeur choisie en haut : « 12 h » ou « 340 ».
    private func value(_ n: UInt32) -> String {
        shown.byTime ? MonthView.duration(n) : number(n)
    }

    /// Temps et écoutes d'une ligne, celui du classement d'abord. Temps inconnu de Deezer : les écoutes seules.
    private func both(_ item: HistoryTop) -> [String] {
        let plays = item.plays > 1 ? tr("%@ écoutes", number(item.plays)) : tr("%@ écoute", number(item.plays))
        guard item.minutes > 0 else { return [plays] }
        let time = MonthView.duration(item.minutes)
        return shown.byTime ? [time, plays] : [plays, time]
    }

    fileprivate static var formatter: DateFormatter {
        let f = DateFormatter()
        f.locale = LanguageStore.shared.locale
        return f
    }

    /// « 4 mars 2024 » ; sans jour : « mars 2024 ». Les dates du cœur sont l'heure affichée, comptée comme en UTC.
    fileprivate static func day(_ at: UInt64, withDay: Bool = true, zone: TimeZone = .gmt) -> String {
        let style = Date.FormatStyle(locale: LanguageStore.shared.locale, timeZone: zone).month(.wide).year()
        return Date(timeIntervalSince1970: Double(at)).formatted(withDay ? style.day() : style)
    }
}

/// Barres d'un graphique. Au-dessus, la plus haute en toutes lettres ; un appui sur une autre affiche la sienne.
private struct StatBars: View {
    let values: [UInt32]
    /// Nom complet de chaque barre.
    let names: [String]
    let byTime: Bool
    /// Nom sous la barre ; `nil` : rien.
    let axis: (Int) -> String?
    @State private var picked: String?

    var body: some View {
        let chosen = picked.flatMap { Int($0) }.flatMap { values.indices.contains($0) ? $0 : nil }
        let best = values.indices.max { values[$0] < values[$1] } ?? 0
        VStack(alignment: .leading, spacing: 8) {
            Text(chosen.map(label) ?? tr("Le plus : %@", label(best))).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
            Chart(Array(values.enumerated()), id: \.offset) { i, v in
                BarMark(x: .value("", String(i)), y: .value("", byTime ? Double(v) / 60 : Double(v)))
                    .foregroundStyle(Theme.accent)
                    .opacity((chosen ?? best) == i ? 1 : 0.45)
                    .cornerRadius(3)
            }
            .chartXSelection(value: $picked)
            .chartXAxis {
                AxisMarks(values: values.indices.filter { axis($0) != nil }.map { String($0) }) { mark in
                    AxisValueLabel(collisionResolution: .disabled) { Text(mark.as(String.self).flatMap { Int($0) }.flatMap { axis($0) } ?? "") }
                }
            }
            .chartYAxis {
                AxisMarks(values: .automatic(desiredCount: 3)) { mark in
                    AxisGridLine()
                    AxisValueLabel { Text(mark.as(Double.self).map(axisValue) ?? "") }
                }
            }
            .frame(height: 150)
        }
        .padding(14)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    /// « 2024 · 792 h », ou « 2024 · 17 351 écoutes ».
    private func label(_ i: Int) -> String {
        let v = values[i]
        if byTime { return names[i] + " · " + MonthView.duration(v) }
        return names[i] + " · " + (v > 1 ? tr("%@ écoutes", number(v)) : tr("%@ écoute", number(v)))
    }

    /// « 600 h », ou « 12 000 » écoutes.
    private func axisValue(_ v: Double) -> String {
        v.formatted(.number.precision(.fractionLength(0...1)).locale(LanguageStore.shared.locale)) + (byTime ? " h" : "")
    }
}

private extension HistoryTop {
    /// Sa ligne : un autre à la même place en a une neuve, sans l'image d'avant. Un titre a aussi son code : « Intro » de deux
    /// albums du même artiste sont deux lignes.
    func key(_ kind: String) -> String { "\(kind)|\(title)|\(artist)" + (kind == "track" ? "|\(isrc)" : "") }
}

/// Ligne d'un classement. Son image et sa page sont demandées quand elle s'affiche, une seule fois par lancement.
private struct HistoryRow: View {
    @Environment(Player.self) private var player
    @Environment(\.openRoute) private var openRoute
    let rank: Int
    let kind: String
    let key: String
    let item: HistoryTop
    let values: [String]
    @State private var link: HistoryLink?

    /// Déjà cherchées ; `nil` gardé : rien de sûr chez Deezer.
    @MainActor private static var known: [String: HistoryLink?] = [:]

    var body: some View {
        Button {
            guard let link else { return }
            openRoute(.detail(kind: kind == "artist" ? "artist" : "album", id: link.id, title: item.title))
        } label: {
            HStack(spacing: 12) {
                Text("\(rank)").font(.subheadline.weight(.bold).monospacedDigit()).foregroundStyle(.secondary).frame(width: 22, alignment: .trailing)
                CoverView(url: link?.pictureUrl, side: 48, radius: 8, round: kind == "artist")
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(kind == "artist" ? tr("Depuis %@", HistoryView.day(item.since, withDay: false)) : item.artist)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 2) {
                    ForEach(values, id: \.self) { Text($0).foregroundStyle($0 == values[0] ? .primary : .secondary) }
                }
                .font(.caption.monospacedDigit()).lineLimit(1).fixedSize()
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .disabled(link == nil)
        .task(id: key) { await find() }
    }

    private func find() async {
        if let found = Self.known[key] { link = found; return }
        guard let core = player.core else { return }
        // Réseau absent ou trop de demandes : pas retenu, un second essai si la ligne est encore à l'écran. Avant, elle restait
        // sans image et sans page jusqu'à ce qu'on la fasse sortir de l'écran puis revenir.
        for wait in [0, 5] {
            if wait > 0 {
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled else { return }
            }
            do {
                let found = try await core.historyLink(kind: kind, title: item.title, artist: item.artist, isrc: item.isrc)
                Self.known.updateValue(found, forKey: key)
                link = found
                return
            } catch {}
        }
    }
}

/// Demande des données à Deezer, récupération du fichier quand il est prêt, ou import d'un fichier déjà reçu.
private struct HistoryExport: View {
    @Environment(Player.self) private var player
    /// Rien d'importé encore : l'explication complète.
    let first: Bool
    let refresh: Int
    @State private var state: ExportState?
    /// Profil et actualisation de cet état, et son heure.
    @State private var checked: (key: String, at: Date)?
    @State private var failure: String?
    @State private var picking = false
    /// Code reçu par mail, puis ce qu'il débloque : récupérer le fichier, ou le demander.
    @State private var askingCode = false
    @State private var code = ""
    @State private var download = false

    private var busy: Bool { player.historyBusy }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if first {
                Text(tr("Tes stats depuis le début")).font(.title3.weight(.bold))
                Text(tr("Deezer garde tout ton historique, mais ne le donne que dans un fichier de tes données. Demande-le ici : l'app le récupère quand il est prêt et calcule tes stats sur l'iPhone."))
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            if let state {
                if state.available {
                    Text(tr("Ton fichier est prêt.")).font(.subheadline.weight(.semibold))
                    action(tr("Récupérer mon historique")) { start(download: true) }
                } else if state.requested {
                    Text(tr("Deezer prépare ton fichier : ça prend souvent plusieurs jours. Reviens ici plus tard.")).font(.subheadline.weight(.semibold))
                }
                if !state.requested {
                    action(tr("Demander mes données à Deezer")) { start(download: false) }
                    Text(tr("Deezer peut t'envoyer un code par mail, et n'accepte qu'une demande tous les 30 jours."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if failure == nil {
                ProgressView().frame(maxWidth: .infinity)
            }
            if let failure {
                Text(failure).font(.subheadline).foregroundStyle(.red)
                if state == nil { Button(tr("Réessayer")) { Task { await check() } } }
            }
            Button(tr("Importer le fichier reçu par mail")) { picking = true }.font(.subheadline.weight(.semibold)).disabled(busy)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay { if busy { ProgressView() } }
        // iOS relance la tâche à chaque retour sur l'onglet : redemandé après 5 min seulement (le fichier prend des jours).
        .task(id: "\(player.profileEpoch)-\(refresh)") {
            let key = "\(player.profileEpoch)-\(refresh)"
            if let checked, checked.key == key, Date().timeIntervalSince(checked.at) < 300 { return }
            await check()
            if failure == nil, !Task.isCancelled { checked = (key, Date()) }
        }
        .sheet(isPresented: $picking) {
            Mp3FilePicker(types: [UTType(filenameExtension: "xlsx") ?? .data]) { url in
                run {
                    defer { try? FileManager.default.removeItem(at: url) } // copie faite pour l'app
                    try await importFile($0, path: url.path)
                }
            }
            .ignoresSafeArea()
        }
        .alert(tr("Code reçu par mail"), isPresented: $askingCode) {
            TextField(tr("Code"), text: $code).keyboardType(.numberPad).textContentType(.oneTimeCode)
            Button(tr("Annuler"), role: .cancel) {}
            Button(tr("Valider")) { confirm() }
        } message: {
            Text(tr("Deezer vient de t'envoyer un code pour vérifier que c'est bien toi."))
        }
    }

    private func action(_ title: String, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            Text(title).font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 12)
                .foregroundStyle(Theme.onAccent)
                .background(Theme.accent, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.pressable)
        .disabled(busy)
    }

    private func check() async {
        guard let core = player.core else { return }
        failure = nil
        do {
            let s = try await core.exportState()
            guard !Task.isCancelled else { return }
            state = s
        } catch {
            guard !Task.isCancelled else { return }
            failure = player.describe(error)
        }
    }

    private func start(download: Bool) {
        self.download = download
        run { core in
            // Un code déjà donné (téléchargement coupé juste après) n'est pas redemandé.
            guard try await core.exportNeedsCode() else { return try await finish(core) }
            try await core.sendExportCode()
            code = ""
            askingCode = true
        }
    }

    private func confirm() {
        guard let number = UInt32(code.filter(\.isNumber)) else { failure = tr("Code incorrect."); return }
        run { core in
            try await core.verifyExportCode(code: number)
            try await finish(core)
        }
    }

    private func finish(_ core: Core) async throws {
        if download { return try await importFile(core, path: nil) }
        try await core.requestExport()
        // Demande reçue : notée même si l'état ne se relit pas. Avant, le bouton restait, pour une seule demande par mois.
        state = (try? await core.exportState()) ?? ExportState(requested: true, available: false)
    }

    private func importFile(_ core: Core, path: String?) async throws {
        let added = try await core.importHistory(path: path)
        player.message = tr("%@ écoutes ajoutées", number(added))
        player.historyImports += 1
    }

    private func run(_ work: @escaping (Core) async throws -> Void) {
        guard let core = player.core, !busy else { return }
        player.historyBusy = true
        failure = nil
        Task {
            do { try await work(core) } catch { failure = player.describe(error) }
            player.historyBusy = false
        }
    }
}
