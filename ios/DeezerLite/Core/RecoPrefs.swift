import Foundation

/// Recommandations de Deezer sur l'accueil : catégories activables et réordonnables, comme sur la version bureau.
struct RecoPrefs: Codable, Equatable {
    static let kinds: [(id: String, label: String)] = [
        ("recent", "Écouté récemment"), ("followed", "Playlists suivies"), ("new-releases", "Nouveautés pour toi"),
        ("playlists-for-you", "Playlists pour toi"), ("mixes", "Mixes pour toi"), ("track-mixes", "Mixes inspirés par"), ("on-repeat", "En boucle chez toi"),
        ("similar-artists", "Parce que tu aimes…"), ("genres", "Tes genres favoris"), ("curated", "Sélections de la rédaction"),
        // Montrés seulement si l'option Podcasts est allumée (voir `Player.shownShelves`).
        ("podcasts", "Podcasts"),
    ]

    static func label(_ kind: String) -> String { tr(kinds.first { $0.id == kind }?.label ?? kind) }

    var enabled = true
    var order: [String] = RecoPrefs.kinds.map { $0.id }
    /// « Mixes inspirés par » : coupés de base.
    var hidden: [String] = ["track-mixes"]
    /// Nombre maximal de sélections de la rédaction (0 à 12).
    var curatedMax = 4
    /// « Écouté récemment » sans ce qui est déjà en haut de l'accueil. Optionnel : absent des réglages déjà enregistrés, qui
    /// ne se reliraient plus (retour aux réglages de base) avec une valeur obligatoire.
    var hidePinned: Bool?

    /// Catégories choisies. Option Podcasts éteinte : leur catégorie ne compte pas ; avant, tout masquer laissait l'accueil
    /// demandé à Deezer pour elle, alors que rien ne s'affichait.
    func shown(podcasts: Bool) -> [String] {
        order.filter { !hidden.contains($0) && ($0 != "podcasts" || podcasts) }
    }

    /// Au moins une catégorie visible : sinon inutile de demander l'accueil à Deezer.
    func anyVisible(podcasts: Bool) -> Bool {
        enabled && shown(podcasts: podcasts).contains { !($0 == "curated" && curatedMax == 0) }
    }

    /// Rangée « Écouté récemment » affichée.
    var showsRecent: Bool { enabled && !hidden.contains("recent") }

    /// Rangées à afficher, dans l'ordre choisi.
    func shelves(_ all: [Shelf]) -> [Shelf] {
        guard enabled else { return [] }
        var out: [Shelf] = []
        for kind in order where !hidden.contains(kind) {
            var shown = 0
            for shelf in all where shelf.kind == kind {
                if kind == "curated" {
                    shown += 1
                    if shown > curatedMax { break }
                }
                out.append(shelf)
            }
        }
        return out
    }

    static func load() -> RecoPrefs {
        // Réglages d'une version d'avant : une seule fois, les mixes passent après « Mixes pour toi » et sont coupés.
        let mixesToSettle = !UserDefaults.standard.bool(forKey: "trackMixesSettled")
        UserDefaults.standard.set(true, forKey: "trackMixesSettled")
        guard let data = UserDefaults.standard.data(forKey: "reco"),
              var saved = try? JSONDecoder().decode(RecoPrefs.self, from: data) else { return RecoPrefs() }
        // Catégories ajoutées dans une version plus récente : placées juste après la première, pour être vues.
        let known = kinds.map { $0.id }
        let added = known.filter { !saved.order.contains($0) }
        saved.order = saved.order.filter(known.contains)
        saved.order.insert(contentsOf: added.filter { $0 != "podcasts" }, at: min(1, saved.order.count))
        if added.contains("podcasts") { saved.order.append("podcasts") } // en dernier : rangée en option
        saved.hidden = saved.hidden.filter(known.contains)
        saved.curatedMax = min(max(saved.curatedMax, 0), 12)
        if mixesToSettle {
            saved.order.removeAll { $0 == "track-mixes" }
            let after = saved.order.firstIndex(of: "mixes").map { $0 + 1 } ?? saved.order.count
            saved.order.insert("track-mixes", at: after)
            if !saved.hidden.contains("track-mixes") { saved.hidden.append("track-mixes") }
            saved.save()
        }
        return saved
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: "reco") }
    }
}
