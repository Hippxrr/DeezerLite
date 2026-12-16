import Foundation

/// Historique de recherche, comme sur la version bureau : les recherches validées et ce qu'on a ouvert ou lancé
/// depuis les résultats (titre, album, artiste, playlist). 12 entrées au plus, gardées sur le téléphone.
struct HistoryEntry: Codable, Hashable {
    enum Kind: String, Codable { case query, track, card }

    var kind: Kind
    var query: String?
    // Titre : de quoi l'afficher et le relancer (sa fiche complète est redemandée au besoin).
    var trackId: Int64?
    var title: String?
    var subtitle: String?
    var coverUrl: String?
    /// Album et artiste du titre (menu de l'appui long : « Aller à l'album », « Aller à l'artiste ») ; absents des entrées
    /// gardées avant leur ajout.
    var album: String?
    var albumId: UInt64?
    var artistId: UInt64?
    var card: Pin?

    static func query(_ q: String) -> HistoryEntry { HistoryEntry(kind: .query, query: q) }

    static func track(_ t: Track) -> HistoryEntry {
        HistoryEntry(kind: .track, trackId: t.id, title: t.title, subtitle: t.artist, coverUrl: t.coverUrl,
                     album: t.album, albumId: t.albumId, artistId: t.artistId)
    }

    /// Le titre, pour son menu d'appui long (sa fiche complète est redemandée par le cœur au besoin).
    var track: Track? {
        guard kind == .track, let id = trackId else { return nil }
        return Track(id: id, title: title ?? "", artist: subtitle ?? "", album: album ?? "", durationS: 0, coverUrl: coverUrl,
                     quality: nil, artistId: artistId ?? 0, albumId: albumId ?? 0, addedAt: nil, releaseDate: nil, artists: [])
    }

    static func card(_ c: Card) -> HistoryEntry { HistoryEntry(kind: .card, card: Pin(c)) }

    /// Même recherche, même titre ou même page : une seule entrée (la plus récente).
    var key: String {
        switch kind {
        case .query: "q:" + (query ?? "").lowercased()
        case .track: "t:\(trackId ?? 0)"
        case .card: "c:\(card?.kind ?? ""):\(card?.id ?? 0):\(card?.key ?? "")"
        }
    }

    var label: String {
        switch kind {
        case .query: query ?? ""
        case .track: title ?? ""
        case .card: card?.title ?? ""
        }
    }

    var detail: String {
        switch kind {
        case .query: ""
        case .track: tr("Titre · %@", subtitle ?? "")
        case .card:
            switch card?.kind {
            case "artist": tr("Artiste")
            case "album": albumDetail(card?.subtitle ?? "")
            case "playlist": tr("Playlist")
            default: trCard(card?.subtitle ?? "")
            }
        }
    }

    /// « Album · Jul ». Entrées gardées avant avec « Album · 2026 » (dernière sortie) : telles quelles, sans répéter « Album ».
    private func albumDetail(_ subtitle: String) -> String {
        if subtitle.isEmpty { return tr("Album") }
        let release = ["Album", "Single", "EP", "Compilation"].contains { subtitle.hasPrefix($0 + " · ") }
        return release ? trCard(subtitle) : tr("Album · %@", subtitle)
    }

    static let limit = 12

    static func load() -> [HistoryEntry] {
        guard let data = UserDefaults.standard.data(forKey: ProfileData.key("search_history")) else { return [] }
        return (try? JSONDecoder().decode([HistoryEntry].self, from: data)) ?? []
    }

    static func save(_ entries: [HistoryEntry]) {
        // Vide : la clé est retirée, rien ne reste sur le téléphone.
        let key = ProfileData.key("search_history") // propre au profil ouvert (compte Famille)
        guard !entries.isEmpty else { UserDefaults.standard.removeObject(forKey: key); return }
        if let data = try? JSONEncoder().encode(Array(entries.prefix(limit))) { UserDefaults.standard.set(data, forKey: key) }
    }
}
