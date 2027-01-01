import Foundation

/// Dernière écoute, gardée sur le téléphone au passage en arrière-plan : si iOS ferme l'app, elle se rouvre sur le même
/// titre, la même file et la même position (en pause ; un appui sur lecture reprend). Effacée à la déconnexion.
struct LastSession: Codable {
    struct SavedTrack: Codable {
        var id: Int64
        var title: String
        var artist: String
        var album: String
        var durationS: UInt64
        var coverUrl: String?
        var artistId: UInt64
        var albumId: UInt64
        /// Absent des reprises gardées avant son ajout.
        var explicit: Bool?

        init(_ t: Track) {
            id = t.id
            title = t.title
            artist = t.artist
            album = t.album
            durationS = t.durationS
            coverUrl = t.coverUrl
            artistId = t.artistId
            albumId = t.albumId
            explicit = t.explicit
        }

        var track: Track {
            Track(id: id, title: title, artist: artist, album: album, durationS: durationS, coverUrl: coverUrl,
                  quality: nil, artistId: artistId, albumId: albumId, addedAt: nil, releaseDate: nil, artists: [],
                  explicit: explicit ?? false)
        }
    }

    var tracks: [SavedTrack]
    var index: Int
    var positionMs: UInt64
    /// `tracks` n'est qu'un morceau d'une longue file : place de son premier titre dans la file entière, gardée à part (voir
    /// `whole`). `nil` : `tracks` est toute la file.
    var start: Int?
    /// Page d'où venait la file (voir `Core.playFrom`) : la file reprise au lancement repart avec. Absente des reprises
    /// gardées avant son ajout.
    var fromKind: String?
    var fromId: UInt64?
    /// « de … », affiché dans la file (voir `Player.queueSource`).
    var fromTitle: String?

    var from: PlayFrom? { fromKind.map { PlayFrom(kind: $0, id: fromId ?? 0) } }

    /// Autour du titre en cours : 10 avant, 90 après. Réécrit à chaque titre et lu au lancement, il reste léger ; une file plus
    /// longue est gardée en entier à part (voir `saveQueue`). Avant, le reste était perdu : reprise, une playlist de milliers
    /// de titres s'arrêtait après 90 titres.
    private static func piece(_ count: Int, around index: Int) -> Range<Int> {
        if count <= pieceSize { return 0..<count }
        return max(0, index - 10)..<min(count, index + pieceSize - 10)
    }

    private static let pieceSize = 100

    init?(queue: [Track], index: Int, positionMs: UInt64) {
        guard queue.indices.contains(index) else { return nil }
        let piece = Self.piece(queue.count, around: index)
        tracks = queue[piece].map { SavedTrack($0) }
        self.index = index - piece.lowerBound
        self.positionMs = positionMs
        start = piece.count < queue.count ? piece.lowerBound : nil
    }

    /// La même écoute avec toute sa file, lue sur le téléphone : hors du fil principal, elle peut faire des milliers de titres.
    /// `nil` : rien de plus à lire, ou file gardée différente (app fermée entre les deux écritures) ; le morceau reste.
    func whole() -> LastSession? {
        guard let start, start >= 0, let data = try? Data(contentsOf: Self.queueFile(Self.key)),
              var all = try? JSONDecoder().decode([SavedTrack].self, from: data),
              start + tracks.count <= all.count,
              zip(all[start...], tracks).allSatisfy({ $0.id == $1.id }) else { return nil }
        all.replaceSubrange(start..<(start + tracks.count), with: tracks) // fiches les plus à jour (artistes complétés)
        var last = self
        last.tracks = all
        last.index += start
        last.start = nil
        return last
    }

    /// Propre au profil ouvert (compte Famille).
    private static var key: String { ProfileData.key("lastSession") }

    static func load() -> LastSession? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(LastSession.self, from: data)
    }

    /// Écritures dans l'ordre, hors du fil principal : au changement de titre, l'encodage et l'écriture tombaient pendant
    /// que l'interface se met à jour (un accroc de plus dans le glissement des pochettes).
    private static let writer = DispatchQueue(label: "LastSession", qos: .utility)

    /// `wait` : écrite avant de rendre la main (passage en arrière-plan, fermeture : iOS peut arrêter l'app juste après).
    func save(wait: Bool = true) {
        let key = Self.key
        var last = self
        // File entière en mémoire (voir `whole`) : seul le morceau est écrit ici.
        if start == nil, tracks.count > Self.pieceSize, tracks.indices.contains(index) {
            let piece = Self.piece(tracks.count, around: index)
            last.tracks = Array(tracks[piece])
            last.index = index - piece.lowerBound
            last.start = piece.lowerBound
        }
        let write = { [last] in if let data = try? JSONEncoder().encode(last) { UserDefaults.standard.set(data, forKey: key) } }
        if wait { Self.writer.sync(execute: write) } else { Self.writer.async(execute: write) }
    }

    /// File entière, écrite seulement quand elle change, et hors du fil principal. Courte : le morceau de `save` la contient déjà.
    static func saveQueue(_ queue: [Track], wait: Bool = false) {
        guard queue.count > pieceSize else { return }
        let file = queueFile(key)
        let write: () -> Void = {
            guard let data = try? JSONEncoder().encode(queue.map { SavedTrack($0) }) else { return }
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
        if wait { writer.sync(execute: write) } else { writer.async(execute: write) }
    }

    private static let queueFolder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("deezer-lite/LastQueue", isDirectory: true)

    private static func queueFile(_ key: String) -> URL { queueFolder.appendingPathComponent(key + ".json") }

    /// Dernière écoute rangée chez un profil (voir `ProfileData.key`) : sa file entière la suit. Avant, elle restait sous l'ancien
    /// nom, et la reprise s'arrêtait au bout du morceau.
    static func moveQueue(from old: String, to new: String) {
        writer.sync {
            let files = FileManager.default, source = queueFile(old), target = queueFile(new)
            guard files.fileExists(atPath: source.path) else { return }
            try? files.removeItem(at: target)
            try? files.moveItem(at: source, to: target)
        }
    }

    static func clear() {
        let key = key
        // Après les écritures en attente : une dernière écoute déjà effacée (déconnexion) n'est jamais réécrite.
        writer.sync {
            UserDefaults.standard.removeObject(forKey: key)
            try? FileManager.default.removeItem(at: queueFile(key))
        }
    }

    /// Déconnexion : les files de tous les profils (voir `ProfileData.clearAll`).
    static func clearQueues() {
        writer.sync { _ = try? FileManager.default.removeItem(at: queueFolder) }
    }
}
