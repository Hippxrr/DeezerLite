import AVFoundation
import Foundation
import Network
import Observation
import UIKit

/// Reçoit les événements du cœur sur un thread Rust et les renvoie au thread principal, dans l'ordre d'arrivée.
/// (Des `Task` séparées ne garantissent pas cet ordre : un vieil état « en pause, 0:00 » pouvait passer après le bon
/// et rester affiché sur l'écran verrouillé.)
final class CoreEvents: Listener, @unchecked Sendable {
    weak var player: Player?

    func onEvent(event: Event) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.player?.handle(event) }
        }
    }
}

/// État observé par une seule ligne de titre : la progression d'un téléchargement ne touche pas les autres lignes.
@Observable
final class TrackDownloadStatus {
    var update: DownloadUpdate?
    var downloaded = false
    /// Pochette enregistrée sur le téléphone, et « J'aime » : suivis ici aussi. Avant, chaque titre téléchargé ou aimé refaisait
    /// toutes les lignes affichées.
    var cover: String?
    var liked = false
    /// Titre suivi. Une ligne réutilisée pour un autre titre (listes affichées par position) change de titre :
    /// tant que l'état n'a pas suivi, la ligne lit celui du lecteur (voir `TrackRow`). Pas observé : la ligne qui vient d'apparaître
    /// montre déjà ces mêmes valeurs. Avant, chaque ligne était calculée deux fois à son arrivée à l'écran.
    @ObservationIgnored var id: Int64?
}

private final class WeakTrackDownloadStatus {
    weak var value: TrackDownloadStatus?

    init(_ value: TrackDownloadStatus) {
        self.value = value
    }
}

/// Seul point de contact entre SwiftUI et le cœur Rust.
/// `@Observable` : une vue n'est redessinée que si une propriété qu'elle lit change
/// (une pause ne redessine plus les listes de titres, seulement le bouton et l'indicateur).
@MainActor
@Observable
final class Player {
    static let shared = Player()

    let core: Core?
    private let events = CoreEvents()

    /// `nil` tant que la session n'a pas été vérifiée au lancement.
    private(set) var loggedIn: Bool? {
        didSet {
            // Écrit seulement s'il change : tous les textes de l'app en dépendent.
            let open = loggedIn == false
            if LanguageStore.shared.loginOpen != open { LanguageStore.shared.loginOpen = open }
        }
    }
    private(set) var current: Track? {
        didSet {
            if (current != nil) != hasTrack { hasTrack = current != nil }
            syncCurrentId()
            syncMiniShown()
        }
    }
    /// Identifiant du titre affiché, changé seulement quand le titre change : lu par les lignes de titres (voir `TrackRow`).
    private(set) var currentId: Int64?
    /// Un titre est affiché. Lu par la barre d'onglets et le mini-lecteur à la place de `current` : lire `current`
    /// redessinait les onglets (et leurs pages) à chaque changement de titre.
    private(set) var hasTrack = false
    private(set) var status = Status(playing: false, positionMs: 0, durationMs: 0) {
        didSet {
            guard oldValue.playing != status.playing else { return }
            isPlaying = status.playing
            if isPlaying { episodeStarts() } else { episodeLive = nil }
            BackgroundDownloadManager.shared.balance() // la musique et les téléchargements se partagent le réseau
            // Boutons lecture / pause redessinés encore une fois, juste après, avec l'état final. Avant, SwiftUI les
            // redessinait parfois au moment même du changement, avec l'ancienne valeur, puis plus du tout : l'icône
            // restait sur pause alors que le son était arrêté (barre d'onglets complète surtout).
            Task { @MainActor [weak self] in self?.playingSettled &+= 1 }
        }
    }
    /// Lecture en cours, changé seulement au passage lecture ↔ pause : lu par les vues qui n'ont pas besoin de la position.
    /// Avant, elles lisaient `status`, réécrit plusieurs fois par titre (position, durée) : tout le grand lecteur était
    /// recalculé à chaque fois.
    private(set) var isPlaying = false
    /// Change juste après chaque passage lecture ↔ pause : lu par `PlayButton` (voir `status`).
    private(set) var playingSettled = 0
    /// Instant où `status` a été reçu : la position affichée est extrapolée à partir de là, sans interroger Rust.
    private(set) var statusAt = Date()
    /// Titre demandé, son pas encore arrivé (affiché tout de suite pour que l'appui réponde immédiatement).
    private(set) var loading = false {
        didSet {
            syncMiniShown()
            // Titre raté, écran verrouillé : `status` ne change pas. Avant, les téléchargements remis en attente pour lui y restaient.
            if oldValue, !loading { BackgroundDownloadManager.shared.balance() }
        }
    }
    /// Mini-lecteur à montrer (un titre, ou un chargement). Ne change que quand sa valeur change : avant, les onglets et
    /// chaque page lisaient `hasTrack || loading`, et `loading`, qui bascule à chaque lecture demandée (et même quand il
    /// garde sa valeur), redessinait la racine de l'app deux fois par appui sur suivant, précédent ou lecture.
    private(set) var miniShown = false
    private func syncMiniShown() {
        let shown = (hasTrack || loading) && !selecting
        if shown != miniShown { miniShown = shown }
    }
    /// Plusieurs titres en cours de sélection : leurs actions prennent la place du mini-lecteur (voir `SelectionBar`).
    @ObservationIgnored var selecting = false { didSet { syncMiniShown() } }
    private(set) var queue: [Track] = []
    private(set) var queueIndex = 0
    private(set) var shuffle = false
    private(set) var repeatMode: Repeat = .off
    /// Identifiants des titres aimés (pas les fiches : elles restent dans Rust).
    private(set) var lovedIds: Set<Int64> = [] {
        didSet { syncDownloadRows() }
    }
    var showFullPlayer = false {
        didSet {
            syncCurrentId()
            if !showFullPlayer { refreshStaleHome() }
        }
    }
    /// Grand lecteur présenté par-dessus l'app : ce qui s'ouvre depuis lui doit s'ouvrir sur lui.
    var coverShown: Bool { showFullPlayer }
    /// Grand lecteur ou Réglages ouverts : une fenêtre posée sur l'app resterait cachée dessous ; elle attend leur fermeture.
    var covered: Bool { coverShown || settingsOpen }
    /// Mise à jour des lignes prévue pendant que le grand lecteur est ouvert, et le titre qu'elle attend.
    @ObservationIgnored private var currentIdSync: Task<Void, Never>?
    @ObservationIgnored private var currentIdPending: Int64?
    /// Lignes de titres sous le grand lecteur : mises à jour 0,6 s après le changement de titre, une fois la pochette arrivée
    /// à sa place (avant, toutes les lignes affichées étaient redessinées à chaque titre, pendant le glissement des
    /// pochettes) ; une rafale de titres n'en fait qu'une. Avant, seulement à la fermeture : les pages restent visibles sous
    /// le lecteur, et en le tirant vers le bas on voyait encore l'ancien titre marqué en cours.
    private func syncCurrentId() {
        let id = current?.id
        // Même titre réécrit (qualité, feats) : la mise à jour prévue reste à sa place.
        if showFullPlayer, currentIdSync != nil, id == currentIdPending { return }
        currentIdSync?.cancel()
        currentIdSync = nil
        guard id != currentId else { return }
        guard showFullPlayer else { currentId = id; return }
        currentIdPending = id
        currentIdSync = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, !Task.isCancelled else { return }
            self.currentIdSync = nil
            self.currentId = self.current?.id
        }
    }
    /// Titre affiché dans la file : pendant une rafale de suivant / précédent il devance le cœur
    /// (sert aux pochettes voisines du lecteur plein écran).
    private(set) var shownIndex = 0
    /// Page demandée hors d'un onglet (depuis le lecteur plein écran) : l'onglet actif l'ouvre.
    var requestedRoute: Route?
    /// Page de la Bibliothèque demandée hors d'elle (Réglages › Téléchargements) : ouverte dans la
    /// Bibliothèque (voir `MainTabs`).
    var openLibrarySection: LibrarySection?
    /// Section de la Bibliothèque à ouvrir dans l'onglet affiché (voir `TabStack`).
    var requestedSection: LibrarySection?
    /// Pages déjà chargées : affichées tout de suite en revenant dessus (tirer vers le bas pour actualiser).
    private(set) var home: [Shelf]?
    /// Change à chaque nouvelle file (autre album, playlist, Flow…).
    @ObservationIgnored private(set) var queueGeneration = 0
    private(set) var library: [Int: [Card]] = [:]
    @ObservationIgnored private var details: [Route: Detail] = [:]
    @ObservationIgnored private var detailOrder: [Route] = []
    private let maxDetails = 12
    var message: String?
    /// Stats › Tout : import ou demande à Deezer en cours, et nombre d'imports faits. Ici et pas dans la page : elle peut être
    /// quittée puis rouverte pendant le téléchargement. Avant, elle proposait alors de le relancer, et restait sans les
    /// écoutes une fois fini.
    var historyBusy = false
    var historyImports = 0
    /// Qualité audio en Wi-Fi et en données mobiles (Réglages, gardées sur le téléphone).
    private(set) var quality: AudioQuality = Player.savedQuality("quality")
    private(set) var cellularQuality: AudioQuality = Player.savedQuality("cellularQuality")
    private(set) var downloadQuality: AudioQuality = Player.savedQuality("downloadQuality")
    private(set) var downloads: [Track] = []
    private(set) var downloadCollections: [DownloadCollection] = []
    private(set) var downloadedIds: Set<Int64> = []
    /// Pochette enregistrée sur le téléphone de chaque titre téléchargé, à son chemin actuel : montrée à la place de
    /// l'adresse de Deezer partout (voir `cover`), même sur une page en ligne (réseau faible : avant, carrés gris malgré
    /// l'image sur le téléphone). Relue avec les listes de téléchargements : un téléchargement supprimé repasse aussitôt à
    /// l'adresse de Deezer (avant, une page gardait le chemin du fichier effacé), et un dossier de l'app déplacé par une
    /// mise à jour ne laisse pas d'ancien chemin (dernière écoute enregistrée).
    private(set) var savedCovers: [Int64: String] = [:] {
        didSet { aliasedCovers = [] } // téléchargé de nouveau après un retrait : recopié une nouvelle fois (voir `savedCover`)
    }
    /// Titres dont la pochette de Deezer a déjà été recopiée sous celle du fichier (voir `savedCover`).
    @ObservationIgnored private var aliasedCovers: Set<Int64> = []

    /// Pochette enregistrée d'un titre téléchargé (voir `savedCovers`). Une fois par titre, celle de Deezer déjà en mémoire y
    /// est recopiée (voir `CoverLoader.alias`) : avant, au téléchargement fini, la ligne, le mini-lecteur et la pochette du
    /// lecteur ouvert passaient un instant par une case vide (même image, autre adresse, rechargée depuis le fichier).
    func savedCover(_ track: Track) -> String? {
        savedCovers[track.id].map { aliased($0, track) }
    }

    /// `saved` : la pochette enregistrée de ce titre, déjà lue (voir `TrackDownloadStatus.cover`).
    func aliased(_ saved: String, _ track: Track) -> String {
        if aliasedCovers.insert(track.id).inserted, let deezer = coverFixes[track.id] ?? track.coverUrl, deezer.hasPrefix("http") {
            CoverLoader.shared.alias(deezer, to: saved)
        }
        return saved
    }
    private(set) var downloadStates: [Int64: DownloadUpdate] = [:]
    private(set) var downloadTracks: [Int64: Track] = [:]
    private(set) var downloadBytes: UInt64 = 0
    /// Pourquoi la file des téléchargements attend ; `nil` : elle avance (ou elle est vide).
    var downloadPause: DownloadPause?
    /// Plusieurs lignes peuvent afficher le même titre (page + file, doublon dans une playlist) : toutes sont suivies.
    @ObservationIgnored private var downloadRows: [Int64: [WeakTrackDownloadStatus]] = [:]
    @ObservationIgnored private var downloadsRefreshTask: Task<Void, Never>?
    /// Changé à chaque mise à jour immédiate des listes : un rafraîchissement en arrière-plan commencé avant ne les
    /// écrase pas avec un état plus ancien (titre supprimé entre-temps, déconnexion).
    @ObservationIgnored private var downloadsVersion = 0
    /// Modifications des téléchargements faites hors du fil principal, l'une après l'autre (aimer puis retirer vite :
    /// toujours dans cet ordre).
    @ObservationIgnored private var downloadEdits: Task<Void, Never>?
    @ObservationIgnored private var bytesTask: Task<Void, Never>?
    /// Taille redemandée pendant un parcours : refaite à la fin de celui-ci.
    @ObservationIgnored private var bytesAgain = false
    /// Réseau du moment : données mobiles (4G / 5G) ou non.
    private(set) var onCellular = false
    /// Qualité réellement demandée au cœur (pour ne recharger le titre que si elle change).
    @ObservationIgnored private var appliedQuality: AudioQuality = .flac
    private let network = NWPathMonitor()

    private static func savedQuality(_ key: String) -> AudioQuality {
        switch UserDefaults.standard.string(forKey: key) {
        case "mp3High": .mp3High
        case "mp3Low": .mp3Low
        default: .flac
        }
    }

    private static func raw(_ q: AudioQuality) -> String {
        switch q { case .flac: "flac"; case .mp3High: "mp3High"; case .mp3Low: "mp3Low" }
    }

    /// Les titres aimés sont téléchargés sous l'identifiant 0 (page Titres aimés), alors que leur carte sur l'accueil et
    /// dans la bibliothèque porte l'identifiant de la playlist « Coups de cœur » : on ramène tout à 0.
    private static func downloadId(kind: String, id: UInt64) -> UInt64 {
        kind == "loved" ? 0 : id
    }

    /// Qualité qui convient au réseau du moment. `reload` : choix fait dans les réglages, le titre en cours est rechargé
    /// tout de suite (à la même position). Changement de réseau : la qualité vaut à partir du titre suivant, sans
    /// retélécharger celui en cours.
    private func applyQuality(reload: Bool = false) {
        let wanted = onCellular ? cellularQuality : quality
        guard wanted != appliedQuality else { return }
        appliedQuality = wanted
        attempt { try $0.setQuality(quality: wanted, reload: reload) }
    }

    /// Passage Wi-Fi <-> 4G/5G : la qualité suit le réseau. Les connexions restées sur l'ancien réseau sont repérées
    /// par le cœur (ping HTTP/2) et le téléchargement reprend là où il s'était arrêté.
    private func watchNetwork() {
        network.pathUpdateHandler = { [weak self] path in
            let up = path.status == .satisfied
            let cellular = up && path.usesInterfaceType(.cellular) && !path.usesInterfaceType(.wifi)
            // Signature du réseau : elle change au passage Wi-Fi <-> données mobiles, et au retour du réseau.
            let signature = up ? (path.usesInterfaceType(.wifi) ? "wifi" : cellular ? "cellular" : "other") : "none"
            // Dans l'ordre d'arrivée (des tâches séparées pouvaient s'exécuter dans le désordre : Wi-Fi → rien → 4G).
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.networkChanged(signature: signature, cellular: cellular) } }
        }
        network.start(queue: DispatchQueue(label: "dz.network", qos: .utility))
    }

    @ObservationIgnored private var networkSignature: String?
    @ObservationIgnored private var restoringSession = false

    private func networkChanged(signature: String, cellular: Bool) {
        defer { networkSignature = signature }
        // Sans réseau, les téléchargements attendent au lieu d'échouer ; ils repartent à son retour.
        BackgroundDownloadManager.shared.networkChanged(up: signature != "none", newNetwork: networkSignature != signature, cellular: cellular)
        // Premier relevé au lancement : rien à réinitialiser.
        guard let previous = networkSignature, previous != signature else {
            if onCellular != cellular { onCellular = cellular; applyQuality() }
            return
        }
        // Les requêtes suivantes (titre suivant, pages…) partent sur des connexions du nouveau réseau,
        // sans attendre qu'une connexion de l'ancien expire.
        if signature != "none" {
            core?.networkChanged()
            UpdateCheck.shared.networkBack()
            syncEpisodesSoon() // positions notées sans réseau
            // Profils pas lus (coupure juste après la connexion) : relus maintenant.
            if sessionReady, profiles.isEmpty {
                Task {
                    await loadProfiles()
                    syncEpisodesSoon() // elle attend les profils
                }
            }
            // Pages ouvertes pendant la coupure (copies hors ligne) : rechargées depuis Deezer à la prochaine visite.
            if sessionReady { forgetOfflineDetails() }
            // Accueil et playlists pas encore chargés (échec, coupure) : redemandés maintenant.
            if sessionReady {
                Task {
                    async let h: Void = loadHome(force: false)
                    async let p: Void = loadLibrary(0, force: false)
                    _ = await (h, p)
                    // Albums et Artistes ouverts pendant la coupure. Avant, ils restaient sur « Réessayer ».
                    for tab in 1...2 where loadFailed.contains("library\(tab)") { await loadLibrary(tab, force: false) }
                }
            }
            resumeDownloadsSync()
            NotificationCenter.default.post(name: CoverLoader.networkBack, object: nil)
            // Lancé sans réseau : la session Deezer est ouverte maintenant que le réseau est revenu.
            if loggedIn == true, !sessionReady {
                Task { await restore() }
            }
        }
        if onCellular != cellular {
            onCellular = cellular
            applyQuality()
        }
    }

    func setQuality(_ q: AudioQuality) {
        quality = q
        UserDefaults.standard.set(Player.raw(q), forKey: "quality")
        applyQuality(reload: true)
    }

    func setCellularQuality(_ q: AudioQuality) {
        cellularQuality = q
        UserDefaults.standard.set(Player.raw(q), forKey: "cellularQuality")
        applyQuality(reload: true)
    }

    // MARK: Mise à jour de la qualité des titres téléchargés (Réglages › Qualité)

    /// Titres téléchargés dans une autre qualité que celle des téléchargements, sans ceux que Deezer n'a pas mieux
    /// (déjà retéléchargés pour rien : plus proposés).
    func downloadsInOtherQuality() async -> [QualityChange] {
        guard let core else { return [] }
        let skip = qualityUnavailable(downloadQuality)
        let all = await Task.detached(priority: .userInitiated) { core.downloadsInOtherQuality() }.value
        return all.filter { !skip.contains($0.track.id) }
    }

    /// Retélécharge ces titres dans la qualité des téléchargements, par la file des téléchargements (progression, « Tout
    /// arrêter », « Wi-Fi seulement »). Ils restent écoutables pendant ce temps.
    func updateDownloadQuality(_ changes: [QualityChange]) {
        let accepted = BackgroundDownloadManager.shared.enqueueUpgrade(changes.map(\.track))
        var nextTracks = downloadTracks
        var nextStates = downloadStates
        for track in accepted {
            nextTracks[track.id] = track
            nextStates[track.id] = DownloadUpdate(id: track.id, state: .queued, progress: 0, error: nil)
        }
        downloadTracks = nextTracks
        downloadStates = nextStates
        syncDownloadRows(accepted.map(\.id))
        showToast(accepted.isEmpty ? tr("Déjà en cours") : waitingForWifi ?? (accepted.count == 1 ? tr("1 titre à mettre à jour") : tr("%@ titres à mettre à jour", number(accepted.count))), seconds: waitingForWifi == nil ? 2 : 4)
    }

    /// Message d'un téléchargement demandé en données mobiles avec « Wi-Fi seulement ». Avant, remplacé aussitôt par
    /// « 1 téléchargement ajouté », il ne s'affichait jamais.
    private var waitingForWifi: String? {
        BackgroundDownloadManager.shared.waitingForWifi ? tr("Téléchargement au retour du Wi-Fi (réglage « Wi-Fi seulement »).") : nil
    }

    /// Nom affiché d'une collection. Le cœur appelle toujours les titres aimés « Titres aimés » : avant, ce nom français restait
    /// dans les messages en anglais et en espagnol, et une fois la liste renommée.
    private func shownTitle(kind: String, _ title: String) -> String { kind == "loved" ? lovedTitle : title }

    /// Deezer n'a pas la qualité `wanted` (« FLAC »…) pour ce titre : il n'est plus proposé pour elle (sinon, redemandé à
    /// chaque mise à jour). `wanted` : qualité du moment où la mise à jour a été préparée. Avant, celle du moment de la
    /// fin : changée entre-temps dans les Réglages, le titre était noté à tort.
    func markQualityUnavailable(_ id: Int64, wanted: String) {
        guard let quality = [AudioQuality.flac, .mp3High, .mp3Low].first(where: { Self.label($0) == wanted }) else { return }
        var ids = qualityUnavailable(quality)
        guard ids.insert(id).inserted else { return }
        UserDefaults.standard.set(ids.map { NSNumber(value: $0) }, forKey: Self.qualityUnavailableKey(quality))
    }

    private func qualityUnavailable(_ q: AudioQuality) -> Set<Int64> {
        // Oublié tous les mois : Deezer complète son catalogue. Avant, un titre noté une fois n'était plus jamais proposé.
        let now = Date().timeIntervalSince1970
        if now - UserDefaults.standard.double(forKey: "qualityUnavailableSince") > 30 * 24 * 3600 {
            forgetUnavailableQualities()
            UserDefaults.standard.set(now, forKey: "qualityUnavailableSince")
        }
        let saved = UserDefaults.standard.array(forKey: Self.qualityUnavailableKey(q)) as? [NSNumber] ?? []
        return Set(saved.map(\.int64Value))
    }

    private func forgetUnavailableQualities() {
        for quality in [AudioQuality.flac, .mp3High, .mp3Low] {
            UserDefaults.standard.removeObject(forKey: Self.qualityUnavailableKey(quality))
        }
    }

    private static func qualityUnavailableKey(_ q: AudioQuality) -> String { "qualityUnavailable-\(raw(q))" }

    /// Qualité telle que le cœur la note sur les titres (`format_label`).
    private static func label(_ q: AudioQuality) -> String {
        switch q {
        case .flac: "FLAC"
        case .mp3High: "MP3 320"
        case .mp3Low: "MP3 128"
        }
    }

    func setDownloadQuality(_ q: AudioQuality) {
        downloadQuality = q
        UserDefaults.standard.set(Player.raw(q), forKey: "downloadQuality")
        core?.setDownloadQuality(quality: q)
        BackgroundDownloadManager.shared.downloadQualityChanged()
    }

    func download(_ detail: Detail) {
        guard core != nil, loggedIn == true, !loggingOut, !detail.tracks.isEmpty else { return }
        let stops = downloadStops
        // Dans la file des modifications : passe après une suppression de cette collection demandée juste avant.
        editDownloads {
            // Déconnexion commencée entre-temps : avant, la collection était enregistrée et téléchargée pour le compte suivant.
            guard self.loggedIn == true, !self.loggingOut else { return }
            do {
                let missing = try await self.storeDownloadCollection(detail)
                if missing.isEmpty {
                    self.showToast(tr("%@ est disponible hors ligne", self.shownTitle(kind: detail.kind, detail.title)))
                } else if stops != self.downloadStops {
                    // « Tout arrêter » pendant la préparation : ses titres aussi. Avant, ils partaient quand même juste après.
                    self.skipDownloads(missing.map(\.id))
                } else {
                    self.download(missing)
                }
            } catch { self.message = self.describe(error) }
        }
    }

    /// « Télécharger le reste » : ces titres de la page, ajoutés à la collection s'ils n'y sont pas. Avant, toute la liste de la
    /// page la remplaçait : un titre aimé ou ajouté depuis son ouverture était supprimé du téléphone.
    func downloadRest(_ tracks: [Track], of detail: Detail) {
        guard let core else { return }
        let (kind, id, ids) = (detail.kind, Self.downloadId(kind: detail.kind, id: detail.id), tracks.map(\.id))
        editDownloads {
            guard self.downloadedCollection(kind: kind, id: id) != nil else { return } // supprimée entre-temps
            do {
                try await Task.detached(priority: .userInitiated) {
                    // Titres aimés : chacun est mis en tête ; dans l'ordre inverse, ils gardent celui de la page.
                    for track in kind == "loved" ? ids.reversed() : ids { _ = try core.addDownloadTrackToCollection(kind: kind, id: id, trackId: track) }
                }.value
                self.download(tracks)
            } catch { self.message = self.describe(error) }
        }
    }

    /// `refresh` : listes relues tout de suite (action de l'utilisateur) ; sinon hors du thread principal (synchro au
    /// lancement : une relecture complète par collection, avec un contrôle de fichier par titre téléchargé).
    private func storeDownloadCollection(_ detail: Detail, refresh: Bool = true) async throws -> [Track] {
        guard let core else { return [] }
        let removed = try await core.downloadCollection(detail: detail)
        // Titres sortis de la collection : leur téléchargement en attente ne finit plus en titre téléchargé seul.
        if !removed.isEmpty { BackgroundDownloadManager.shared.cancelLeftCollection(removed) }
        // Relues hors du fil principal : sur le fil principal, l'appui sur « Télécharger » figeait l'app avec une grosse
        // bibliothèque hors ligne (toutes les fiches converties, un contrôle de fichier par titre).
        if refresh { await refreshDownloadsInBackground() } else { scheduleDownloadsRefresh() }
        // Titres pas encore sortis ou retirés : Deezer refuse de les télécharger (ils échouaient à chaque lancement).
        return detail.tracks.filter { !downloadedIds.contains($0.id) && !$0.unavailable }
    }

    /// Change à chaque titre ajouté ou retiré d'une collection téléchargée (cœur, playlist).
    @ObservationIgnored private var collectionEdits = 0

    /// `stops` : `downloadStops` au début de la synchro (voir `syncDownloadedCollections`). Faux : Deezer est injoignable.
    @discardableResult
    private func syncDownloadedCollection(kind: String, id: UInt64, stops: Int? = nil) async -> Bool {
        guard let core, downloadedCollection(kind: kind, id: id) != nil else { return true }
        let stops = stops ?? downloadStops
        let gen = profileGeneration
        let edits = collectionEdits
        let fresh: Detail
        do {
            // Titres qui manquent pour une raison connue (supprimés à la main, en file, en échec) : ils ne font pas relire toute
            // la collection.
            let known = Array(skippedDownloads.union(downloadStates.keys))
            guard let changed = try await core.downloadedChanges(kind: kind, id: id, known: known) else { return true } // inchangée
            fresh = changed
        } catch {
            // Réseau coupé : refaite à son retour, quelle que soit la demande. Avant, des titres ajoutés à une playlist téléchargée
            // attendaient la prochaine ouverture de l'app.
            guard BackgroundDownloadManager.shared.isNetworkError(error) else { return true }
            syncPending = true
            return false
        }
        // Dans la file des modifications, et relue là : une suppression demandée pendant la requête passe avant (avant,
        // la collection supprimée était recréée puis retéléchargée en entier).
        await editDownloads {
            // Profil changé pendant la requête (la réponse peut être celle de l'autre profil), ou collection retirée.
            // Pendant un changement de profil aussi : le cœur range déjà chez le nouveau, avant que `profileGeneration` change.
            // Titre ajouté ou retiré pendant la requête : la liste lue est déjà dépassée (prochaine synchro). Avant, un titre aimé
            // au lancement était aussitôt effacé des téléchargements.
            guard gen == self.profileGeneration, !self.switchingProfile, self.downloadedCollection(kind: kind, id: id) != nil else { return }
            // Refaite au retour dans l'app ou du réseau : la modification peut venir d'une autre collection. Avant, les nouveaux titres de
            // celle-ci attendaient la prochaine ouverture.
            guard edits == self.collectionEdits else {
                self.syncPending = true
                return
            }
            guard let missing = try? await self.storeDownloadCollection(fresh, refresh: false) else { return }
            // Sauf ceux annulés ou supprimés à la main (voir `skippedDownloads`).
            let new = missing.filter { self.downloadStates[$0.id] == nil && !self.skippedDownloads.contains($0.id) }
            guard !new.isEmpty else { return }
            // « Tout arrêter » pendant la synchro : ses titres aussi. Avant, ils partaient quand même juste après.
            if stops == self.downloadStops { self.download(new) } else { self.skipDownloads(new.map(\.id)) }
        }.value
        return true
    }

    /// Synchro arrêtée par le réseau, à refaire.
    @ObservationIgnored private var syncPending = false

    /// Une collection qui échoue (playlist supprimée sur Deezer…) n'empêche pas la synchro des suivantes. Deezer injoignable :
    /// arrêt. Avant, chacune attendait à son tour pour rien, puis plus rien n'était refait avant le lancement suivant.
    private func syncDownloadedCollections() async {
        let (saved, stops, gen) = (downloadCollections, downloadStops, profileGeneration)
        for collection in saved {
            // Autre profil ouvert entre-temps : il a sa propre synchro.
            guard gen == profileGeneration, sessionReady else { return }
            guard await syncDownloadedCollection(kind: collection.kind, id: collection.id, stops: stops) else { return }
        }
    }

    /// Retour du réseau ou dans l'app : la synchro arrêtée par une coupure est refaite.
    private func resumeDownloadsSync() {
        guard syncPending, sessionReady else { return }
        syncPending = false
        Task { await syncDownloadedCollections() }
    }

    /// Ajoute un titre à une collection téléchargée et lance son téléchargement, sans recharger toute la collection.
    /// Hors du fil principal : avec des milliers de titres téléchargés, l'écriture sur le disque et la relecture des
    /// listes figeaient l'écran à chaque cœur (0,05 à 0,3 s).
    /// `many` : relecture regroupée. Avant, 100 titres aimés d'un coup relisaient 100 fois tous les téléchargements.
    private func addDownloadedTrack(kind: String, id: UInt64, track: Track, many: Bool = false) {
        guard let core, downloadedCollection(kind: kind, id: id) != nil else { return }
        let (did, tid, gen) = (Self.downloadId(kind: kind, id: id), track.id, profileGeneration)
        collectionEdits += 1
        editDownloads {
            // Titres aimés (rangés par profil dans le cœur) : profil changé ou en train de changer, le titre irait chez le
            // nouveau. Avant, aimé juste avant un changement de profil, il s'ajoutait à ses titres aimés téléchargés.
            guard kind != "loved" || (gen == self.profileGeneration && !self.switchingProfile) else { return }
            do {
                let added = try await Task.detached(priority: .userInitiated) { try core.addDownloadTrackToCollection(kind: kind, id: did, trackId: tid) }.value
                if many { self.scheduleDownloadsRefresh() } else { await self.refreshDownloadsInBackground() }
                // Collection retirée entre-temps : le titre n'y est pas, il ne doit pas devenir un téléchargement seul.
                guard added else { return }
                // Titre grisé (pas encore sorti, retiré) : Deezer le refuse, et l'échec revenait à chaque lancement. La synchro le
                // prendra à sa sortie.
                if !track.unavailable, !self.downloadedIds.contains(tid), self.downloadStates[tid] == nil { self.download([track]) }
            } catch {
                self.showToast(tr("La copie hors ligne n'a pas pu être actualisée") + " : " + self.describe(error), seconds: 4)
            }
        }
    }

    private func removeDownloadedTracks(kind: String, id: UInt64, trackIds: [Int64], many: Bool = false) {
        guard let core, downloadedCollection(kind: kind, id: id) != nil else { return }
        let (did, gen) = (Self.downloadId(kind: kind, id: id), profileGeneration)
        collectionEdits += 1
        editDownloads {
            guard kind != "loved" || (gen == self.profileGeneration && !self.switchingProfile) else { return } // voir `addDownloadedTrack`
            do {
                let removed = try await Task.detached(priority: .userInitiated) {
                    try core.removeDownloadTracksFromCollection(kind: kind, id: did, trackIds: trackIds)
                }.value
                if !removed.isEmpty { BackgroundDownloadManager.shared.cancelLeftCollection(removed) }
                if many { self.scheduleDownloadsRefresh() } else { await self.refreshDownloadsInBackground() }
            } catch {
                self.showToast(tr("La copie hors ligne n'a pas pu être actualisée") + " : " + self.describe(error), seconds: 4)
            }
        }
    }

    /// Lance une modification des téléchargements après celles en cours.
    @discardableResult
    private func editDownloads(_ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = downloadEdits
        let task = Task { @MainActor in
            await previous?.value
            await work()
        }
        downloadEdits = task
        return task
    }

    /// Page d'un genre (voir `GenreView`) ; `nil` si Deezer ne répond pas.
    func genrePage(_ path: String) async -> GenreContent? {
        guard let core else { return nil }
        return try? await core.genrePage(path: path)
    }

    /// Confirmation en attente : télécharger ou supprimer une collection (voir `toggleDownload(_ card:)`).
    var downloadAsk: DownloadAsk?

    /// « 12 titres à télécharger, environ 480 Mo. 3 titres déjà sur ce téléphone. » Taille estimée d'après la durée des
    /// titres et la qualité des téléchargements (Deezer ne donne pas la taille des fichiers avec la liste des titres).
    func downloadEstimate(_ tracks: [Track]) -> String {
        // Retirés mais téléchargés : comptés parmi ceux déjà sur le téléphone (voir `blocked`).
        let wanted = tracks.filter { !blocked($0) }
        let missing = wanted.filter { !downloadedIds.contains($0.id) }
        let have = wanted.count - missing.count
        guard !missing.isEmpty else { return tr("Tout est déjà sur ce téléphone.") }
        // Octets par seconde de musique : FLAC environ 920 kbit/s en moyenne, MP3 320 et 128 kbit/s.
        let perSecond: Double = switch downloadQuality {
        case .flac: 115_000
        case .mp3High: 40_000
        case .mp3Low: 16_000
        }
        let bytes = Int64(Double(missing.reduce(0) { $0 + Int($1.durationS) }) * perSecond)
        let size = fileSize(bytes)
        var text = missing.count == 1 ? tr("1 titre à télécharger, environ %@.", size)
            : tr("%@ titres à télécharger, environ %@.", number(missing.count), size)
        if have > 0 {
            text += " " + (have == 1 ? tr("1 titre déjà sur ce téléphone.") : tr("%@ titres déjà sur ce téléphone.", number(have)))
        }
        return text
    }

    /// « Partager » : le lien deezer.com copié directement (avant, la feuille de partage d'iOS).
    /// Lien de la playlist des titres aimés sur Deezer (connue une fois la session ouverte).
    var lovedLink: URL? { account.flatMap { deezerLink(kind: "playlist", id: $0.lovedPlaylistId) } }

    func copyLink(_ url: URL) {
        UIPasteboard.general.string = url.absoluteString
        showToast(tr("Lien copié"))
    }

    // MARK: Albums et artistes favoris (cœur de leur page)

    /// Liste de la Bibliothèque qui contient les favoris de ce type : 1 = albums, 2 = artistes.
    private func favoriteTab(_ kind: String) -> Int? {
        kind == "album" ? 1 : kind == "artist" ? 2 : nil
    }

    func isFavorite(_ card: Card) -> Bool {
        guard let tab = favoriteTab(card.kind) else { return false }
        return library[tab]?.contains { $0.id == card.id } ?? false
    }

    /// Liste des favoris de ce type lue si besoin (pour savoir si le cœur est plein).
    func loadFavorites(_ kind: String) async {
        if let tab = favoriteTab(kind) { await loadLibrary(tab, force: false) }
    }

    /// Envoi en cours par album ou artiste : les suivants attendent (ajouter puis retirer vite arrivent dans cet ordre).
    @ObservationIgnored private var favoriteTasks: [String: Task<Void, Never>] = [:]

    /// Ce que Deezer a vraiment pour un cœur (album, artiste ou titre) dont un envoi est en cours, et le nombre d'envois. Un
    /// échec remet cet état. Avant, il remettait l'inverse de son appui : deux appuis rapides refusés tous les deux (réseau
    /// coupé) laissaient un cœur plein sur un album jamais ajouté.
    @ObservationIgnored private var heartsSent: [String: (real: Bool, pending: Int)] = [:]

    private func heartSending(_ key: String, now: Bool) {
        heartsSent[key] = (heartsSent[key]?.real ?? now, (heartsSent[key]?.pending ?? 0) + 1)
    }

    /// Envoi terminé (`accepted` : l'état accepté par Deezer, `nil` s'il a refusé). Rend l'état à remettre à l'écran, seulement
    /// si c'est le dernier envoi et qu'il a été refusé.
    private func heartSent(_ key: String, accepted: Bool?) -> Bool? {
        guard var heart = heartsSent[key] else { return nil }
        heart.pending -= 1
        if let accepted { heart.real = accepted }
        heartsSent[key] = heart.pending > 0 ? heart : nil
        return heart.pending == 0 && accepted == nil ? heart.real : nil
    }

    /// Ajoute ou retire des favoris, tout de suite à l'écran ; remis comme avant si Deezer refuse.
    func setFavorite(_ card: Card, _ on: Bool) {
        guard let core, let tab = favoriteTab(card.kind) else { return }
        let gen = profileGeneration
        // Liste pas encore lue (réseau, chargement en cours) : pas touchée ici, elle est relue après l'envoi. Avant, elle
        // devenait une liste d'un seul élément, et la page Albums ou Artistes n'affichait plus que lui. Copie affichée pendant que
        // la liste arrive : relue aussi. Avant, la réponse, partie avant l'ajout, éteignait le cœur.
        let known = library[tab] != nil && inFlight["library\(tab)#\(gen)"] == nil
        let key = "\(card.kind)|\(card.id)"
        let heart = "\(gen)|\(key)" // par profil
        heartSending(heart, now: library[tab]?.contains { $0.id == card.id } ?? !on)
        if let list = library[tab] { library[tab] = Self.favorites(list, card, on) }
        let previous = favoriteTasks[key]
        favoriteTasks[key] = Task {
            // Envois dans l'ordre des appuis : avant, un ajout puis un retrait rapides pouvaient arriver à l'envers chez
            // Deezer (album gardé en favori, cœur vide).
            await previous?.value
            do {
                // Autre profil ouvert pendant l'attente de l'envoi d'avant : celui-ci irait chez lui.
                guard gen == profileGeneration else { throw CancellationError() }
                try await core.setFavorite(kind: card.kind, id: card.id, on: on)
                _ = heartSent(heart, accepted: on)
                guard gen == profileGeneration else { return }
                // Autre appui sur ce cœur en route : c'est lui qui décide, la liste relue maintenant remettrait celui-ci.
                if !known, heartsSent[heart] == nil { await loadLibrary(tab, force: true) }
                showToast(on ? tr("Ajouté à ta bibliothèque") : tr("Retiré de ta bibliothèque"))
            } catch {
                // Autre profil ouvert entre-temps : sa liste n'est pas touchée. Un appui plus récent décide seul.
                guard let real = heartSent(heart, accepted: nil), gen == profileGeneration else { return }
                // Seule cette carte est remise comme avant, dans la liste du moment. Avant, toute la liste d'avant l'appui
                // revenait : un autre album aimé entre-temps, ou une liste relue pendant l'envoi, disparaissaient.
                if let list = library[tab] { library[tab] = Self.favorites(list, card, real) }
                showToast(describe(error), seconds: 4)
            }
        }
    }

    /// La liste avec la carte en tête (`on`) ou sans elle.
    private static func favorites(_ list: [Card], _ card: Card, _ on: Bool) -> [Card] {
        let others = list.filter { $0.id != card.id }
        return on ? [card] + others : others
    }

    func downloadedCollection(kind: String, id: UInt64) -> DownloadCollection? {
        let id = Self.downloadId(kind: kind, id: id)
        return downloadCollections.first { $0.kind == kind && $0.id == id }
    }

    /// Collections dont la liste des titres est en train d'arriver de Deezer (« Télécharger la playlist » depuis une carte).
    private(set) var preparingDownloads: Set<String> = []

    private static func preparingKey(kind: String, id: UInt64) -> String {
        "\(kind):\(downloadId(kind: kind, id: id))"
    }

    func isPreparingDownload(_ card: Card) -> Bool {
        preparingDownloads.contains(Self.preparingKey(kind: card.kind, id: card.id))
    }

    /// Télécharger ou supprimer une collection depuis le menu d'une carte : toujours après confirmation (`downloadAsk`, avec
    /// la place que ça prendra). Avant, l'appui lançait ou supprimait tout de suite.
    func toggleDownload(_ card: Card) {
        if let collection = downloadedCollection(kind: card.kind, id: card.id) {
            downloadAsk = DownloadAsk(remove: true, title: shownTitle(kind: card.kind, card.title)) { [weak self] in self?.removeDownloadCollection(collection) }
            return
        }
        let key = Self.preparingKey(kind: card.kind, id: card.id)
        // Déjà demandé : un second appui pendant la préparation ne relance rien.
        guard let route = Route(card), !preparingDownloads.contains(key) else { return }
        preparingDownloads.insert(key)
        // Réponse immédiate à l'appui : la liste des titres peut mettre une ou deux secondes à arriver.
        showToast(tr("Préparation du téléchargement…"), seconds: 10)
        Task {
            defer { preparingDownloads.remove(key) }
            if let detail = await detail(route, force: false), !detail.offline {
                toast = nil // « Préparation… » restait affiché 10 s, même après « Annuler »
                downloadAsk = DownloadAsk(remove: false, title: shownTitle(kind: detail.kind, detail.title), estimate: downloadEstimate(detail.tracks)) { [weak self] in
                    self?.download(detail)
                }
            } else {
                showToast(failureReason ?? tr("Impossible de charger cette collection"), seconds: 4)
            }
        }
    }

    /// Titres dont le téléchargement a été annulé ou supprimé à la main : la synchro des playlists et albums téléchargés
    /// (à chaque ouverture de session) ne les relance pas. Un téléchargement redemandé par l'utilisateur les en retire.
    @ObservationIgnored private var skippedDownloads: Set<Int64> =
        Set((UserDefaults.standard.array(forKey: "skippedDownloads") as? [NSNumber] ?? []).map(\.int64Value))

    private func skipDownloads(_ ids: [Int64]) {
        guard !ids.isEmpty else { return }
        skippedDownloads.formUnion(ids)
        saveSkippedDownloads()
    }

    private func saveSkippedDownloads() {
        if skippedDownloads.isEmpty {
            UserDefaults.standard.removeObject(forKey: "skippedDownloads")
        } else {
            UserDefaults.standard.set(skippedDownloads.map { NSNumber(value: $0) }, forKey: "skippedDownloads")
        }
    }

    /// `alone` : « Télécharger » sur un titre (gardé même si une collection qui le contient est supprimée).
    func download(_ tracks: [Track], alone: Bool = false) {
        // Compte fermé (synchro encore en route pendant la déconnexion) : rien n'est ajouté pour le compte suivant.
        guard core != nil, loggedIn == true, !loggingOut, !tracks.isEmpty else { return }
        // Redemandés par l'utilisateur : de nouveau suivis par la synchro.
        let ids = tracks.map(\.id)
        if !skippedDownloads.isDisjoint(with: ids) {
            skippedDownloads.subtract(ids)
            saveSkippedDownloads()
        }
        // Déjà téléchargés : écartés, sauf une mise à jour de la qualité en échec (« Réessayer »). Avant, elle ne pouvait
        // plus être relancée.
        let accepted = BackgroundDownloadManager.shared.enqueue(tracks.filter {
            !downloadedIds.contains($0.id) || downloadStates[$0.id]?.state == .failed
        }, alone: alone)
        // Attendus grâce à une playlist ou un album : gardés maintenant pour eux-mêmes. Avant, ils partaient avec sa suppression. Pas ceux
        // déjà téléchargés : « Tout » puis « Télécharger » pour les quelques qui manquent gardait toute la playlist après sa suppression.
        let waiting = ids.filter { !downloadedIds.contains($0) }
        if alone, !waiting.isEmpty, let core {
            editDownloads {
                let changed = await Task.detached(priority: .userInitiated) { (try? core.pinDownloads(ids: waiting)) ?? false }.value
                if changed { await self.refreshDownloadsInBackground() }
            }
        }
        var nextTracks = downloadTracks
        var nextStates = downloadStates
        for track in accepted {
            nextTracks[track.id] = track
            nextStates[track.id] = DownloadUpdate(id: track.id, state: .queued, progress: 0, error: nil)
        }
        downloadTracks = nextTracks
        downloadStates = nextStates
        syncDownloadRows(accepted.map(\.id))
        let count = accepted.count
        showToast(count == 0 ? tr("Déjà téléchargé ou en cours")
            : waitingForWifi ?? (count == 1 ? tr("1 téléchargement ajouté") : tr("%@ téléchargements ajoutés", "\(count)")),
                  seconds: waitingForWifi == nil ? 2 : 4)
    }

    /// Ordre de la file de téléchargement (pour l'écran Téléchargements).
    var downloadQueueOrder: [Int64] { BackgroundDownloadManager.shared.queueOrder }

    func cancelDownload(_ id: Int64) {
        // Annulé à la main : pas relancé par la synchro. Sauf un titre déjà téléchargé (mise à jour de la qualité
        // annulée) : il reste téléchargé, et la synchro de sa playlist doit continuer à le garder.
        if !downloadedIds.contains(id) { skipDownloads([id]) }
        BackgroundDownloadManager.shared.cancel(id)
    }

    /// Change à chaque « Tout arrêter » (voir `download`).
    @ObservationIgnored private var downloadStops = 0

    func cancelAllDownloads() {
        downloadStops += 1
        // « Tout arrêter » : rien n'est relancé tout seul (titres déjà téléchargés en mise à jour : gardés, voir plus haut).
        skipDownloads(BackgroundDownloadManager.shared.queueOrder.filter { !downloadedIds.contains($0) })
        BackgroundDownloadManager.shared.stopAll()
        showToast(tr("Téléchargements arrêtés"))
    }

    /// Retire de la liste les téléchargements en échec.
    func clearFailedDownloads() {
        skipDownloads(downloadStates.filter { $0.value.state == .failed && !downloadedIds.contains($0.key) }.map(\.key)) // retirés à la main
        BackgroundDownloadManager.shared.clearFailed()
    }

    func removeDownload(_ id: Int64) { removeDownloads([id]) }

    func removeDownloads(_ ids: [Int64]) {
        guard let core else { return }
        skipDownloads(ids) // supprimés à la main : pas retéléchargés par la synchro de leur playlist ou de leur album
        BackgroundDownloadManager.shared.cancel(ids)
        // Hors du fil principal (fichiers supprimés, liste réécrite sur le disque) : plus de gel.
        editDownloads {
            do {
                try await Task.detached(priority: .userInitiated) { try core.removeDownloads(ids: ids) }.value
                self.forgetOfflineDetails()
                await self.refreshDownloadsInBackground()
                // File arrêtée faute de place : elle repart. Avant, seulement au retour dans l'app.
                BackgroundDownloadManager.shared.resumeAfterStorageFull()
            } catch { self.message = self.describe(error) }
        }
    }

    /// Fichiers supprimés hors du thread principal : des centaines de titres figeaient l'app quelques secondes.
    /// La tâche rendue finit une fois les fichiers supprimés et les listes relues.
    @discardableResult
    func removeDownloadCollection(_ collection: DownloadCollection) -> Task<Void, Never>? {
        guard let core else { return nil }
        let (kind, id) = (collection.kind, collection.id)
        // Dans la file des modifications : un titre aimé juste avant n'y est plus ajouté après coup.
        return editDownloads {
            do {
                let ids = try await Task.detached(priority: .userInitiated) { try core.removeDownloadCollection(kind: kind, id: id) }.value
                BackgroundDownloadManager.shared.cancelLeftCollection(ids)
                // Copies hors ligne gardées en mémoire : elles montraient encore la collection supprimée.
                self.forgetOfflineDetails()
                await self.refreshDownloadsInBackground()
                self.showToast(tr("%@ supprimé des téléchargements", self.shownTitle(kind: collection.kind, collection.title)))
                BackgroundDownloadManager.shared.resumeAfterStorageFull() // voir `removeDownloads`
            } catch { self.message = self.describe(error) }
        }
    }

    func clearDownloads() {
        guard let core else { return }
        BackgroundDownloadManager.shared.stopAll()
        editDownloads {
            do {
                // Téléchargements ajoutés à la file par une modification encore en cours à l'appui : arrêtés aussi, comme à la
                // déconnexion. Avant, une playlist en préparation continuait de se télécharger après « Tout effacer ».
                BackgroundDownloadManager.shared.stopAll()
                // Tous les fichiers supprimés : hors du thread principal (l'app restait figée avec une grosse bibliothèque).
                try await Task.detached(priority: .userInitiated) { try core.clearDownloads() }.value
                self.downloadStates = [:]
                self.downloadTracks = [:]
                // Copies hors ligne gardées en mémoire : sans réseau, elles restaient servies et la lecture échouait.
                self.forgetOfflineDetails()
                await self.refreshDownloadsInBackground()
                self.showToast(tr("Téléchargements effacés"))
            } catch { self.message = self.describe(error) }
        }
    }

    /// `upgrades` : mises à jour de la qualité, en file bien que déjà téléchargées. Avant, elles disparaissaient de la page
    /// Téléchargements après une relance (ni nom, ni compteur, ni « Tout arrêter ») tout en continuant en fond.
    func restoreDownloadQueue(_ tracks: [Track], upgrades: Set<Int64>) {
        var nextTracks = downloadTracks
        var nextStates = downloadStates
        for track in tracks where !downloadedIds.contains(track.id) || upgrades.contains(track.id) {
            nextTracks[track.id] = track
            nextStates[track.id] = DownloadUpdate(id: track.id, state: .queued, progress: 0, error: nil)
        }
        downloadTracks = nextTracks
        downloadStates = nextStates
        syncDownloadRows(tracks.map(\.id))
    }

    func downloadUpdated(_ update: DownloadUpdate) {
        downloadStates[update.id] = update
        syncDownloadRows([update.id])
    }

    func downloadCompleted(_ track: Track) {
        downloadStates[track.id] = nil
        downloadTracks[track.id] = nil
        downloadedIds.insert(track.id)
        syncDownloadRows([track.id])
        scheduleDownloadsRefresh()
    }

    func downloadCancelled(_ id: Int64) {
        downloadStates[id] = nil
        downloadTracks[id] = nil
        syncDownloadRows([id])
    }

    func downloadsStopped(_ ids: [Int64]) {
        var nextTracks = downloadTracks
        var nextStates = downloadStates
        for id in ids {
            nextTracks[id] = nil
            nextStates[id] = nil
        }
        downloadTracks = nextTracks
        downloadStates = nextStates
        syncDownloadRows(ids)
    }

    func downloadQueuePersistenceFailed() {
        showToast(tr("La file de téléchargement n'a pas pu être enregistrée"), seconds: 4)
    }

    func observeDownloads(_ status: TrackDownloadStatus, for id: Int64) {
        // Ligne passée à un autre titre : elle ne suit plus l'ancien. Sinon, chaque changement de l'ancien titre
        // (progression, fin, suppression) s'affichait sur cette ligne à la place de l'état du nouveau.
        if let old = status.id, old != id, let previous = downloadRows[old] {
            let others = previous.filter { $0.value != nil && $0.value !== status }
            downloadRows[old] = others.isEmpty ? nil : others
        }
        if status.id != id { status.id = id }
        var rows = (downloadRows[id] ?? []).filter { $0.value != nil && $0.value !== status }
        rows.append(WeakTrackDownloadStatus(status))
        downloadRows[id] = rows
        syncDownloadRows([id])
    }

    private func syncDownloadRows(_ ids: [Int64]? = nil) {
        for id in ids ?? Array(downloadRows.keys) {
            let alive = (downloadRows[id] ?? []).compactMap(\.value)
            guard !alive.isEmpty else {
                downloadRows[id] = nil
                continue
            }
            if alive.count != downloadRows[id]?.count { downloadRows[id] = alive.map(WeakTrackDownloadStatus.init) }
            let update = downloadStates[id]
            let downloaded = downloadedIds.contains(id), cover = savedCovers[id], liked = lovedIds.contains(id)
            for status in alive {
                if status.update != update { status.update = update }
                if status.downloaded != downloaded { status.downloaded = downloaded }
                if status.cover != cover { status.cover = cover }
                if status.liked != liked { status.liked = liked }
            }
        }
    }

    /// Après un titre terminé : listes relues hors du thread principal (le cœur convertit tous les titres téléchargés
    /// et vérifie chaque pochette sur le disque), une seule fois pour plusieurs titres qui finissent à la suite.
    /// L'icône « téléchargé » du titre, elle, est déjà à jour (`downloadCompleted`).
    private func scheduleDownloadsRefresh() {
        guard downloadsRefreshTask == nil, let core else { return }
        let version = downloadsVersion
        // Écran éteint : personne ne les regarde, relues bien moins souvent (et tout de suite au retour dans l'app).
        let delay: Duration = UIApplication.shared.applicationState == .background ? .seconds(15) : .milliseconds(800)
        downloadsRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            // Libéré avant la lecture : un titre qui finit pendant celle-ci programme une nouvelle relecture (avant, il
            // était ignoré, et cette lecture plus ancienne le faisait disparaître de la liste).
            self?.downloadsRefreshTask = nil
            let lists = await Task.detached(priority: .utility) {
                (Set(core.downloadedIds()), core.standaloneDownloads(), core.downloadCollections(), core.savedCovers())
            }.value
            guard !Task.isCancelled, let self, version == self.downloadsVersion else { return }
            if self.downloadedIds != lists.0 { self.downloadedIds = lists.0 }
            if self.savedCovers != lists.3 { self.savedCovers = lists.3 }
            if !Self.sameDownloads(self.downloads, lists.1) { self.downloads = lists.1 }
            if !Self.sameCollections(self.downloadCollections, lists.2) { self.downloadCollections = lists.2 }
            self.refreshDownloadBytes()
            self.syncDownloadRows()
        }
    }

    /// Comme `refreshDownloads`, avec les listes lues hors du fil principal.
    func refreshDownloadsInBackground() async {
        guard let core else { return }
        cancelBackgroundDownloadsRefresh()
        let version = downloadsVersion
        let lists = await Task.detached(priority: .userInitiated) {
            (Set(core.downloadedIds()), core.standaloneDownloads(), core.downloadCollections(), core.savedCovers())
        }.value
        guard version == downloadsVersion else { return } // une lecture plus récente a eu lieu entre-temps
        if downloadedIds != lists.0 { downloadedIds = lists.0 }
        if savedCovers != lists.3 { savedCovers = lists.3 }
        if !Self.sameDownloads(downloads, lists.1) { downloads = lists.1 }
        if !Self.sameCollections(downloadCollections, lists.2) { downloadCollections = lists.2 }
        refreshDownloadBytes()
        syncDownloadRows()
    }

    /// Listes relues identiques à celles affichées : pas réaffectées. Avant, la page Téléchargements était refaite à chaque
    /// titre terminé, même sans aucun changement.
    private static func sameDownloads(_ a: [Track], _ b: [Track]) -> Bool {
        a.elementsEqual(b) {
            sameTrack($0, $1) && $0.addedAt == $1.addedAt && $0.releaseDate == $1.releaseDate
                && $0.unavailable == $1.unavailable && $0.disk == $1.disk
        }
    }

    private static func sameCollections(_ a: [DownloadCollection], _ b: [DownloadCollection]) -> Bool {
        a.elementsEqual(b) {
            $0.key == $1.key && $0.kind == $1.kind && $0.id == $1.id && $0.owned == $1.owned && $0.title == $1.title
                && $0.subtitle == $1.subtitle && $0.coverUrl == $1.coverUrl && $0.downloaded == $1.downloaded && $0.total == $1.total
        }
    }

    private func cancelBackgroundDownloadsRefresh() {
        downloadsVersion &+= 1
        downloadsRefreshTask?.cancel()
        downloadsRefreshTask = nil
    }

    /// Taille occupée : calculée hors du thread principal (le cœur parcourt tout le dossier des téléchargements).
    /// Un seul parcours à la fois : demandé pendant un parcours, il est refait une fois celui-ci fini (avant, chaque
    /// titre terminé lançait un parcours complet de plus, en parallèle des précédents).
    private func refreshDownloadBytes() {
        guard let core else { return }
        guard bytesTask == nil else { bytesAgain = true; return }
        bytesTask = Task { [weak self] in
            let bytes = await Task.detached(priority: .utility) { core.downloadBytes() }.value
            guard !Task.isCancelled, let self else { return } // annulé (déconnexion) : `bytesTask` déjà remis à zéro
            self.bytesTask = nil
            if self.downloadBytes != bytes { self.downloadBytes = bytes }
            if self.bytesAgain {
                self.bytesAgain = false
                self.refreshDownloadBytes()
            }
        }
    }

    /// Titre dont les crédits sont affichés (feuille ouverte par-dessus l'app).
    var creditsTrack: Track?

    func credits(_ track: Track) async -> Credits? {
        guard let core else { return nil }
        return try? await core.credits(id: track.id, albumId: track.albumId)
    }

    /// Titres aimés affichés sur l'accueil (sinon ils sont dans la bibliothèque).
    private(set) var lovedOnHome = UserDefaults.standard.object(forKey: "lovedOnHome") as? Bool ?? true

    func setLovedOnHome(_ on: Bool) {
        lovedOnHome = on
        UserDefaults.standard.set(on, forKey: "lovedOnHome")
        showToast(on ? tr("%@ affichés sur l'accueil", lovedTitle) : tr("%@ déplacés dans la bibliothèque", lovedTitle))
    }

    /// Nom des titres aimés, choisi sur ce téléphone (rien n'est envoyé à Deezer). Utilisé partout où ils apparaissent.
    /// Nom choisi sur ce téléphone ; sinon celui d'origine, dans la langue de l'app.
    private var customLovedTitle = UserDefaults.standard.string(forKey: "lovedTitle")
    var lovedTitle: String { customLovedTitle ?? tr(Player.defaultLovedTitle) }
    static let defaultLovedTitle = "Titres aimés"
    /// Fenêtre « Renommer » ouverte.
    var renamingLoved = false

    func setLovedTitle(_ name: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = String(clean.prefix(60))
        if title.isEmpty || title == Player.defaultLovedTitle || title == tr(Player.defaultLovedTitle) {
            customLovedTitle = nil
            UserDefaults.standard.removeObject(forKey: "lovedTitle")
        } else {
            customLovedTitle = title
            UserDefaults.standard.set(title, forKey: "lovedTitle")
        }
    }

    /// Nom de la page MP3, choisi sur ce téléphone (rien n'est envoyé à Deezer).
    private var customMp3Title = UserDefaults.standard.string(forKey: "mp3Title")
    var mp3Title: String { customMp3Title ?? "MP3" }
    /// Fenêtre « Renommer » de la page MP3 ouverte.
    var renamingMp3 = false

    func setMp3Title(_ name: String) {
        let title = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        customMp3Title = title.isEmpty || title == "MP3" ? nil : title
        if let customMp3Title {
            UserDefaults.standard.set(customMp3Title, forKey: "mp3Title")
        } else {
            UserDefaults.standard.removeObject(forKey: "mp3Title")
        }
    }

    /// Page MP3 vue comme une carte (menus de pochette et d'épingle).
    var mp3MenuCard: Card { Card(kind: "mp3", id: 0, title: mp3Title, subtitle: "", coverUrl: nil, owned: false, key: "") }

    /// Ordre des playlists de la Bibliothèque, choisi dans « Réorganiser les playlists » (identifiants des lignes).
    private(set) var libraryOrder: [String] = UserDefaults.standard.stringArray(forKey: "libraryOrder") ?? []

    func setLibraryOrder(_ ids: [String]) {
        // Lignes cachées en ce moment (Flow ou Titres aimés sur l'accueil, page MP3 épinglée) : gardées à leur place,
        // sinon elles revenaient en tête une fois de retour dans la Bibliothèque.
        var merged = ids
        for (i, id) in libraryOrder.enumerated() where !ids.contains(id) {
            merged.insert(id, at: min(i, merged.count))
        }
        libraryOrder = merged
        UserDefaults.standard.set(merged, forKey: "libraryOrder")
    }

    /// Titres aimés vus comme une carte (menus de pochette et de téléchargement).
    var lovedMenuCard: Card { Card(kind: "loved", id: 0, title: lovedTitle, subtitle: "", coverUrl: nil, owned: true, key: "") }
    /// Flow vu comme une carte (menu de pochette).
    static let flowCard = Card(kind: "flow", id: 0, title: "Flow", subtitle: "", coverUrl: nil, owned: false, key: "")
    /// Pochette de Flow choisie sur ce téléphone (nil : la vague sur la couleur du thème).
    var flowCover: String? { customCovers["flow"] }

    /// Ordre des éléments du haut de l'accueil (Flow, Titres aimés, épinglés), réglé en les faisant glisser.
    private(set) var homeOrder: [String] = UserDefaults.standard.stringArray(forKey: "homeOrder") ?? []

    var homeItems: [HomeItem] {
        var all: [HomeItem] = []
        if flowOnHome { all.append(.flow) }
        if lovedOnHome { all.append(.loved) }
        // Podcast épinglé, option éteinte : pas affiché (gardé pour quand elle sera rallumée).
        all += pins.filter { podcastsOn || $0.kind != "podcast" }.map { .pin($0) }
        let rank = Dictionary(homeOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        // Éléments jamais déplacés : après les autres, dans leur ordre naturel.
        return all.enumerated()
            .sorted { (rank[$0.element.id] ?? 10_000 + $0.offset) < (rank[$1.element.id] ?? 10_000 + $1.offset) }
            .map { $0.element }
    }

    /// Nouvel ordre complet (écran « Réorganiser l'accueil »). Éléments absents de l'écran (Flow ou Titres aimés dans la
    /// Bibliothèque, épinglés d'un autre profil) : gardés à leur place, comme pour la Bibliothèque (voir `setLibraryOrder`).
    /// Avant, ils perdaient leur rang : Flow remis sur l'accueil arrivait en dernier.
    func setHomeOrder(_ ids: [String]) {
        var merged = ids
        for (i, id) in homeOrder.enumerated() where !ids.contains(id) {
            merged.insert(id, at: min(i, merged.count))
        }
        saveHomeOrder(merged)
    }

    /// Épinglé retiré : il quitte l'ordre (pas par `setHomeOrder`, qui le remettrait à sa place).
    private func forgetHomeItem(_ id: String) {
        if homeOrder.contains(id) { saveHomeOrder(homeOrder.filter { $0 != id }) }
    }

    private func saveHomeOrder(_ ids: [String]) {
        homeOrder = ids
        UserDefaults.standard.set(ids, forKey: "homeOrder")
    }

    /// Flow affiché sur l'accueil (sinon il est dans la bibliothèque).
    private(set) var flowOnHome = UserDefaults.standard.object(forKey: "flowOnHome") as? Bool ?? true

    func setFlowOnHome(_ on: Bool) {
        flowOnHome = on
        UserDefaults.standard.set(on, forKey: "flowOnHome")
        showToast(on ? tr("Flow affiché sur l'accueil") : tr("Flow déplacé dans la bibliothèque"))
    }

    /// Paroles déjà demandées (30 titres au plus) et titres sans paroles sur Deezer.
    @ObservationIgnored private var lyricsCache: [LyricsKey: Lyrics] = [:]
    /// Titres sans paroles et l'heure de la réponse : redemandés après 30 min (Deezer en ajoute ; l'app peut rester
    /// ouverte des jours). Avant : plus jamais redemandés tant que l'app restait ouverte.
    @ObservationIgnored private var noLyrics: [LyricsKey: Date] = [:]

    /// Mêmes noms que le cœur (`Lyrics.source`).
    enum LyricsSource: String, CaseIterable {
        case deezer, lrclib, genius

        var name: String {
            switch self {
            case .deezer: "Deezer"
            case .lrclib: "LRCLIB"
            case .genius: "Genius"
            }
        }
    }

    /// Paroles gardées par titre et par source : changer de source n'affiche jamais celles de l'autre, et y revenir est
    /// immédiat.
    private struct LyricsKey: Hashable {
        let id: Int64
        let source: LyricsSource?
    }

    /// Source choisie pour un titre (appui long sur le bouton Paroles), tant que l'app reste ouverte. Sans choix : la
    /// première source allumée qui en a, dans l'ordre du réglage (`lyricsSources`).
    private(set) var chosenLyrics: [Int64: LyricsSource] = [:]
    /// Titres affichés sans choix : la source de leurs paroles, cochée dans le menu.
    private var backupShown: [Int64: LyricsSource] = [:]

    func lyricsSource(_ id: Int64) -> LyricsSource {
        chosenLyrics[id] ?? backupShown[id] ?? lyricsSources.first ?? .deezer
    }

    /// Change quand la source déjà choisie, sans paroles, est choisie à nouveau : avant, rien n'était redemandé.
    private(set) var lyricsRetry = 0

    func chooseLyrics(_ source: LyricsSource, for id: Int64) {
        // Demandé exprès : réessayé même si la réponse d'avant était vide.
        if noLyrics.removeValue(forKey: LyricsKey(id: id, source: source)) != nil { lyricsRetry += 1 }
        chosenLyrics[id] = source
    }

    /// Paroles du titre : celles de la première source allumée qui en a, dans l'ordre du réglage. LRCLIB et Genius : en ligne
    /// seulement, jamais gardées avec les titres téléchargés. `nil` : pas de paroles. Erreur si Deezer ne répond pas (réseau) :
    /// avant, elle passait pour « pas de paroles ».
    func lyrics(_ track: Track) async throws -> Lyrics? {
        guard var found = try await rawLyrics(track) else { return nil }
        // Décalées ici, pas dans la copie gardée : le réglage changé vaut aussitôt, sans rien redemander.
        if found.synced, found.source == LyricsSource.lrclib.rawValue {
            for i in found.lines.indices { found.lines[i].ms = UInt64(max(0, Int64(found.lines[i].ms) + Int64(lrclibShift))) }
        }
        return found
    }

    /// Réglage : décalage des paroles de LRCLIB, en millisecondes (négatif : plus tôt).
    private(set) var lrclibShift = UserDefaults.standard.object(forKey: "lrclibShift") as? Int ?? -100

    func setLrclibShift(_ ms: Int) {
        lrclibShift = ms
        UserDefaults.standard.set(ms, forKey: "lrclibShift")
        lyricsRetry += 1 // titre en cours : ses lignes sont refaites
    }

    private func rawLyrics(_ track: Track) async throws -> Lyrics? {
        // Épisode de podcast : jamais de paroles. Avant, panneau resté ouvert, il partait quand même chez Deezer puis Genius.
        guard !track.isEpisode else { return nil }
        let key = LyricsKey(id: track.id, source: chosenLyrics[track.id])
        if let hit = lyricsCache[key] { return hit }
        // Rafale de suivant / précédent : comme pour le son (voir `skip`), seul le titre où l'on s'arrête est demandé ;
        // l'attente s'interrompt avec le titre. Avant, chaque titre survolé partait chez Deezer, puis Genius.
        if skipTarget != sentTarget { try await Task.sleep(for: .milliseconds(180)) }
        // Déjà demandées (dès l'appui sur Paroles, voir `NowPlayingView.show`) : la même demande est attendue, pas refaite.
        if let running = lyricsLoading[key] { return try await running.value }
        let request = Task { try await loadLyrics(track, key) }
        lyricsLoading[key] = request
        defer { lyricsLoading[key] = nil }
        return try await request.value
    }

    @ObservationIgnored private var lyricsLoading: [LyricsKey: Task<Lyrics?, Error>] = [:]

    private func loadLyrics(_ track: Track, _ key: LyricsKey) async throws -> Lyrics? {
        guard let core, noLyrics[key].map({ Date().timeIntervalSince($0) > 30 * 60 }) ?? true else { return nil }
        var found: Lyrics?
        if let source = key.source {
            found = try await askLyrics(track, from: source, core)
        } else {
            // LRCLIB ou Genius en échec : la source suivante est essayée (celles de Deezer sont peut-être téléchargées), et rien n'est
            // noté : avant, une coupure à ce moment-là valait 30 min sans nouvel essai. Deezer en échec : c'est une erreur.
            let order = lyricsSources
            var failure: Error?
            for source in order where found == nil {
                // Titre passé entre-temps : il n'est pas cherché ailleurs, et rien n'est noté.
                guard source == .deezer || current?.id == track.id else { throw CancellationError() }
                do {
                    found = try await askLyrics(track, from: source, core)
                } catch {
                    if source == .deezer { throw error }
                    failure = error
                }
            }
            // Réglage changé pendant la demande : refaite dans le nouvel ordre, sinon une source retirée s'affichait encore.
            if order != lyricsSources { return try await loadLyrics(track, key) }
            if found == nil, let failure {
                // Sans réseau, ou seule source allumée : une erreur, avec « Réessayer ».
                if networkSignature == "none" || order.count == 1 { throw failure }
                return nil
            }
        }
        guard let lyrics = found else {
            // Durée pas encore arrivée (titre de l'historique) : LRCLIB n'a rien pu comparer, rien n'est noté.
            if latest(track).durationS == 0 { return nil }
            noLyrics[key] = Date()
            // Gardés 30 min seulement : les plus anciens sont oubliés plutôt que de s'accumuler.
            if noLyrics.count > 500 { noLyrics = noLyrics.filter { Date().timeIntervalSince($0.value) < 30 * 60 } }
            return nil
        }
        if lyricsCache.count >= 30 { lyricsCache.removeAll() }
        lyricsCache[key] = lyrics
        // Deezer aussi : avant, une fois affichées en secours, l'autre source restait cochée.
        if key.source == nil { backupShown[key.id] = LyricsSource(rawValue: lyrics.source) }
        return lyrics
    }

    /// Le titre tel qu'il est maintenant : lancé depuis l'historique, sa durée n'arrive qu'après.
    private func latest(_ track: Track) -> Track {
        if let current, current.id == track.id { current } else { track }
    }

    private func askLyrics(_ track: Track, from source: LyricsSource, _ core: Core) async throws -> Lyrics? {
        switch source {
        case .deezer: try await core.lyrics(id: track.id)
        case .lrclib: try await core.lrclibLyrics(title: track.title, artist: track.artist, durationS: latest(track).durationS)
        case .genius: try await core.geniusLyrics(title: track.title, artist: track.artist)
        }
    }

    /// Réglage : toutes les sources, dans l'ordre choisi, et celles éteintes. Au départ, Deezer seul est allumé. « backupLyrics » :
    /// réglage d'avant (« 2e source », « 3e source »), repris s'il avait été touché.
    private(set) var lyricsOrder = Player.savedLyricsOrder()
    private(set) var lyricsOff = Player.savedLyricsOff()
    /// Sources allumées, dans l'ordre.
    var lyricsSources: [LyricsSource] { lyricsOrder.filter { !lyricsOff.contains($0) } }

    private static func savedLyricsOrder() -> [LyricsSource] {
        let settings = UserDefaults.standard
        let saved = settings.stringArray(forKey: "lyricsOrder") ?? (["deezer"] + (settings.stringArray(forKey: "backupLyrics") ?? []))
        let order = saved.compactMap { LyricsSource(rawValue: $0) }
        return order + LyricsSource.allCases.filter { !order.contains($0) }
    }

    private static func savedLyricsOff() -> Set<LyricsSource> {
        let settings = UserDefaults.standard
        if let off = settings.stringArray(forKey: "lyricsOff") { return Set(off.compactMap { LyricsSource(rawValue: $0) }) }
        let on = settings.stringArray(forKey: "backupLyrics") ?? []
        return Set([LyricsSource.lrclib, .genius].filter { !on.contains($0.rawValue) })
    }

    func setLyricsSources(order: [LyricsSource], off: Set<LyricsSource>) {
        let before = lyricsSources
        lyricsOrder = order
        lyricsOff = off
        UserDefaults.standard.set(order.map(\.rawValue), forKey: "lyricsOrder")
        UserDefaults.standard.set(off.map(\.rawValue), forKey: "lyricsOff")
        guard lyricsSources != before else { return } // source éteinte déplacée : rien ne change
        // Tout est redemandé dans le nouvel ordre, le titre en cours aussi ; source retirée : ses paroles ne s'affichent plus.
        backupShown = [:]
        lyricsCache = [:]
        noLyrics = [:]
        lyricsRetry += 1
    }

    /// Un titre plus loin ou plus tôt dans la file, sans la règle « précédent = retour au début »
    /// (glissement sur une pochette : on va toujours sur la voisine affichée).
    func step(_ delta: Int) { skip(delta) }

    /// Historique de recherche (comme sur le bureau).
    private(set) var history: [HistoryEntry] = HistoryEntry.load()

    /// Titre lancé seul depuis les résultats de la recherche : son mix (titres du même style) suit, comme dans l'app
    /// Deezer. Avant, la file reprenait les autres résultats : des titres au nom proche, sans rapport. Appelé une fois la
    /// lecture partie (voir `play`, `thenMix`) : le cœur n'ajoute rien si une autre lecture est partie entre-temps.
    /// « du mix de … » : seulement une fois le mix arrivé. Avant, sans réseau, un titre ajouté ensuite passait pour en venir.
    private func followWithMix(_ id: Int64, _ title: String) {
        guard let core else { return }
        let request = playRequests
        Task {
            do { try await core.followWithMix(id: id) } catch { return }
            if request == playRequests, queueFrom == nil { queueFrom = tr("du mix de %@", title) }
        }
    }

    /// Dernière sortie d'un artiste, sans sa page complète (carte en tête de la recherche) ; `nil` hors ligne.
    func artistLatest(_ id: UInt64) async -> Card? {
        guard sessionReady, let core else { return nil }
        return try? await core.artistLatest(id: id)
    }

    func remember(_ entry: HistoryEntry) {
        history = [entry] + history.filter { $0.key != entry.key }
        if history.count > HistoryEntry.limit { history.removeLast(history.count - HistoryEntry.limit) }
        HistoryEntry.save(history)
    }

    /// Entrée d'historique créée sans image (artiste ouvert depuis le menu d'un titre) : elle prend celle de la page ouverte.
    private func fillHistoryCover(kind: String, id: UInt64, cover: String?) {
        guard let cover, let i = history.firstIndex(where: { $0.kind == .card && $0.card?.kind == kind && $0.card?.id == id && $0.card?.coverUrl == nil }) else { return }
        history[i].card?.coverUrl = cover
        HistoryEntry.save(history)
    }

    func forget(_ entry: HistoryEntry) {
        history.removeAll { $0.key == entry.key }
        HistoryEntry.save(history)
    }

    func clearHistory() {
        history = []
        HistoryEntry.save(history)
    }

    /// Lance un titre de l'historique : sa fiche est redemandée à Deezer si le cœur ne la connaît plus.
    func playHistoryTrack(_ entry: HistoryEntry) {
        guard let core, let id = entry.trackId else { return }
        let before = beforePlay()
        pendingRestore = nil
        endSkipBurst()
        activateOutput()
        current = Track(id: id, title: entry.title ?? "", artist: entry.subtitle ?? "", album: "", durationS: 0, coverUrl: entry.coverUrl,
                        quality: nil, artistId: 0, albumId: 0, addedAt: nil, releaseDate: nil, artists: [])
        isFlow = false
        queueFrom = nil
        startLoading()
        // Épisode de podcast : il reprend où il en était, comme depuis sa page. Avant, relancé d'ici, il repartait de zéro et sa position
        // était remplacée.
        let episode = current?.isEpisode == true
        if let current, episode { resumeEpisodes([current]) }
        let request = playRequests
        waited = (before, id, request, queueGeneration)
        Task {
            do {
                try await core.playById(id: id)
                // Suivi de son mix, comme le même titre touché dans les résultats. Avant, il jouait seul puis tout s'arrêtait.
                // Pas si une autre lecture a été demandée pendant le chargement de sa fiche : le mix irait dans sa file.
                if request == playRequests, !episode { followWithMix(id, entry.title ?? "") }
            } catch {
                playFailed(error, before: before, request: request, showing: id)
            }
        }
    }

    /// Playlists, albums, artistes épinglés sur l'accueil.
    private(set) var pins: [Pin] = Pin.load()
    /// Flow en cours : la file se renouvelle seule, il y a toujours un titre suivant.
    private(set) var isFlow = false
    /// D'où vient la file (« de Jefe »), sans Flow ; `nil` : titre seul, ou page sans nom.
    private var queueFrom: String?
    /// Affiché sous « À suivre », comme Apple Music.
    var queueSource: String? { isFlow ? tr("de %@", "Flow") : queueFrom }

    private func sourceLine(_ from: PlayFrom?) -> String? {
        from.flatMap { $0.title.isEmpty ? nil : tr("de %@", $0.title) }
    }

    var hasNext: Bool { shownIndex + 1 < queue.count || repeatMode == .all || isFlow }
    /// Toujours actif avec un titre : sur le premier de la file, il le relance depuis le début.
    var hasPrevious: Bool { current != nil }

    func isPinned(_ card: Card) -> Bool { pins.contains { $0.matches(card) } }

    func togglePin(_ card: Card) {
        if let i = pins.firstIndex(where: { $0.matches(card) }) {
            let removed = HomeItem.pin(pins[i]).id
            pins.remove(at: i)
            forgetHomeItem(removed)
            showToast(tr("Retiré de l'accueil"))
        } else {
            pins.append(Pin(card))
            showToast(tr("Épinglé sur l'accueil"))
        }
        Pin.save(pins)
    }

    /// Pochette ou nom changés sur Deezer (playlist communautaire qui change d'image…) : l'épinglé suit.
    /// `counts` : nombre de titres des playlists aussi (la Bibliothèque seulement : ailleurs, il est écrit autrement). Avant, il
    /// restait celui du jour où la playlist avait été épinglée.
    private func refreshPins(_ cards: [Card], counts: Bool = false) {
        var changed = false
        for card in cards {
            guard let i = pins.firstIndex(where: { $0.matches(card) }) else { continue }
            let pin = pins[i]
            let cover = card.coverUrl ?? pin.coverUrl
            let subtitle = counts && card.kind == "playlist" ? card.subtitle : pin.subtitle
            guard cover != pin.coverUrl || card.title != pin.title || subtitle != pin.subtitle else { continue }
            pins[i].coverUrl = cover
            pins[i].subtitle = subtitle
            if !card.title.isEmpty { pins[i].title = card.title }
            changed = true
        }
        if changed { Pin.save(pins) }
    }

    /// Recommandations affichées sur l'accueil (réglables dans Réglages).
    private(set) var reco = RecoPrefs.load()
    /// Confirmation discrète en haut de l'écran (pas une alerte à fermer).
    private(set) var toast: String?
    @ObservationIgnored private var toastGeneration = 0
    /// Égaliseur 5 bandes : préréglage choisi (« Désactivé » : son d'origine) et réglages « Personnalisé », gardés sur
    /// le téléphone (un réglage de l'ancien égaliseur 3 bandes est repris par son équivalent).
    private(set) var eqPreset: EqPreset = EqPreset(saved: UserDefaults.standard.string(forKey: "eqPreset") ?? "") ?? .off
    /// Dernier préréglage actif : rallumer l'égaliseur le reprend.
    private(set) var eqLast: EqPreset = EqPreset(saved: UserDefaults.standard.string(forKey: "eqLast") ?? "") ?? .bassBoost
    private(set) var eqCustom: [Double] = {
        let saved = UserDefaults.standard.array(forKey: "eqCustom") as? [Double] ?? []
        switch saved.count {
        case 5: return saved
        case 3: return EqPreset.fromThreeBands(saved)
        default: return [0, 0, 0, 0, 0]
        }
    }()

    /// Gains affichés par les curseurs (ceux du préréglage, ou les réglages perso).
    var eqGains: [Double] { eqPreset.gains ?? eqCustom }

    func setEqPreset(_ preset: EqPreset) {
        eqPreset = preset
        UserDefaults.standard.set(preset.rawValue, forKey: "eqPreset")
        if preset != .off {
            eqLast = preset
            UserDefaults.standard.set(preset.rawValue, forKey: "eqLast")
        }
        applyEq()
    }

    /// Interrupteur : rallumé, l'égaliseur reprend le dernier préréglage utilisé.
    func setEqOn(_ on: Bool) {
        setEqPreset(on ? (eqLast == .off ? .bassBoost : eqLast) : .off)
    }

    /// Flèches : préréglage précédent (-1) ou suivant (+1), en boucle ; « Personnalisé » en fait partie (on y revient
    /// sans toucher un curseur, qui le remplacerait par le préréglage affiché).
    func stepEqPreset(_ delta: Int) {
        let list = EqPreset.named + [.custom]
        let i = list.firstIndex(of: eqPreset) ?? (delta > 0 ? -1 : list.count)
        setEqPreset(list[((i + delta) % list.count + list.count) % list.count])
    }

    /// Une bande (0 = 60 Hz … 4 = 14 kHz), de -12 à +12 dB. Sur un préréglage, ses réglages sont d'abord recopiés dans
    /// « Personnalisé » : on part de ce qu'on entend.
    func setEqBand(_ band: Int, _ db: Double) {
        guard (0..<5).contains(band) else { return }
        if eqPreset != .custom { eqCustom = eqGains }
        eqCustom[band] = min(max(db, -12), 12)
        UserDefaults.standard.set(eqCustom, forKey: "eqCustom")
        if eqPreset == .custom { applyEq() } else { setEqPreset(.custom) }
    }

    /// Fondu enchaîné entre deux titres, en secondes (0 = désactivé), gardé sur le téléphone.
    private(set) var crossfade: Int = min(max(UserDefaults.standard.integer(forKey: "crossfade"), 0), 10)

    func setCrossfade(_ seconds: Int) {
        crossfade = min(max(seconds, 0), 10)
        if crossfade == 0 { UserDefaults.standard.removeObject(forKey: "crossfade") } else { UserDefaults.standard.set(crossfade, forKey: "crossfade") }
        core?.setCrossfade(seconds: UInt32(crossfade))
        if sleepTimer == .trackEnd { scheduleSleep() }
    }

    /// Envoyé au moteur ; il l'applique aussitôt, sans couper le son.
    private func applyEq() {
        core?.setEq(gains: eqGains.map { Float($0) })
    }

    /// Quand relancer la musique toute seule (coupures, écouteurs) : voir `ResumePolicy`.
    @ObservationIgnored private var resumePolicy = ResumePolicy()

    /// Réglage : reprendre la dernière écoute au relancement de l'app (activé par défaut).
    private(set) var resumeOnLaunch = UserDefaults.standard.object(forKey: "resumeOnLaunch") as? Bool ?? true

    func setResumeOnLaunch(_ on: Bool) {
        resumeOnLaunch = on
        UserDefaults.standard.set(on, forKey: "resumeOnLaunch")
        if !on { LastSession.clear() } // plus rien de gardé
        queueUnsaved = true // file effacée avec le reste : réécrite si l'option est rallumée
    }

    /// Dernière écoute retrouvée au lancement, pas encore relancée (voir `LastSession`) : le premier appui la reprend.
    @ObservationIgnored private var pendingRestore: LastSession? {
        didSet { if let pendingRestore { unsentSession = pendingRestore } }
    }
    /// La même, gardée jusqu'à ce que le cœur ait vraiment une file. Avant, « suivant » pendant la reprise (réseau lent) visait
    /// une file encore vide et annulait la reprise : titre affiché, aucun son, et plus rien ne répondait.
    @ObservationIgnored private var unsentSession: LastSession?
    /// La reprise affichée n'a encore que le morceau de file autour du titre : le reste se lit (voir `completeLastSession`).
    @ObservationIgnored private var restoreIsPartial = false
    /// File changée depuis sa dernière écriture (voir `LastSession.saveQueue`).
    @ObservationIgnored private var queueUnsaved = false
    /// Profil chez qui elle a été écrite : un autre ouvert pendant la lecture, elle est réécrite chez lui.
    @ObservationIgnored private var queueProfile: UInt64?
    /// Demande de lecture de cette reprise (voir `playRequests`), pour savoir si c'est bien elle qui est en route.
    @ObservationIgnored private var restoreRequest = 0
    /// Autre lecture (Flow, mix…) demandée à la place de cette reprise, pas encore arrivée : « suivant » et « précédent » n'ont rien
    /// à viser. Avant, ils l'annulaient, et l'ancienne écoute repartait.
    private var restoreReplaced: Bool { pendingRestore == nil && unsentSession != nil && restoreRequest != playRequests }
    /// Sortie audio arrêtée par iOS (appel, redémarrage du service audio) : à rouvrir au prochain appui sur lecture.
    @ObservationIgnored private var needsReopen = false

    private init() {
        // La catégorie doit être posée avant que le cœur n'ouvre la sortie audio.
        AudioSession.configure()
        // Sortie AVAudioEngine branchée avant le cœur : il la démarre dès le premier titre.
        AudioOutput.install()
        var startError: String?
        let files = FileManager.default
        let caches = files.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("deezer-lite")
        var storage = files.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("deezer-lite/Downloads", isDirectory: true)
        // Premier lancement après une installation : le dossier de l'app n'existe pas encore (créé juste en dessous, à
        // chaque lancement ; une mise à jour le garde). Une session laissée dans le trousseau par une installation
        // supprimée est alors effacée : supprimer l'app efface vraiment tout.
        if !files.fileExists(atPath: storage.deletingLastPathComponent().path) {
            KeychainAccess.forgetSession()
        }
        do {
            try files.createDirectory(at: storage, withIntermediateDirectories: true)
            var resources = URLResourceValues()
            resources.isExcludedFromBackup = true
            try? storage.setResourceValues(resources)
            try? files.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: storage.path)
            let core = try Core(listener: events, cacheDir: caches.path, downloadDir: storage.path)
            self.core = core
            // Compte Famille : le profil choisi la dernière fois est rouvert dès la connexion.
            core.setProfile(id: Self.savedProfile)
            core.setDownloadQuality(quality: downloadQuality)
            core.setLanguage(lang: LanguageStore.shared.current.rawValue)
            core.setPodcasts(on: podcastsOn) // option éteinte : aucun podcast demandé à Deezer
            core.setRecent(on: reco.showsRecent) // rangée masquée : l'historique des écoutes n'est pas demandé
            // Au lancement, seulement ce qui sert tout de suite : la liste des titres téléchargés seuls (avec un regard sur
            // chaque fichier) est lue juste après, hors du fil principal (voir plus bas).
            downloadedIds = Set(core.downloadedIds())
            downloadCollections = core.downloadCollections()
        } catch {
            core = nil
            startError = tr("Démarrage impossible : %@", "\(error)")
        }
        reloadEpisodeProgress()
        message = startError
        events.player = self
        if core != nil { scheduleDownloadsRefresh() }
        refreshDownloadBytes()
        // Pas de volume dans l'app : c'est celui de l'iPhone qui compte. Le moteur joue à 100 % : même niveau que les
        // autres apps, et le son sort sans retouche quand l'égaliseur est désactivé (il démarrait à 50 %, réglage de la
        // version bureau). Une bande d'égaliseur remontée active le limiteur doux : pas de saturation.
        core?.setVolume(volume: 1.0)
        applyEq()
        core?.setCrossfade(seconds: UInt32(crossfade))
        // Créé ici, au lancement : une relance en arrière-plan pour livrer des téléchargements trouve le cœur prêt.
        if let core { BackgroundDownloadManager.shared.configure(core: core, player: self) }
        // Qualité choisie lors d'une session précédente (le cœur démarre en FLAC).
        applyQuality()
        watchNetwork()
        NowPlaying.setup(self)
        observeAudioSession()
        // Mémoire sous pression ou passage en arrière-plan : on oublie les pages et paroles gardées en mémoire
        // (redemandées au besoin) ; en arrière-plan, l'app ne garde que le strict nécessaire pour jouer.
        for name in [UIApplication.didReceiveMemoryWarningNotification, UIApplication.didEnterBackgroundNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.trimMemory()
                    // Les pochettes en mémoire viennent d'être vidées (voir `CoverLoader`) : celle du titre suivant est reprise
                    // tout de suite (depuis le disque en général) pour l'écran verrouillé. Avant, le premier titre qui commençait
                    // écran verrouillé devait la télécharger à ce moment-là, et restait sans pochette si ça ratait.
                    self?.prefetchCovers()
                }
            }
        }
        // iOS peut fermer l'app en arrière-plan : la dernière écoute est gardée pour la reprendre au lancement.
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willTerminateNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.saveLastSession(leaving: true) }
            }
        }
        NotificationCenter.default.addObserver(forName: CoverLoader.missing, object: nil, queue: .main) { [weak self] note in
            guard let url = note.object as? String else { return }
            MainActor.assumeIsolated { self?.repairCover(url) }
        }
        // Verrouillage, Centre de contrôle, passage en arrière-plan : l'écran verrouillé repart de l'état réel du moteur.
        // Retour dans l'app (sélecteur d'apps, écran verrouillé) : position et lecture relues tout de suite.
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                // Ouverture de session ratée plus tôt (Wi-Fi lent, portail…) : retentée au retour dans l'app.
                self?.retrySessionIfNeeded()
                self?.refreshStaleHome()
                self?.syncEpisodesSoon(ifOlderThan: 60) // un épisode a pu être écouté sur un autre appareil
                BackgroundDownloadManager.shared.appBecameActive()
                self?.core?.repairLostExtras()
                self?.resumeDownloadsSync()
                if self?.downloadsRefreshTask != nil { Task { await self?.refreshDownloadsInBackground() } } // voir `scheduleDownloadsRefresh`
            }
        }
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification, UIApplication.willEnterForegroundNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refreshStatus() }
            }
        }
        // ARL lisible même iPhone verrouillé (CarPlay peut lancer l'app téléphone dans la poche). Hors du fil principal : le
        // trousseau répond par un autre processus, et le premier affichage l'attendait.
        Task.detached(priority: .utility) { KeychainAccess.allowWhileLocked() }
        // Lancée iPhone verrouillé avant que ce réglage ne soit posé : la session est rouverte au déverrouillage.
        if !UIApplication.shared.isProtectedDataAvailable {
            var observer: NSObjectProtocol?
            observer = NotificationCenter.default.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification,
                                                              object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if let observer { NotificationCenter.default.removeObserver(observer) }
                    KeychainAccess.allowWhileLocked()
                    guard let self, !self.sessionReady else { return }
                    if let core = self.core, self.loggedIn != true, core.hasSavedLogin() {
                        self.loggedIn = true
                        Task { await self.showSavedCopy(core) }
                    }
                    Task { await self.restore() }
                }
            }
        }
        // Déjà connecté : l'app s'ouvre tout de suite sur la dernière copie (accueil, bibliothèque),
        // pendant que la session Deezer s'ouvre en arrière-plan.
        if let core, core.hasSavedLogin() {
            loggedIn = true
            if resumeOnLaunch, let last = LastSession.load() { showLastSession(last) }
            Task { await showSavedCopy(core) }
        } else {
            launchReady = true
        }
        Task { await restore() }
    }

    /// Copies du téléphone affichées (ou rien à afficher) : l'écran de lancement peut s'effacer.
    private(set) var launchReady = false

    /// Copies de l'accueil, de la bibliothèque et des titres aimés lues sur le téléphone.
    private struct SavedCopy: @unchecked Sendable {
        var home: [Shelf]
        var library: [[Card]]
        var loved: [Int64]
        var lovedCard: Card?
    }

    /// Lues hors du thread principal (avant, l'écran attendait ces lectures pour s'afficher), pendant l'animation de
    /// lancement. Ce qui est déjà arrivé de Deezer entre-temps n'est pas remplacé par la copie.
    private func showSavedCopy(_ core: Core) async {
        let wantHome = homeWanted
        let gen = profileGeneration
        let copy = await Task.detached(priority: .userInitiated) {
            SavedCopy(home: wantHome ? core.cachedHome() : [],
                      library: (0...2).map { core.cachedLibrary(tab: UInt8($0)) },
                      loved: core.cachedLovedIds(),
                      lovedCard: core.cachedLovedCard())
        }.value
        defer { launchReady = true }
        // Session refusée ou profil changé pendant la lecture : ces copies ne sont plus les bonnes.
        guard gen == profileGeneration else { return }
        if home == nil, !copy.home.isEmpty { home = copy.home }
        for (tab, list) in copy.library.enumerated() where library[tab] == nil && !list.isEmpty { library[tab] = list }
        if lovedIds.isEmpty { lovedIds = Set(copy.loved) }
        if lovedCard == nil { lovedCard = copy.lovedCard }
        // Pochettes du premier écran lues en mémoire avant que l'écran de lancement ne parte (0,7 s au plus ; lui-même part
        // au plus tard 1 s après le lancement). Avant, elles apparaissaient une à une juste après : sur un iPhone plus lent,
        // l'accueil semblait pas fini.
        let covers = firstScreenCovers()
        guard !covers.isEmpty else { return }
        await Self.wait(atMost: .milliseconds(700)) {
            await withTaskGroup(of: Void.self) { group in
                for (url, pixels) in covers { group.addTask { _ = await CoverLoader.shared.image(url: url, pixels: pixels) } }
            }
        }
    }

    /// Pochettes visibles à l'ouverture de l'accueil, à la taille où elles s'affichent : titres aimés, épinglés, et les 3
    /// premières cartes des 2 premières rangées.
    private func firstScreenCovers() -> [(String, Int)] {
        let scale = UIScreen.main.scale
        let small = Int(64 * scale), large = Int(148 * scale)
        var out: [(String, Int)] = []
        let top = homeItems.prefix(8)
        // Titres aimés retirés de l'accueil : leur pochette n'est plus attendue (avant, elle l'était quand même).
        if top.contains(.loved), let loved = lovedCover { out.append((loved, small)) }
        for item in top {
            if case .pin(let pin) = item, let url = coverURL(pin.card) { out.append((url, small)) }
        }
        if let all = home {
            for shelf in shownShelves(all).prefix(2) {
                let side = shelf.kind == "track-mixes" ? small : large
                out += shelf.items.prefix(3).compactMap { coverURL($0) }.map { ($0, side) }
            }
        }
        return out
    }

    /// Attend la fin de `work`, au plus `limit` : passé ce délai on n'attend plus, et le travail continue seul.
    private static func wait(atMost limit: Duration, _ work: @escaping @Sendable () async -> Void) async {
        final class Once: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func run(_ body: () -> Void) { lock.withLock { if !done { done = true; body() } } }
        }
        let once = Once()
        await withCheckedContinuation { (finished: CheckedContinuation<Void, Never>) in
            Task.detached(priority: .userInitiated) {
                await work()
                once.run { finished.resume() }
            }
            Task.detached {
                try? await Task.sleep(for: limit)
                once.run { finished.resume() }
            }
        }
    }

    /// L'app rouverte après qu'iOS l'a fermée : même titre, même file, même position, en pause.
    private func showLastSession(_ last: LastSession) {
        let tracks = last.tracks.map(\.track)
        guard tracks.indices.contains(last.index) else { return }
        queue = tracks
        queueIndex = last.index
        shownIndex = last.index
        current = tracks[last.index]
        status = Status(playing: false, positionMs: last.positionMs, durationMs: tracks[last.index].durationS * 1000)
        statusAt = Date()
        pendingRestore = last
        queueFrom = last.fromTitle
        guard last.start != nil else { return }
        // Longue file : le reste est lu en tâche de fond, l'app s'ouvre aussi vite.
        restoreIsPartial = true
        Task {
            let whole = await Task.detached(priority: .userInitiated) { last.whole() }.value
            completeLastSession(whole)
        }
    }

    /// Le reste de la file reprise est arrivé : même titre, même position, avec tout ce qui suit. Avant, la reprise n'avait que
    /// 90 titres d'avance, et la musique s'arrêtait au milieu d'une longue playlist.
    private func completeLastSession(_ whole: LastSession?) {
        guard restoreIsPartial else { return }
        restoreIsPartial = false
        guard let last = pendingRestore, var whole else { return } // déjà remplacée par une autre lecture, ou rien de plus
        whole.positionMs = last.positionMs // déplacée entre-temps
        queueGeneration &+= 1
        queue = whole.tracks.map(\.track)
        queueIndex = whole.index
        shownIndex = whole.index
        pendingRestore = whole
    }

    /// Reprise demandée avant la fin de cette lecture (tout juste au lancement) : elle est finie tout de suite.
    private func needWholeQueue() {
        if restoreIsPartial { completeLastSession(pendingRestore?.whole()) }
    }

    /// Garde la dernière écoute (passage en arrière-plan, fermeture) ; rien à garder si aucun titre.
    /// `leaving` : iOS peut arrêter l'app juste après, la file entière est écrite avant de rendre la main.
    private func saveLastSession(atStart: Bool = false, leaving: Bool = false) {
        noteEpisodeProgress() // pause, arrière-plan, fermeture : la position de l'épisode aussi
        guard resumeOnLaunch else { LastSession.clear(); return }
        // Déjà gardée, pas encore relancée, ou reprise en route (le moteur est encore à 0:00). Avant, verrouiller pendant une
        // reprise lente écrivait 0:00 : si elle échouait puis qu'iOS fermait l'app, le titre repartait du début.
        // Le cœur a la file mais pas encore le son : pareil.
        if pendingRestore != nil || unsentSession != nil || (loading && restoreRequest == playRequests) { return }
        let positionMs = atStart ? 0 : UInt64(max(0, position(at: Date())) * 1000)
        guard current != nil, var last = LastSession(queue: queue, index: queueIndex, positionMs: positionMs) else {
            LastSession.clear()
            return
        }
        let from = core?.playFrom()
        last.fromKind = from?.kind
        last.fromId = from?.id
        // Flow encore en chargement : la file gardée est celle d'avant, avec son nom.
        last.fromTitle = last.fromKind == "flow" ? queueSource : queueFrom
        // Changement de titre : écrite en tâche de fond (l'interface se met à jour au même moment).
        last.save(wait: !atStart)
        if queueUnsaved || queueProfile != Self.savedProfile {
            queueUnsaved = false
            queueProfile = Self.savedProfile
            LastSession.saveQueue(queue, wait: leaving)
        }
    }

    /// Relance la dernière écoute au titre `index` (et à `position` s'il s'agit du titre gardé).
    private func restoreLastSession(_ last: LastSession, index: Int, position: UInt64) {
        guard let core, queue.indices.contains(index) else { return }
        pendingRestore = nil
        unsentSession = last
        activateOutput()
        current = queue[index]
        shownIndex = index
        isFlow = last.fromKind == "flow" // repris comme un Flow par le cœur aussi (il se renouvelle)
        queueFrom = last.fromTitle // un mix demandé puis abandonné avait mis le sien
        startLoading()
        let request = playRequests
        restoreRequest = request
        let tracks = last.tracks.map(\.track)
        // Épisodes de la file reprise : chacun repart où il en était (le titre gardé, lui, à la position gardée).
        resumeEpisodes(queue.indices.filter { $0 != index || index != last.index }.map { queue[$0] })
        Task {
            do {
                // Avec sa page d'origine : ses écoutes remontent l'album ou la playlist dans « Écouté récemment ». Avant, sans.
                try await core.restoreQueue(tracks: tracks, index: UInt32(index), positionMs: index == last.index ? position : 0, from: last.from)
            } catch {
                // Autre lecture demandée entre-temps : elle décide seule (avant, la reprise revenait en attente et
                // figeait la barre de progression et le bouton lecture du titre lancé).
                guard request == playRequests else { return }
                loading = false
                isFlow = false
                pendingRestore = last // un nouvel appui sur lecture la retente (avant : plus rien ne se passait)
                // Titre gardé de nouveau affiché (avant : celui demandé, avec la position de l'autre).
                if queue.indices.contains(queueIndex) {
                    current = queue[queueIndex]
                    shownIndex = queueIndex
                }
                showToast(describe(error), seconds: 4)
            }
        }
    }

    // MARK: Profils (compte Deezer Famille)

    /// Profils du compte (compte solo : le compte seul). Vide tant qu'ils ne sont pas chargés.
    private(set) var profiles: [Profile] = []
    /// Offre du compte (« Deezer Famille »…) et, pour un compte personnel rattaché à une famille, le prénom du titulaire.
    private(set) var account: AccountInfo?
    /// Fenêtre « Qui écoute ? » ouverte.
    var choosingProfile = false
    /// Changement de profil en cours (les profils ne sont plus appuyables).
    private(set) var switchingProfile = false
    /// Réglages ouverts : « Qui écoute ? » s'affiche par-dessus eux (iOS ne montre qu'une fenêtre à la fois depuis
    /// un même écran ; sinon la question n'apparaissait pas).
    var settingsOpen = false {
        // « Recherche à part » figée tant que les Réglages sont ouverts : changer la barre reconstruit les pages, et la
        // feuille des Réglages (ouverte depuis l'une d'elles) se refermait. Figée dès l'ouverture : la figer au changement
        // arrivait après la reconstruction. La nouvelle barre arrive à la fermeture.
        didSet {
            guard settingsOpen != oldValue else { return }
            tabBarSearchApartHeld = settingsOpen ? UserDefaults.standard.bool(forKey: "tabBarSearchApart") : nil
        }
    }
    /// Valeur de « Recherche à part » affichée pendant que les Réglages sont ouverts (voir `settingsOpen`).
    private(set) var tabBarSearchApartHeld: Bool?
    /// Change à chaque changement de profil (et à la déconnexion) : une réponse de Deezer demandée pour le profil
    /// d'avant, arrivée après, n'est pas affichée.
    @ObservationIgnored private var profileGeneration = 0
    /// Change à chaque profil ouvert : les pages ouvertes (album, playlist, Titres aimés) sont refermées, les onglets de
    /// la bibliothèque rechargés ; elles montraient encore le profil d'avant.
    private(set) var profileEpoch = 0
    var currentProfile: Profile? { profiles.first { $0.current } }
    /// Compte Famille : plusieurs profils à choisir.
    var isFamily: Bool { profiles.count > 1 }

    /// Profil choisi la dernière fois, gardé sur le téléphone et rouvert à chaque lancement.
    private static var savedProfile: UInt64? {
        get { (UserDefaults.standard.object(forKey: "profileId") as? NSNumber)?.uint64Value }
        set {
            if let newValue { UserDefaults.standard.set(NSNumber(value: newValue), forKey: "profileId") } else { UserDefaults.standard.removeObject(forKey: "profileId") }
        }
    }

    /// Session ouverte : profils chargés. Compte Famille sans choix enregistré : « Qui écoute ? ».
    private func loadProfiles() async {
        guard loggedIn == true, let core, let list = try? await core.profiles() else { return }
        let info = await core.accountInfo()
        // Déconnexion pendant la lecture de la liste : rien n'est affiché.
        guard loggedIn == true else { return }
        noteAccount(list.map(\.id))
        profiles = list
        account = info
        // Choix laissé par un autre compte (connexion après expiration…) : oublié sans message, et plus redemandé à
        // Deezer. Un choix présent dans la liste reste (liste incomplète vue d'un profil enfant : il y est toujours).
        if let saved = Self.savedProfile, !list.contains(where: { $0.id == saved }) {
            Self.savedProfile = nil
            core.setProfile(id: nil)
            reloadProfileData()
        }
        guard list.count > 1 else { return }
        let current = list.first { $0.current }
        guard let saved = Self.savedProfile else {
            choosingProfile = true
            return
        }
        // Profil choisi devenu inaccessible (retiré du compte…) : le cœur a ouvert le titulaire.
        if current?.id != saved {
            Self.savedProfile = nil
            reloadProfileData()
            showToast(tr("Ton profil n'est plus accessible : %@ est ouvert.", current?.name ?? tr("profil principal")), seconds: 4)
            choosingProfile = true
        }
    }

    /// Ouvre un profil : bibliothèque, titres aimés et recommandations deviennent les siens ; la lecture continue.
    func switchProfile(_ p: Profile) async {
        guard let core, !switchingProfile else { return }
        if p.current {
            Self.savedProfile = p.id
            reloadProfileData()
            choosingProfile = false
            return
        }
        switchingProfile = true
        defer { switchingProfile = false }
        do {
            // Données d'avant la séparation par profil (historique, épinglés, dernière écoute) : rangées d'abord chez le
            // profil ouvert jusqu'ici. Sinon elles partaient au profil choisi (celles du titulaire données à un enfant).
            if Self.savedProfile == nil, let id = currentProfile?.id {
                Self.savedProfile = id
                ProfileData.migrate()
            }
            try await core.switchProfile(id: p.id)
            // Déconnexion pendant le changement : rien n'est gardé pour le compte suivant.
            guard loggedIn == true else { return }
            noteEpisodeProgress() // épisode en cours : sa position reste au profil quitté
            noteAccount(profiles.map(\.id))
            Self.savedProfile = p.id
            choosingProfile = false
            profileGeneration += 1
            // Historique de recherche et éléments épinglés : ceux de ce profil (gardés à part pour chacun).
            history = HistoryEntry.load()
            pins = Pin.load()
            reloadEpisodeProgress()
            profileEpoch += 1
            // Onglets de la bibliothèque déjà ouverts (albums, artistes) : rechargés aussi, sinon ils restaient vides.
            let openTabs = library.keys.filter { $0 != 0 }
            forgetProfilePages()
            // Liste relue ; sinon, la même avec le nouveau profil marqué ouvert.
            let marked = profiles.map { var q = $0; q.current = q.id == p.id; return q }
            let fresh = try? await core.profiles()
            // Session du nouveau profil : sa playlist de titres aimés (lien à copier). Avant, celle du profil d'avant restait.
            let info = await core.accountInfo()
            guard loggedIn == true else { return } // déconnecté pendant ce temps
            profiles = fresh ?? marked
            if let info { account = info }
            showToast(tr("Profil : %@", p.name))
            prefetch()
            for tab in openTabs { Task { await loadLibrary(tab, force: false) } }
            syncEpisodesSoon()
        } catch {
            showToast(describe(error), seconds: 4)
        }
    }

    /// « Qui écoute ? » fermé sans choisir : le profil ouvert est gardé (la question n'est plus posée).
    func keepCurrentProfile() {
        if Self.savedProfile == nil, let id = currentProfile?.id {
            Self.savedProfile = id
            reloadProfileData()
        }
    }

    /// Profil enregistré changé : historique de recherche et épinglés relus pour lui. Avant, ceux du profil d'avant
    /// (enfant retiré du compte) restaient affichés pour le titulaire, puis écrasaient les siens à la sauvegarde suivante.
    private func reloadProfileData() {
        history = HistoryEntry.load()
        pins = Pin.load()
        reloadEpisodeProgress()
        syncEpisodesSoon()
    }

    /// Ce qui venait du profil d'avant : accueil, bibliothèque, titres aimés, pages ouvertes, paroles.
    private func forgetProfilePages() {
        home = nil
        library = [:]
        details = [:]
        detailOrder = []
        refreshed = []
        lovedIds = []
        lovedCard = nil
        disliked = []
        lyricsCache = [:]
        noLyrics = [:]
    }

    // MARK: Compte

    /// Session Deezer ouverte : avant, les chargements gardent la copie locale au lieu de lancer leurs requêtes en double.
    @ObservationIgnored private var sessionReady = false
    /// Ce qui a déjà été actualisé depuis le lancement (le reste l'est à la première visite, copie affichée en attendant).
    @ObservationIgnored private var refreshed: Set<String> = []
    /// Listes de la Bibliothèque demandées avant l'ouverture de la session (voir `loadLibrary`).
    @ObservationIgnored private var libraryWaiting: Set<Int> = []

    /// Session ouverte : les listes de la Bibliothèque demandées avant sont chargées maintenant.
    private func loadWaitingLibrary() {
        let tabs = libraryWaiting
        libraryWaiting = []
        for tab in tabs { Task { await loadLibrary(tab, force: false) } }
    }

    /// Une seule ouverture de session à la fois : avant, un retour du réseau pendant celle du lancement en lançait une
    /// seconde (accueil, bibliothèque et synchro des téléchargements chargés deux fois).
    private func restore() async {
        guard let core else { loggedIn = false; return }
        guard !restoringSession, !sessionReady else { return }
        restoringSession = true
        defer {
            restoringSession = false
            BackgroundDownloadManager.shared.deezerSessionTried()
        }
        let account = accountGeneration
        do {
            let ok = try await core.restoreSession()
            // Déconnexion pendant l'attente : la réponse ne rouvre pas le compte.
            guard account == accountGeneration else { return }
            loggedIn = ok
            if !ok {
                forgetAccountCopies()
                // Avant, le grand lecteur ouvert cachait l'explication, puis revenait vide après la connexion.
                if closeAccountWindows() {
                    try? await Task.sleep(for: .milliseconds(600))
                    guard account == accountGeneration, loggedIn == false else { return }
                }
                explainLostSession(core)
            }
            if ok {
                UserDefaults.standard.set(true, forKey: Self.sessionSavedKey)
                sessionFailed = false
                sessionRetries = 0
                sessionRetryTask?.cancel()
                sessionRetryTask = nil
                sessionReady = true
                loadWaitingLibrary()
                forgetOfflineDetails()
                BackgroundDownloadManager.shared.deezerSessionIsReady()
                prefetch()
                await loadProfiles()
                syncEpisodesSoon()
            }
        } catch {
            guard account == accountGeneration else { return }
            // Réseau absent : on garde la copie locale si on en a une, sans message (l'erreur n'apparaît que si l'on
            // demande quelque chose qui a besoin du réseau). La session est rouverte dès que le réseau revient.
            // Réseau là mais Deezer injoignable (Wi-Fi lent, portail) : le type de réseau ne change pas, donc rien ne
            // la relançait. Nouvel essai après 5 s, 15 s, 60 s, puis toutes les 5 min, et à chaque retour dans l'app.
            if loggedIn == true {
                if case .Api? = error as? CoreError { _ = describe(error) } // gardé pour `failureReason`
                sessionFailed = true
                scheduleSessionRetry()
                if home == nil, homeWanted { setLoadFailed("home", true) }
                for tab in libraryWaiting where library[tab] == nil { setLoadFailed("library\(tab)", true) }
            }
            if loggedIn != true {
                loggedIn = false
                // iPhone verrouillé (trousseau illisible) : pas de message, nouvel essai au déverrouillage.
                if UIApplication.shared.isProtectedDataAvailable { message = describe(error) }
            }
        }
    }

    /// Une session a été ouverte sur ce téléphone (connexion ou relancement réussis) et pas fermée par une déconnexion :
    /// au lancement, une session introuvable est alors anormale (voir `explainLostSession`).
    private static let sessionSavedKey = "sessionSaved"

    /// Session pas rouverte au lancement : la raison est affichée, pour comprendre sans deviner (aussi pour les prochains
    /// problèmes). Avant, l'écran de connexion revenait sans rien dire, que Deezer ait refusé la session ou qu'elle soit
    /// introuvable sur le téléphone. Premier lancement ou après une déconnexion : rien à expliquer, aucun message.
    private func explainLostSession(_ core: Core) {
        guard UIApplication.shared.isProtectedDataAvailable else { return }
        if core.hasSavedLogin() {
            // Le cœur garde l'ARL quand Deezer le refuse : encore là, c'est donc un refus.
            message = tr("Deezer a refusé la session enregistrée sur ce téléphone (ARL expiré ou remplacé) : reconnecte-toi.")
        } else if UserDefaults.standard.bool(forKey: Self.sessionSavedKey) {
            // Le trousseau est lié à la signature de l'app : réinstallée ou signée avec un autre certificat, elle ne voit plus
            // l'ARL rangé avant (les autres données de l'app, elles, restent). Rien à réparer : on se reconnecte, comme
            // dans toute app installée hors App Store. Autre cause vue : une autre app signée avec le même certificat qui vide
            // tout le trousseau partagé (Sono 2.4.0 et plus, à chaque lancement).
            message = tr("Session introuvable sur ce téléphone (app réinstallée, certificat changé ou trousseau vidé par une autre app) : reconnecte-toi.")
        }
        UserDefaults.standard.set(false, forKey: Self.sessionSavedKey)
    }

    /// Dernière ouverture de la session ratée : sans copie, les pages proposent « Réessayer » (voir `loadLibrary`).
    @ObservationIgnored private var sessionFailed = false
    @ObservationIgnored private var sessionRetries = 0
    @ObservationIgnored private var sessionRetryTask: Task<Void, Never>?

    private func scheduleSessionRetry() {
        guard sessionRetryTask == nil, networkSignature != "none" else { return }
        let delays: [Duration] = [.seconds(5), .seconds(15), .seconds(60)]
        // Avant, plus rien après le 3e : les téléchargements annonçaient « nouvel essai bientôt » pour toujours.
        let delay = sessionRetries < delays.count ? delays[sessionRetries] : .seconds(300)
        sessionRetries += 1
        sessionRetryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.sessionRetryTask = nil
            self.retrySessionIfNeeded()
        }
    }

    /// CarPlay connecté ou utilisé : nouvel essai d'ouverture de session (les essais automatiques ont pu s'arrêter, et le
    /// retour dans l'app qui les relance n'arrive jamais avec l'iPhone dans la poche).
    func retrySessionFromCarPlay() {
        sessionRetries = 0
        retrySessionIfNeeded()
    }

    /// Actualisation demandée (tirer, « Réessayer ») alors que la session Deezer n'est pas ouverte : nouvel essai tout de suite.
    /// Avant, une fois les essais du lancement épuisés, rien ne se passait, sans aucun message.
    private func reopenSession() async {
        guard loggedIn == true, !sessionReady, !restoringSession else { return }
        sessionRetries = 0
        await restore()
        guard loggedIn == true, !sessionReady else { return }
        showToast(failureReason ?? tr("Connexion trop faible pour joindre Deezer. Réessaie quand le réseau sera meilleur."), seconds: 4)
    }

    private func retrySessionIfNeeded() {
        guard loggedIn == true, !sessionReady, !restoringSession, networkSignature != "none" else { return }
        Task { await restore() }
    }

    func login(arl: String) async {
        guard let core else { return }
        do {
            try await core.login(arl: arl)
            KeychainAccess.allowWhileLocked()
            UserDefaults.standard.set(true, forKey: Self.sessionSavedKey)
            loggedIn = true
            sessionReady = true
            loadWaitingLibrary()
            forgetOfflineDetails()
            BackgroundDownloadManager.shared.deezerSessionIsReady()
            prefetch()
            await loadProfiles()
            syncEpisodesSoon()
        } catch { message = describe(error) }
    }

    /// Session expirée : les copies affichées au lancement ne restent pas en mémoire (la connexion suivante peut être
    /// celle d'un autre compte). Les téléchargements ne sont pas concernés.
    private func forgetAccountCopies() {
        noteEpisodeProgress() // avant l'arrêt du lecteur : l'avancée d'un épisode en cours était perdue
        // Plus de compte ouvert : la musique s'arrête et l'écran verrouillé se vide (avant, le son continuait derrière
        // l'écran de connexion). File du cœur fermée, pas seulement en pause : avant, l'ancien titre annoncé juste après
        // (session refusée pendant « suivant ») ou un « suivant » de l'écran verrouillé la relançait derrière cet écran.
        attempt { try $0.closePlayer() }
        status = Status(playing: false, positionMs: 0, durationMs: 0)
        loading = false
        isFlow = false
        disliked = []
        NowPlaying.update(track: nil, status: status, cover: nil)
        profileGeneration += 1
        profileEpoch += 1
        profiles = [] // relus à la connexion suivante : aucune position d'épisode ne part avant (voir `canSyncEpisodes`)
        playRequests &+= 1 // une lecture encore demandée ne remet rien de ce compte
        lovedIds = []
        lovedCard = nil // sa pochette restait affichée après la connexion d'un autre compte
        queue = []
        queueFrom = nil
        queueIndex = 0
        shownIndex = 0
        current = nil
        home = nil
        library = [:]
        details = [:]
        detailOrder = []
        refreshed = []
        coverFixes = [:]
        pendingRestore = nil
        unsentSession = nil
        LastSession.clear()
    }

    /// Change à chaque déconnexion : une ouverture de session lancée avant ne rouvre pas le compte.
    @ObservationIgnored private var accountGeneration = 0

    /// Session refusée par Deezer en cours d'utilisation : même chose qu'au lancement (écran de connexion).
    private func sessionExpired() {
        guard loggedIn == true else { return }
        accountGeneration += 1
        forgetAccountCopies()
        sessionRetryTask?.cancel()
        sessionRetryTask = nil
        BackgroundDownloadManager.shared.deezerSessionEnded()
        // Retour à l'écran de connexion (avant, l'app restait sur des onglets vides et chaque chargement réaffichait l'alerte).
        sessionReady = false
        loggedIn = false
        let covered = closeAccountWindows()
        Task {
            if covered { try? await Task.sleep(for: .milliseconds(600)) }
            message = tr("Session Deezer expirée : reconnecte-toi.")
        }
    }

    /// Fenêtres du compte fermées, comme à la déconnexion. Avant, le grand lecteur ouvert empêchait le message, puis
    /// revenait vide après la connexion (et l'ajout à une playlist, avec les titres du compte d'avant).
    /// `true` : l'une était ouverte ; attendre 600 ms qu'elle se ferme, iOS n'ouvrirait pas le message par-dessus.
    private func closeAccountWindows() -> Bool {
        let covered = showFullPlayer || settingsOpen || recognizing || creditsTrack != nil || playlistTracks != nil
        showFullPlayer = false
        settingsOpen = false
        recognizing = false
        creditsTrack = nil
        playlistTracks = nil
        deletingPlaylist = nil
        renamingPlaylist = nil
        return covered
    }

    /// Ce que le compte a choisi ou laissé sur ce téléphone : recherches, épinglés, avancée des épisodes, noms, ordres et pochettes.
    private func forgetAccountChoices() {
        clearHistory()
        pins = []
        Pin.save(pins)
        ProfileData.clearAll() // historique, épinglés, dernière écoute et avancée des épisodes de chaque profil
        episodeProgress = [:]
        episodeRecent = []
        episodeSync = [:]
        homeOrder = []
        UserDefaults.standard.removeObject(forKey: "homeOrder")
        libraryOrder = [] // ordre des playlists du compte
        UserDefaults.standard.removeObject(forKey: "libraryOrder")
        setLovedTitle("")
        setMp3Title("") // nom de la page MP3 choisi sur ce téléphone : oublié aussi
        coverTarget = nil
        pickingCover = false
        customCovers = [:]
        CustomCovers.store(customCovers)
        CustomCovers.removeAll()
        forgetUnavailableQualities()
    }

    /// Profils vus sur le compte connecté (un seul pour un compte simple), gardés pour reconnaître un autre compte.
    private static let accountIdsKey = "accountIds"

    /// Compte connecté : ses profils sont `ids`. Aucun en commun avec ceux d'avant (session expirée, puis connexion avec un autre
    /// compte) : rien de l'ancien ne reste. Avant, le nouveau voyait ses épinglés, ses recherches et ses pochettes.
    private func noteAccount(_ ids: [UInt64]) {
        let new = Set(ids.map(String.init))
        guard !new.isEmpty else { return }
        var known = Set(UserDefaults.standard.stringArray(forKey: Self.accountIdsKey) ?? [])
        if !known.isEmpty, known.isDisjoint(with: new) {
            forgetAccountChoices()
            known = []
        }
        // Jamais raccourcie : un profil enfant ne voit que lui dans la liste.
        UserDefaults.standard.set(Array(known.union(new)), forKey: Self.accountIdsKey)
    }

    /// Déconnexion en cours : `loggedIn` reste vrai jusqu'à la fin, donc aucun téléchargement ne doit partir pendant ce temps.
    @ObservationIgnored private var loggingOut = false

    func logout() async {
        guard let core else { return }
        loggingOut = true
        defer { loggingOut = false }
        accountGeneration += 1
        // Réponses encore en route (synchro des téléchargements…) : plus appliquées pendant la déconnexion.
        profileGeneration += 1
        BackgroundDownloadManager.shared.stopAll()
        BackgroundDownloadManager.shared.deezerSessionEnded()
        // Modifications des téléchargements en cours finies avant (leurs messages arrivaient après la déconnexion).
        await downloadEdits?.value
        // Téléchargements ajoutés à la file par ces modifications (avant : écrits dans la file et repris au compte suivant).
        BackgroundDownloadManager.shared.stopAll()
        // Affiché une fois la page de connexion ouverte : son message est en anglais, comme elle.
        var failure: Error?
        do { try await core.logout() } catch { failure = error }
        UserDefaults.standard.set(false, forKey: Self.sessionSavedKey) // déconnexion voulue : rien à expliquer au lancement
        // Ouverture de session lancée pendant la déconnexion (réseau revenu, nouvel essai) : elle ne rouvre pas le compte.
        accountGeneration += 1
        // Profil choisi oublié : un autre compte peut se connecter.
        Self.savedProfile = nil
        profileGeneration += 1
        settingsOpen = false
        recognizing = false
        profiles = []
        account = nil
        choosingProfile = false
        // Plus rien du compte en mémoire ni sur le téléphone (le cœur a déjà effacé session, cookies, trousseau et copies).
        bytesTask?.cancel()
        bytesTask = nil
        bytesAgain = false
        cancelBackgroundDownloadsRefresh()
        downloads = []
        downloadCollections = []
        downloadedIds = []
        savedCovers = [:]
        downloadStates = [:]
        downloadTracks = [:]
        downloadBytes = 0
        syncDownloadRows()
        lovedIds = []
        queue = []
        queueFrom = nil
        queueIndex = 0
        shownIndex = 0
        playRequests &+= 1 // une lecture encore demandée ne remet rien de ce compte
        current = nil
        status = Status(playing: false, positionMs: 0, durationMs: 0)
        loading = false
        isFlow = false
        disliked = []
        home = nil
        library = [:]
        details = [:]
        detailOrder = []
        refreshed = []
        lyricsCache = [:]
        noLyrics = [:]
        likeTasks = [:]
        likeGeneration = [:]
        creditsTrack = nil
        playlistTracks = nil
        deletingPlaylist = nil
        renamingPlaylist = nil
        showFullPlayer = false
        pendingRestore = nil
        unsentSession = nil
        LastSession.clear()
        forgetAccountChoices()
        UserDefaults.standard.removeObject(forKey: Self.accountIdsKey)
        audibleEpisode = nil
        skippedDownloads = []
        saveSkippedDownloads()
        lovedCard = nil
        CoverLoader.shared.clear()
        NowPlaying.update(track: nil, status: status, cover: nil)
        // Plus aucune reprise automatique en attente, ni de minuterie.
        resumePolicy = ResumePolicy()
        setSleepTimer(nil)
        AudioSession.deactivate()
        AudioSession.configure()
        sessionReady = false
        loggedIn = false
        if let failure { message = describe(failure) }
    }

    /// Dès la connexion, en parallèle : accueil, bibliothèque et nouveaux titres des collections hors ligne.
    private func prefetch() {
        Task {
            async let h: Void = loadHome(force: false)
            async let p: Void = loadLibrary(0, force: false)
            async let l: Void = refreshLoved()
            async let c: Void = refreshLovedCard()
            async let d: Void = refreshThenSyncDownloads()
            _ = await (h, p, l, c, d)
            await refreshPinCovers()
        }
    }

    /// Session ou profil ouvert : les listes des téléchargements montrent ses Titres aimés à lui, puis les playlists et albums
    /// téléchargés sont mis à jour. Pendant ce temps, l'accueil et la bibliothèque se chargent déjà (avant, ils attendaient
    /// cette lecture du disque).
    private func refreshThenSyncDownloads() async {
        await refreshDownloadsInBackground()
        await syncDownloadedCollections()
    }

    /// Épinglés absents de l'accueil et de la bibliothèque (playlist communautaire…) : leur fiche est redemandée
    /// une fois par lancement, l'un après l'autre, pour que la pochette affichée sur l'accueil soit la bonne.
    private func refreshPinCovers() async {
        guard let core else { return }
        let known = (library[0] ?? []) + (library[1] ?? []) + (library[2] ?? []) + (home ?? []).flatMap(\.items)
        let stale = pins.filter { pin in
            ["playlist", "album", "artist"].contains(pin.kind) && !known.contains { pin.matches($0) }
        }
        for pin in stale {
            // Fiche légère (titre, pochette) : avant, la page entière d'un album ou d'un artiste était chargée.
            guard let card = try? await core.lightCard(kind: pin.kind, id: pin.id) else { continue }
            refreshPins([card])
        }
    }

    @ObservationIgnored private var inFlight: [String: Task<Void, Never>] = [:]

    /// Un seul chargement à la fois par clé : un second appel attend le premier au lieu de refaire la requête.
    /// `fresh` : rechargement forcé (playlist créée ou supprimée…) ; un chargement déjà en cours a pu partir avant le
    /// changement, il est attendu puis refait (avant, sa réponse était reprise : la nouvelle playlist manquait).
    private func once(_ key: String, fresh: Bool = false, _ work: @escaping () async -> Void) async {
        if let running = inFlight[key] {
            await running.value
            guard fresh else { return }
            if let other = inFlight[key], other != running { return await other.value } // déjà relancé par un autre
        }
        let task = Task { await work() }
        inFlight[key] = task
        await task.value
        if inFlight[key] == task { inFlight[key] = nil }
    }

    /// Au moins une rangée de recommandations à afficher : sinon rien n'est demandé à Deezer.
    var homeWanted: Bool { reco.anyVisible(podcasts: podcastsOn) }

    func updateReco(_ change: (inout RecoPrefs) -> Void) {
        let hadRecent = reco.showsRecent
        change(&reco)
        // Toutes les catégories masquées = recommandations désactivées, comme sur le bureau.
        if reco.enabled && reco.shown(podcasts: podcastsOn).isEmpty { reco.enabled = false }
        reco.save()
        core?.setRecent(on: reco.showsRecent)
        // « Écouté récemment » remontrée : relu aussi, il avait été demandé sans l'historique (Flow manquerait).
        if sessionReady && homeWanted && (home == nil || (reco.showsRecent && !hadRecent)) { Task { await loadHome(force: true) } }
        // Désactivées : rien n'est gardé en mémoire ni redemandé à Deezer (aucun appel tant qu'elles restent coupées).
        if !homeWanted { home = nil }
    }

    /// Écoute reçue pendant que personne ne voyait l'accueil : relu à la prochaine occasion (voir `listened`).
    @ObservationIgnored private var homeStale = false
    /// Change à chaque podcast suivi ou retiré : la page Podcasts se relit (voir `PodcastsLibraryView`).
    @ObservationIgnored var podcastFollows = 0
    /// Page d'accueil affichée (autre onglet, ou page ouverte par-dessus : 0). Compté, pas vrai / faux : quand la pile de
    /// pages est reconstruite, la nouvelle page apparaît avant que l'ancienne disparaisse.
    @ObservationIgnored var homePages = 0

    private func refreshStaleHome() {
        guard homeStale, homePages > 0, !showFullPlayer else { return }
        Task { await loadHome(force: false, quiet: true) }
    }

    /// `quiet` : relu de lui-même (écoute reçue), un échec ne s'affiche pas ; avant, un message d'erreur apparaissait alors
    /// que rien n'avait été demandé. L'accueil affiché reste.
    func loadHome(force: Bool, quiet: Bool = false) async {
        if force, !quiet { await reopenSession() }
        if !sessionReady, home == nil, homeWanted, sessionFailed || networkSignature == "none" { setLoadFailed("home", true) }
        guard sessionReady, homeWanted, force || homeStale || !refreshed.contains("home") else { return }
        // Hors ligne : rien n'est demandé (l'erreur s'afficherait à chaque visite) ; sans copie, « Réessayer » s'affiche.
        guard force || networkSignature != "none" else { if home == nil { setLoadFailed("home", true) }; return }
        let gen = profileGeneration
        let renew = force || homeStale
        homeStale = false
        setLoadFailed("home", false)
        await once("home#\(gen)", fresh: renew) {
            // En cas d'erreur, la copie affichée reste. Profil changé entre-temps : réponse ignorée.
            let fresh: [Shelf]? = if quiet {
                try? await self.core?.home(fresh: renew)
            } else {
                await self.load(nil as [Shelf]?, { try await $0.home(fresh: renew) })
            }
            guard gen == self.profileGeneration else { return }
            if let fresh {
                if self.home != fresh { self.home = fresh } // identique : l'accueil n'est pas redessiné
                self.refreshPins(fresh.flatMap(\.items))
                self.refreshed.insert("home")
            }
            // Échec : redemandé à la prochaine visite et au retour du réseau (avant, plus jamais : squelettes sans fin).
            self.setLoadFailed("home", fresh == nil)
            if fresh == nil, renew { self.homeStale = true }
        }
    }

    /// Écoutes reçues par Deezer depuis le lancement : la page des dernières écoutes se relit à chaque changement.
    private(set) var listenEpoch = 0

    /// Deezer a reçu une écoute : « Écouté récemment » a changé, l'accueil est relu. Accueil pas à l'écran (iPhone
    /// verrouillé, autre app, grand lecteur, autre page), sans CarPlay : une seule fois, quand il revient. Avant, tout
    /// l'accueil était retéléchargé à chaque titre écouté, même dans la poche, puis même sous le grand lecteur. `force` :
    /// sans passer par la copie gardée 5 min par le cœur, où l'écoute n'est pas.
    private func listened() {
        listenEpoch &+= 1
        guard reco.showsRecent else { return }
        // Scène autre qu'une fenêtre : CarPlay, qui montre l'accueil.
        if UIApplication.shared.applicationState == .background || homePages <= 0 || showFullPlayer,
           UIApplication.shared.connectedScenes.allSatisfy({ $0 is UIWindowScene }) {
            homeStale = true
            return
        }
        Task { await loadHome(force: true, quiet: true) }
    }

    /// Accueil (« home ») ou rubrique de la bibliothèque (« library0 »…) en échec : sans copie à afficher, l'écran
    /// propose « Réessayer ».
    private(set) var loadFailed: Set<String> = []

    private func setLoadFailed(_ key: String, _ failed: Bool) {
        guard failed != loadFailed.contains(key) else { return } // inchangé : les écrans ne sont pas redessinés
        if failed { loadFailed.insert(key) } else { loadFailed.remove(key) }
    }

    /// 0 = playlists, 1 = albums, 2 = artistes.
    func loadLibrary(_ tab: Int, force: Bool) async {
        let key = "library\(tab)"
        if force { await reopenSession() }
        // Session pas encore ouverte (lancement, retour du réseau) : chargée dès qu'elle l'est. Avant, la demande était
        // simplement oubliée, et les pages Albums et Artistes restaient en chargement sans fin (seules les playlists étaient
        // relancées à l'ouverture de la session).
        guard sessionReady else {
            libraryWaiting.insert(tab)
            // Avant, sans réseau ni copie : des blocs gris sans fin, sans « Réessayer ».
            if library[tab] == nil, sessionFailed || networkSignature == "none" { setLoadFailed(key, true) }
            return
        }
        guard force || !refreshed.contains(key) else { return }
        guard force || networkSignature != "none" else { if library[tab] == nil { setLoadFailed(key, true) }; return }
        let gen = profileGeneration
        setLoadFailed(key, false)
        await once("\(key)#\(gen)", fresh: force) {
            let fresh: [Card]? = await self.load(nil as [Card]?) { core in
                switch tab {
                case 0: return try await core.myPlaylists()
                case 1: return try await core.myAlbums()
                default: return try await core.myArtists()
                }
            }
            guard gen == self.profileGeneration else { return } // profil changé entre-temps
            if let fresh {
                if self.library[tab] != fresh { self.library[tab] = fresh }
                self.refreshPins(fresh, counts: tab == 0)
                self.refreshed.insert(key)
            }
            self.setLoadFailed(key, fresh == nil)
        }
    }

    /// Bibliothèque tirée pour actualiser : playlists et titres aimés en même temps. Avant, l'un après l'autre.
    func refreshLibrary() async {
        // Session pas ouverte : `loadLibrary` l'ouvre d'abord, les titres aimés en ont besoin.
        guard sessionReady else {
            await loadLibrary(0, force: true)
            await refreshLoved(fresh: true)
            return
        }
        async let p: Void = loadLibrary(0, force: true)
        async let l: Void = refreshLoved(fresh: true)
        _ = await (p, l)
    }

    private func localDetail(_ route: Route) -> Detail? {
        guard let core else { return nil }
        // Pas de copie sur le téléphone il y a moins de 10 s : pas relue. Une page en cours de chargement est recréée
        // plusieurs fois, et chaque lecture passait par le disque, sur le fil principal.
        let now = Date()
        if let at = noLocalDetail[route], now.timeIntervalSince(at) < 10 { return nil }
        let found: Detail? = switch route {
        case .detail(let kind, let id, _): core.offlineDetail(kind: kind, id: id)
        case .loved: core.offlineDetail(kind: "loved", id: 0)
        case .mix: nil
        }
        if noLocalDetail.count > 40 { noLocalDetail = noLocalDetail.filter { now.timeIntervalSince($0.value) < 10 } }
        noLocalDetail[route] = found == nil ? now : nil
        return found
    }

    @ObservationIgnored private var noLocalDetail: [Route: Date] = [:]

    /// Petit cache : les 12 dernières pages ouvertes (copies hors ligne comprises).
    /// Jour (« AAAA-MM-JJ », heure du téléphone) où chaque page gardée en mémoire a été chargée.
    @ObservationIgnored private var detailDay: [Route: String] = [:]

    private static func day(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    /// Page gardée avec des titres qui n'étaient pas encore sortis à son chargement, et dont la date de sortie est
    /// arrivée : elle est rechargée pour qu'ils se dégrisent tout seuls. Les titres retirés (date déjà passée au
    /// chargement) ne comptent pas : sinon la page serait redemandée à chaque visite.
    private func hasNewReleases(_ detail: Detail, route: Route) -> Bool {
        guard let loaded = detailDay[route] else { return false }
        let today = Self.day()
        guard today > loaded else { return false }
        return detail.tracks.contains { track in
            guard track.unavailable, let release = track.releaseDate.map({ String($0.prefix(10)) }) else { return false }
            return release > loaded && release <= today
        }
    }

    private func cacheDetail(_ detail: Detail, for route: Route) {
        details[route] = detail
        detailDay[route] = Self.day()
        detailOrder.removeAll { $0 == route }
        detailOrder.append(route)
        if detailOrder.count > maxDetails {
            let old = detailOrder.removeFirst()
            details[old] = nil
            detailDay[old] = nil
        }
    }

    func cachedDetail(_ route: Route) -> Detail? {
        // Hors ligne, une copie hors ligne déjà en mémoire suffit : relue sur le disque à chaque fois, elle ralentissait
        // l'ouverture des pages (des milliers de titres convertis sur le fil principal).
        if let hit = details[route], hit.offline || networkSignature != "none" { return hit }
        if networkSignature == "none", let saved = localDetail(route) {
            cacheDetail(saved, for: route)
            return saved
        }
        if let hit = details[route] { return hit }
        // Copie du téléphone gardée en mémoire : la page est recréée souvent pendant son chargement, et une playlist
        // téléchargée de milliers de titres était relue et convertie à chaque fois. La version de Deezer la remplace
        // dès son arrivée (`detail` ne ressert jamais une copie hors ligne quand Deezer répond).
        guard let saved = localDetail(route) else { return nil }
        cacheDetail(saved, for: route)
        return saved
    }

    /// Copie du téléphone relue hors du fil principal (page déjà affichée, voir `detail`).
    private func freshLocalDetail(_ route: Route) async -> Detail? {
        guard let core else { return nil }
        if let at = noLocalDetail[route], Date().timeIntervalSince(at) < 10 { return nil }
        return await Task.detached(priority: .userInitiated) { () -> Detail? in
            switch route {
            case .detail(let kind, let id, _): core.offlineDetail(kind: kind, id: id)
            case .loved: core.offlineDetail(kind: "loved", id: 0)
            case .mix: nil
            }
        }.value
    }

    /// `quiet` : un échec ne s'affiche pas (rien n'a été demandé par l'utilisateur).
    func detail(_ route: Route, force: Bool, quiet: Bool = false) async -> Detail? {
        if !sessionReady || networkSignature == "none" {
            let asked = profileGeneration
            // Avant, sur le fil principal, juste après la même lecture faite pour afficher la page.
            let saved = await freshLocalDetail(route)
            if let saved, asked == profileGeneration, !sessionReady || networkSignature == "none" {
                // Inchangée : celle déjà affichée, sa liste n'est pas refaite.
                if let shown = details[route], shown == saved { return shown }
                cacheDetail(saved, for: route)
                return saved
            }
        }
        // Copie hors ligne gardée pendant une coupure (ou avant l'ouverture de la session) : plus resservie une fois
        // Deezer joignable, sinon la page restait limitée aux titres du téléphone jusqu'à un rafraîchissement manuel.
        // Page MP3 : toujours redemandée (un MP3 importé ou renommé sur l'ordinateur doit y apparaître).
        if !force, let hit = details[route], !hit.offline, !hasNewReleases(hit, route: route), !route.isMp3 { return hit }
        let gen = profileGeneration
        let edits = lovedEdits
        let removals = playlistRemovals
        let result: Detail? = await load(nil as Detail?, quiet: quiet) { core in
            switch route {
            case .detail(let kind, let id, _): return try await core.openDetail(kind: kind, id: id)
            case .mix(let key, _): return try await core.openMix(key: key)
            case .loved:
                return try await core.lovedDetail(fresh: force)
            }
        }
        // Profil changé pendant le chargement : la page s'affiche, mais n'est ni gardée ni reprise ailleurs.
        // Titres aimés demandés avant un « j'aime » : affichés, mais ni gardés ni repris pour les cœurs (le titre tout
        // juste aimé y manque encore).
        // Titre retiré d'une playlist entre-temps : pareil. Avant, gardée, cette réponse le faisait revenir à la visite suivante.
        let stale = (route == .loved && !lovedListCurrent(since: edits)) || removals != playlistRemovals
        if let result, gen == profileGeneration, !stale {
            cacheDetail(result, for: route)
            // Copie hors ligne : seulement les titres du téléphone, pas la liste complète des aimés.
            if case .loved = route, !result.offline {
                let ids = Set(result.tracks.map(\.id))
                if ids != lovedIds { lovedIds = ids }
            }
            // MP3 téléchargés : le cœur leur a donné le nom actuel, la liste des téléchargements suit.
            if route.isMp3, !result.offline {
                if result.tracks.contains(where: { downloadedIds.contains($0.id) }) {
                    forgetOfflineDetails()
                    await refreshDownloadsInBackground()
                }
            }
            if case .detail(let kind, let id, _) = route, !result.offline {
                fillHistoryCover(kind: kind, id: id, cover: result.coverUrl)
                refreshPins([Card(kind: kind, id: id, title: result.title, subtitle: result.subtitle, coverUrl: result.coverUrl,
                                  owned: result.owned, key: "")])
            }
        }
        return result
    }


    // MARK: Catalogue (erreurs affichées une fois, résultat vide)

    func load<T>(_ empty: T, quiet: Bool = false, _ body: (Core) async throws -> T) async -> T {
        guard let core else { return empty }
        do { return try await body(core) } catch {
            let text = describe(error) // toujours : une session refusée ramène à l'écran de connexion
            if !quiet { showToast(text, seconds: 4) }
            return empty
        }
    }

    /// `fresh` : relus chez Deezer (tirer pour actualiser), sans la liste gardée 5 min par le cœur.
    func refreshLoved(fresh: Bool = false) async {
        // Deezer ne répond pas : les cœurs déjà connus restent (une liste vide les effaçait tous).
        let gen = profileGeneration
        for _ in 0..<2 {
            let edits = lovedEdits
            guard let list = await load(nil as [Track]?, { try await $0.loved(fresh: fresh) }), gen == profileGeneration else { return }
            if lovedListCurrent(since: edits) {
                let ids = Set(list.map(\.id))
                if ids != lovedIds { lovedIds = ids }
                return
            }
            // « J'aime » pendant le chargement : redemandée une fois, quand il est envoyé. Avant, à la première ouverture, tous
            // les autres cœurs restaient vides.
            for task in Array(likeTasks.values) { await task.value }
        }
    }

    /// Change à chaque « j'aime » : une liste des titres aimés demandée avant ne remplace plus les cœurs (avant, le cœur
    /// d'un titre aimé pendant le chargement s'éteignait, alors que Deezer l'avait bien enregistré).
    @ObservationIgnored private var lovedEdits = 0
    /// Liste des titres aimés demandée depuis `since` : à jour s'il n'y a eu aucun « j'aime » depuis, ni d'envoi en cours.
    private func lovedListCurrent(since: Int) -> Bool { since == lovedEdits && likeTasks.isEmpty }

    /// Pochettes remplacées dans les listes, par titre (l'image d'origine n'existe plus chez Deezer).
    private(set) var coverFixes: [Int64: String] = [:]

    /// Réparations en cours, par adresse.
    @ObservationIgnored private var coverRepairs: Set<String> = []

    /// Deezer n'a plus cette pochette (voir `CoverLoader.missing`) : les titres qui la montrent en reçoivent une autre.
    /// Avant, toutes les pochettes étaient vérifiées d'avance, 3 requêtes par image (jusqu'à 450 à l'ouverture d'une page,
    /// puis 3 par album écouté), presque toujours pour rien.
    private func repairCover(_ url: String) {
        guard let core, !coverRepairs.contains(url) else { return }
        var seen: Set<Int64> = []
        let shown = details.values.flatMap(\.tracks) + queue + [current].compactMap { $0 }
        let tracks = shown.filter { $0.coverUrl == url && coverFixes[$0.id] == nil && seen.insert($0.id).inserted }
        guard !tracks.isEmpty else { return }
        coverRepairs.insert(url)
        Task {
            let fixes = (try? await core.checkCovers(tracks: tracks)) ?? []
            coverRepairs.remove(url)
            for fix in fixes { coverFixes[fix.id] = fix.coverUrl }
            if fixes.contains(where: { $0.id == current?.id }) { showOnLockScreen(lockScreenStatus) }
        }
    }

    /// Titres aimés depuis l'ouverture de l'app, avec leur date : la page Titres aimés ouverte les ajoute (voir
    /// `DetailView.followHearts`), elle n'a sinon que leur numéro.
    @ObservationIgnored private(set) var justLoved: [Int64: Track] = [:]
    /// Dernier envoi « j'aime » de chaque titre (voir `setLiked`).
    @ObservationIgnored private var likeTasks: [Int64: Task<Void, Never>] = [:]
    /// Numéro du dernier appui sur « j'aime » de chaque titre : un envoi refusé ne défait l'affichage que s'il est le
    /// dernier (sinon il effaçait le choix plus récent, pourtant bien enregistré chez Deezer).
    @ObservationIgnored private var likeGeneration: [Int64: Int] = [:]

    /// `many` : un parmi plusieurs à la suite (voir plus bas), les listes des téléchargements sont relues une fois pour tous.
    func setLiked(_ track: Track, _ liked: Bool, many: Bool = false) {
        guard let core, !track.isEpisode else { return } // pas de « J'aime » pour un épisode de podcast
        let gen = profileGeneration
        let heart = "\(gen)|track|\(track.id)" // par profil
        heartSending(heart, now: lovedIds.contains(track.id))
        // Fiche incomplète (historique, dernière écoute : ni artistes, ni durée ou date) : pas gardée, la page sera relue.
        // Sinon le titre y restait à « 0:00 ».
        justLoved[track.id] = nil
        if liked, !track.artists.isEmpty {
            var added = track
            added.addedAt = UInt64(Date().timeIntervalSince1970)
            justLoved[track.id] = added
        }
        // Tout de suite à l'écran ; annulé si Deezer refuse.
        if liked { lovedIds.insert(track.id) } else { lovedIds.remove(track.id) }
        lovedEdits += 1
        // Page Titres aimés gardée en mémoire : corrigée sur place (en tête, comme chez Deezer). Avant, elle était oubliée, et
        // toute la liste redemandée à la visite suivante.
        if liked, justLoved[track.id] == nil {
            details[.loved] = nil
        } else if var page = details[.loved] {
            page.tracks.removeAll { $0.id == track.id }
            if liked, let added = justLoved[track.id] { page.tracks.insert(added, at: 0) }
            details[.loved] = page
        }
        // Appuis rapides (j'aime puis plus) : envoyés à Deezer l'un après l'autre, dans l'ordre, pour que le dernier
        // choix soit bien celui gardé.
        let previous = likeTasks[track.id]
        likeGeneration[track.id, default: 0] += 1
        let mine = likeGeneration[track.id] ?? 0
        likeTasks[track.id] = Task {
            await previous?.value
            do {
                // Autre profil ouvert pendant l'attente de l'envoi d'avant : celui-ci irait chez lui.
                guard gen == profileGeneration else { throw CancellationError() }
                try await core.setLiked(id: track.id, liked: liked)
                _ = heartSent(heart, accepted: liked)
                // Titres aimés téléchargés : seul ce titre est ajouté ou retiré (avant, toute la liste était rechargée).
                // Titres aimés téléchargés du profil ouvert (le cœur garde ceux de chaque profil à part) : seulement si
                // le profil n'a pas changé entre-temps.
                if gen == profileGeneration {
                    if liked {
                        addDownloadedTrack(kind: "loved", id: 0, track: track, many: many)
                    } else {
                        removeDownloadedTracks(kind: "loved", id: 0, trackIds: [track.id], many: many)
                    }
                }
            } catch {
                // Profil changé entre-temps : ses cœurs à lui ne sont pas touchés. Un appui plus récent sur ce cœur décide
                // seul, voir `heartSent` (avant, l'échec d'un ancien envoi éteignait le cœur d'un titre aimé juste après, chez Deezer).
                if let real = heartSent(heart, accepted: nil), gen == profileGeneration {
                    if real { lovedIds.insert(track.id) } else { lovedIds.remove(track.id) }
                    details[.loved] = nil // sa place et sa date d'avant ne sont plus connues : relue
                    showToast(describe(error), seconds: 4)
                }
            }
            // Dernier envoi pour ce titre terminé : plus rien à attendre, il n'est plus gardé.
            if likeGeneration[track.id] == mine {
                likeTasks[track.id] = nil
                likeGeneration[track.id] = nil
            }
        }
    }

    /// Plusieurs titres aimés, ou plus aimés, d'un coup : 4 envois à la fois. Arrêté au premier refus (message déjà affiché).
    @discardableResult
    func setLiked(_ tracks: [Track], _ liked: Bool) -> Task<Void, Never> {
        let gen = profileGeneration
        let todo = tracks.filter { !$0.isEpisode && lovedIds.contains($0.id) != liked }
        return Task {
            for start in stride(from: 0, to: todo.count, by: 4) {
                guard gen == profileGeneration else { return }
                let group = todo[start..<min(start + 4, todo.count)]
                for track in group { setLiked(track, liked, many: true) }
                for track in group { await likeTasks[track.id]?.value }
                guard group.allSatisfy({ lovedIds.contains($0.id) == liked }) else { return }
            }
        }
    }

    // MARK: Lecture

    /// Pas encore sorti ou retiré, et pas téléchargé : Deezer le refuse. Téléchargé, il se lit quand même (le cœur lit le
    /// fichier du téléphone avant de demander quoi que ce soit à Deezer). Avant, un titre téléchargé puis retiré par Deezer
    /// était sauté sur sa page en ligne, alors qu'il se lisait hors ligne et depuis les Téléchargements.
    func blocked(_ track: Track) -> Bool {
        track.unavailable && !downloadedIds.contains(track.id)
    }

    /// `from` : page d'où la lecture part, envoyée à Deezer avec chaque écoute (voir `playFrom`).
    /// `thenMix` : le mix du titre suit une fois la lecture partie (recherche, voir `followWithMix`).
    func play(_ tracks: [Track], at index: Int, from: PlayFrom? = nil, thenMix: Bool = false) {
        guard tracks.indices.contains(index) else { return }
        // Titres pas encore sortis ou retirés : hors de la file (Deezer les refuse, la lecture s'arrêtait dessus). Le titre
        // demandé lui-même indisponible (« Lecture » d'un album dont le 1er titre n'est pas sorti) : le suivant lisible.
        if tracks.contains(where: { blocked($0) }) {
            let count = tracks.count
            guard let shift = (0..<count).first(where: { !blocked(tracks[(index + $0) % count]) }) else {
                showToast(tr("Pas encore disponible sur Deezer"))
                return
            }
            // Place comptée parmi les titres lisibles qui le précèdent. Avant, retrouvée par son identifiant : un titre en double
            // dans la liste lançait son premier exemplaire, pas celui touché.
            let start = (index + shift) % count
            play(tracks.filter { !blocked($0) }, at: tracks[..<start].filter { !blocked($0) }.count, from: from, thenMix: thenMix)
            return
        }
        guard let core else { return }
        let before = beforePlay()
        pendingRestore = nil
        endSkipBurst()
        activateOutput()
        current = tracks[index]
        isFlow = false
        queueFrom = thenMix ? nil : sourceLine(from)
        startLoading()
        let request = playRequests
        let (ids, id) = (tracks.map(\.id), tracks[index].id)
        resumeEpisodes(tracks)
        notePlaylist(from)
        do {
            try core.play(ids: ids, index: UInt32(index), from: from)
            if thenMix { followWithMix(id, tracks[index].title) }
        } catch CoreError.UnknownTrack {
            // Fiches oubliées par le cœur (grosse page ouverte avant d'autres) : celles de la page suffisent.
            // Avant : « Titre inconnu » et 20 s de chargement sur les titres du haut des grosses listes.
            // Mix demandé après la reprise seulement : avant, demandé avant elle, il était annulé par cette nouvelle lecture.
            let title = tracks[index].title
            Task {
                do {
                    try await core.restoreQueue(tracks: tracks, index: UInt32(index), positionMs: 0, from: from)
                    // Autre lecture demandée entre-temps : le mix irait dans sa file (voir `playHistoryTrack`).
                    if thenMix, request == playRequests { followWithMix(id, title) }
                } catch { playFailed(error, before: before, request: request, showing: id) }
            }
        } catch {
            playFailed(error, before: before, request: request, showing: id)
        }
    }

    /// Dernière playlist écoutée (raccourci de l'icône, voir `QuickAction`). Les titres aimés, une playlist aussi chez Deezer,
    /// ont leur propre raccourci.
    private func notePlaylist(_ from: PlayFrom?) {
        // Nom donné par la page. Avant, cherché dans les pages gardées en mémoire, vidées en arrière-plan : au retour sur une
        // playlist restée ouverte, le raccourci gardait l'ancienne. Numéro 0 : titres aimés, compte pas encore chargé.
        guard let from, from.kind == "playlist", from.id != 0, from.id != account?.lovedPlaylistId, !from.title.isEmpty else { return }
        UserDefaults.standard.set(["\(from.id)", from.title], forKey: ProfileData.key("lastPlaylist"))
    }

    var lastPlaylist: (id: UInt64, title: String)? {
        guard let saved = UserDefaults.standard.stringArray(forKey: ProfileData.key("lastPlaylist")), saved.count == 2,
              let id = UInt64(saved[0]) else { return nil }
        // Renommée depuis : son nom actuel.
        return (id, library[0]?.first { $0.kind == "playlist" && $0.id == id }?.title ?? saved[1])
    }

    /// Raccourci choisi en maintenant l'icône de l'app, pas encore lancé (voir `QuickActionRunner`).
    var quickAction: QuickAction?
    /// Fenêtre « Reconnaître une musique » ouverte (voir `RecognizeSheet`).
    var recognizing = false

    /// Flow lancé depuis l'icône : repris s'il est déjà en cours. App tout juste ouverte : la session Deezer d'abord (10 s au
    /// plus), sinon Deezer refuserait.
    func startFlow() async {
        let request = playRequests
        for _ in 0..<40 where !sessionReady && loggedIn == true && networkSignature != "none" {
            try? await Task.sleep(for: .milliseconds(250))
        }
        // Autre lecture lancée pendant l'attente : elle reste. Avant, Flow la remplaçait.
        guard loggedIn == true, request == playRequests else { return }
        if isFlow, current != nil {
            if !isPlaying, !loading { toggle() }
        } else {
            playFlow()
        }
    }

    /// État d'avant une lecture demandée, remis par `playFailed` si rien n'a démarré.
    private func beforePlay() -> (current: Track?, isFlow: Bool, from: String?, restore: LastSession?) {
        // Flow encore en chargement (titre provisoire) : c'est ce qui jouait avant lui qui revient si la lecture suivante
        // échoue. Avant, le titre provisoire revenait, et le mini-lecteur restait bloqué sur « Flow – Chargement… ».
        // Pareil pour un mix ou un titre de l'historique pas encore arrivé. L'ancienne musique a pu avancer : son titre actuel.
        guard let waited, let before = stillWaited else { return (current, isFlow, queueFrom, pendingRestore) }
        return ([0, waited.showing].contains(current?.id) ? before.current : current, before.isFlow, before.from, before.restore)
    }

    /// Flow, mix ou titre de l'historique demandé à Deezer : ce qui jouait avant lui, le titre affiché en l'attendant,
    /// le numéro de sa demande et celui de la file affichée à ce moment.
    @ObservationIgnored private var waited: (before: (current: Track?, isFlow: Bool, from: String?, restore: LastSession?), showing: Int64?, request: Int, queue: Int)?

    /// Ce qui jouait avant la lecture demandée, tant qu'elle n'est pas arrivée (ni nouvelle file, ni autre demande).
    private var stillWaited: (current: Track?, isFlow: Bool, from: String?, restore: LastSession?)? {
        guard let waited, current?.id == 0 || (waited.request == playRequests && waited.queue == queueGeneration) else { return nil }
        return waited.before
    }

    /// Lecture demandée abandonnée pour un titre de la file d'avant : elle garde son origine, et son état Flow. Avant, un mix
    /// abandonné laissait « du mix de … » sur l'ancienne file, et un Flow n'était plus reconnu (sa carte en relançait un).
    /// Flow abandonné, à l'inverse, marquait tout l'album (répétition et aléatoire cachés).
    private func backToQueue() {
        // File déjà arrivée, son premier titre pas encore : c'est elle qui joue. Avant, « suivant » à ce moment faisait passer
        // le nouveau Flow pour l'album d'avant.
        guard let before = stillWaited, waited?.queue == queueGeneration else { return }
        isFlow = before.isFlow
        queueFrom = before.from
    }

    /// Rien n'a démarré : le titre qui joue reste affiché (écran verrouillé aussi), le Flow reste marqué, et une
    /// dernière écoute en attente reste reprenable (avant : le bouton lecture ne faisait plus rien).
    /// `request` : `playRequests` juste après la demande ; `id` : le titre affiché en l'attendant.
    private func playFailed(_ error: Error, before: (current: Track?, isFlow: Bool, from: String?, restore: LastSession?), request: Int, showing id: Int64?) {
        // Autre lecture demandée depuis : elle garde son indicateur de chargement, et pas de message pour une demande
        // abandonnée. Avant, reconnue au titre affiché : si l'ancienne musique passait au titre suivant pendant que Flow
        // chargeait, l'échec de Flow était ignoré et l'album restait marqué Flow (ni répétition, ni aléatoire).
        guard request == playRequests else { return }
        loading = false
        if current?.id == id { current = before.current } // sinon, l'ancienne musique a avancé : son titre est déjà affiché
        isFlow = before.isFlow
        queueFrom = before.from
        pendingRestore = before.restore ?? unsentSession // reprise abandonnée pour elle : le cœur n'a toujours pas de file
        // État réel du moteur relu (l'état gardé pouvait dater de plusieurs minutes : la barre de l'écran
        // verrouillé reculait).
        refreshStatus()
        if sleepTimer == .trackEnd { scheduleSleep() } // l'ancien titre continue (voir `startLoading`)
        showToast(describe(error), seconds: 4)
    }

    /// Appui sur Flow (accueil, bibliothèque) : Flow déjà en cours, pause ou reprise ; en chargement, rien. Avant, un nouveau
    /// Flow repartait de zéro.
    func tapFlow() {
        guard isFlow, current != nil else { playFlow(); return }
        if !loading { toggle() }
    }

    func playFlow() {
        guard let core else { return }
        let before = beforePlay()
        pendingRestore = nil
        endSkipBurst()
        activateOutput()
        isFlow = true
        // Le Flow met un moment à arriver (recommandations, puis premier titre) : le mini-lecteur s'affiche aussitôt,
        // en chargement, au lieu de rien (on ne savait pas si l'appui avait été pris en compte).
        current = Track(id: 0, title: "Flow", artist: tr("Chargement…"), album: "", durationS: 0, coverUrl: nil,
                        quality: nil, artistId: 0, albumId: 0, addedAt: nil, releaseDate: nil, artists: [])
        startLoading()
        let request = playRequests
        waited = (before, 0, request, queueGeneration)
        Task {
            do {
                try await core.playFlow()
            } catch {
                playFailed(error, before: before, request: request, showing: 0)
            }
        }
    }

    /// Titres refusés depuis l'ouverture de l'app (« Je n'aime pas », en Flow).
    private(set) var disliked: Set<Int64> = []

    /// « Je n'aime pas » : titre suivant, et Deezer ne recommande plus celui-ci. Déjà refusé : annulé.
    func toggleDislike(_ track: Track) {
        guard let core, track.id > 0 else { return }
        let id = track.id
        let banned = !disliked.contains(id)
        if banned {
            disliked.insert(id)
            next()
        } else {
            disliked.remove(id)
        }
        Task {
            do {
                try await core.banTrack(id: id, banned: banned)
                showToast(banned ? tr("Flow ne proposera plus ce titre") : tr("Flow pourra reproposer ce titre"))
            } catch {
                if banned { disliked.remove(id) } else { disliked.insert(id) }
                showToast(describe(error), seconds: 4)
            }
        }
    }

    /// « Ne plus recommander cet artiste », en Flow : au premier titre d'un autre artiste tout de suite, puis la suite de Flow est
    /// redemandée sans lui. Rien à sauter si Flow est passé à un autre artiste pendant que la bulle était ouverte.
    func refuseArtist(_ artist: ArtistRef) {
        guard let core, artist.id != 0 else { return }
        for _ in queue {
            guard let now = current, now.credited.contains(where: { $0.id == artist.id }) else { break }
            next()
            if current?.id == now.id { break } // bout de la file : le cœur décide
        }
        Task {
            do {
                try await core.banArtist(id: Int64(artist.id), banned: true)
                showToast(tr("Flow ne proposera plus %@", artist.name))
            } catch {
                showToast(describe(error), seconds: 4)
                return
            }
            guard isFlow else { return }
            // Plusieurs titres sautés : le dernier choix part 0,18 s après (voir `skip`), et il vise la file d'avant.
            if let skipWindow { await skipWindow.value }
            // Sans réponse : l'artiste est refusé quand même, seuls les quelques titres déjà reçus restent.
            try? await core.renewFlow()
        }
    }

    /// Titres et artistes refusés, ici ou dans l'app officielle.
    func refused() async throws -> RefusedList {
        guard let core else { throw CoreError.Player }
        return try await core.refused()
    }

    /// Deezer peut de nouveau recommander ce titre ou cet artiste.
    func allowAgain(_ id: Int64, artist: Bool) async throws {
        guard let core else { throw CoreError.Player }
        if artist {
            try await core.banArtist(id: id, banned: false)
        } else {
            try await core.banTrack(id: id, banned: false)
            disliked.remove(id)
        }
    }

    func flowStyles(all: Bool) async throws -> FlowStyles {
        guard let core else { throw CoreError.Player }
        return try await core.flowStyles(all: all)
    }

    /// Styles du titre en cours, mis en avant dans « Personnaliser Flow ».
    var currentFlowStyles: [String] { current.flatMap { core?.flowStylesOf(id: $0.id) } ?? [] }

    /// Styles du Flow enregistrés sur le compte (`nil` : ceux choisis par Deezer), puis la suite du Flow est redemandée : avant
    /// ses prochains titres venaient encore des anciens styles. Le titre en cours continue.
    func setFlowStyles(_ styles: [FlowStyle]?) async throws {
        guard let core else { throw CoreError.Player }
        try await core.setFlowStyles(styles: styles)
        guard isFlow else { return }
        Task { do { try await core.renewFlow() } catch { showToast(describe(error), seconds: 4) } }
    }

    /// Lance le mix inspiré d'un titre (« Mixes inspirés par » de l'accueil).
    func playTrackMix(_ id: UInt64, title: String) {
        guard let core else { return }
        let before = beforePlay()
        // Titre affiché au moment de la demande (le titre provisoire de Flow s'il charge encore). Avant, c'était le titre
        // d'avant Flow : un mix en échec pendant le chargement de Flow ne montrait aucun message, et le chargement restait 20 s.
        let showing = current?.id
        pendingRestore = nil
        endSkipBurst()
        activateOutput()
        isFlow = false
        queueFrom = tr("du mix de %@", title)
        startLoading()
        let request = playRequests
        waited = (before, showing, request, queueGeneration)
        Task {
            do { try await core.playTrackMix(id: Int64(id)) } catch { playFailed(error, before: before, request: request, showing: showing) }
        }
    }

    /// Décidé d'après l'état réel du moteur : un appui (app, écran verrouillé, écouteurs) fait toujours ce qu'on attend,
    /// même si l'affichage a une fraction de seconde de retard.
    func toggle() {
        let playing = core?.status().playing ?? status.playing
        if playing { pause() } else { resume() }
    }

    /// Session audio activée avant de lancer un titre ; sortie rouverte si iOS l'a arrêtée (appel terminé sans
    /// reprise) : sans ça, le nouveau titre pouvait rester muet.
    private func activateOutput() {
        resumePolicy.userDecided()
        AudioSession.activate()
        guard needsReopen, let core else { return }
        needsReopen = false
        core.audioResumed(shouldResume: false)
    }

    func resume() {
        resumePolicy.userDecided() // appui de l'utilisateur : il décide, plus de reprise automatique en attente
        needWholeQueue()
        // Reprise partie, jamais arrivée : l'appui la relance. Pas si une autre lecture a été demandée depuis : avant, Flow en
        // pause ou lent à charger (plus de 20 s), l'ancienne écoute partait à sa place.
        if let last = pendingRestore ?? (!loading && restoreRequest == playRequests ? unsentSession : nil) {
            // Position gardée, pas celle affichée : le moteur, encore vide, a pu la remettre à 0:00.
            restoreLastSession(last, index: shownIndex, position: last.positionMs)
            return
        }
        AudioSession.activate()
        if needsReopen, let core {
            needsReopen = false
            core.audioResumed(shouldResume: true)
        } else {
            attempt { try $0.resume() }
        }
        // Le cœur a quelque chose à jouer : moteur lancé tout de suite (voir `AudioOutput.resumeNow`). Hors de l'app, attendu
        // avant de mettre l'écran verrouillé à jour : iOS y montre l'état réel du son.
        if core?.status().playing == true {
            AudioOutput.resumeNow(wait: UIApplication.shared.applicationState != .active)
        }
        refreshStatus()
    }

    /// Le moteur audio d'iOS a refusé de redémarrer : pause côté cœur, sans effacer les reprises automatiques prévues
    /// (ce n'est pas un choix de l'utilisateur). Un appui sur lecture relance le moteur.
    func outputGaveUp() {
        core?.audioInterrupted() // et pas `pause` : Flow encore attendu de Deezer partirait en pause (voir `Core.launch`)
        refreshStatus()
    }

    func pause() {
        resumePolicy.userDecided()
        defer { saveLastSession() } // position de la pause gardée pour la reprise au lancement
        // Titre encore en chargement : il arrivera en pause, sans départ du son à attendre. Avant, la roue tournait jusqu'à
        // 20 s à la place du bouton lecture (écouteurs retirés, pause de l'écran verrouillé…).
        if loading { loadingTimeout?.cancel(); loading = false }
        attempt { try $0.pause() }
        refreshStatus()
    }
    func next() { skip(1) }

    func previous() {
        if restoreReplaced { return }
        needWholeQueue()
        // Dernière écoute pas encore relancée (moteur vide) : retour au début du titre gardé, pas un appel au cœur.
        // Seulement sur le titre gardé : après un « suivant », sa position est encore celle affichée.
        if let last = pendingRestore ?? unsentSession {
            if shownIndex == 0 || (shownIndex == last.index && position(at: Date()) > 3) {
                restoreLastSession(last, index: shownIndex, position: 0)
            } else {
                skip(-1)
            }
            return
        }
        // Plus de 3 s de lecture : retour au début du titre (le cœur s'en charge).
        if skipTarget == nil, position(at: Date()) > 3 {
            // Demandé pendant le fondu de la minuterie : pas pris pour la répétition du titre (voir `scheduleSleep`), qui arrêtait la musique.
            if sleepTimer == .trackEnd { cancelSleepTask() }
            attempt { try $0.previous() }
            return
        }
        skip(-1)
    }

    /// Titre visé pendant une rafale d'appuis sur suivant / précédent, et dernier envoyé au cœur.
    @ObservationIgnored private var skipTarget: Int?
    @ObservationIgnored private var sentTarget: Int?
    @ObservationIgnored private var skipWindow: Task<Void, Never>?

    /// Rafale de suivant / précédent encore ouverte : abandonnée par une nouvelle lecture. Sinon, à sa fin (180 ms), elle
    /// envoyait son titre dans la nouvelle file (un autre titre partait), et les annonces du titre demandé étaient
    /// ignorées en attendant. Avant, seul l'appui sur un titre de la file l'abandonnait.
    private func endSkipBurst() {
        skipWindow?.cancel()
        skipWindow = nil
        skipTarget = nil
        sentTarget = nil
        awaiting = nil
    }

    /// Le premier appui part tout de suite ; les suivants (dans les 180 ms) sont regroupés en un seul saut
    /// vers le bon titre, au lieu de faire charger au cœur chaque titre intermédiaire.
    private func skip(_ delta: Int) {
        if restoreReplaced { return }
        needWholeQueue()
        if let last = pendingRestore ?? unsentSession {
            // `shownIndex` : le titre déjà visé par un premier appui, si la reprise est en route.
            if queue.indices.contains(shownIndex + delta) {
                restoreLastSession(last, index: shownIndex + delta, position: 0)
            } else if delta > 0, repeatMode == .all {
                restoreLastSession(last, index: 0, position: 0) // file répétée : retour au premier (avant, rien ne se passait)
            }
            return
        }
        let target = (skipTarget ?? awaitedIndex ?? queueIndex) + delta
        guard queue.indices.contains(target) else {
            // Bout de la file (Flow, répétition) : le cœur décide, une fois par rafale.
            if skipTarget == nil { attempt { try delta > 0 ? $0.next() : $0.previous() } }
            return
        }
        activateOutput()
        backToQueue()
        current = queue[target]
        shownIndex = target
        startLoading()
        showOnLockScreen(Status(playing: false, positionMs: 0, durationMs: 0), sharp: false)
        if skipWindow == nil {
            attempt { try $0.queuePlay(index: UInt32(target), id: queue[target].id) }
            sentTarget = target
            awaiting = (target, Date())
        }
        skipTarget = target
        skipWindow?.cancel()
        skipWindow = Task {
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            if let t = skipTarget, t != sentTarget, queue.indices.contains(t) {
                attempt { try $0.queuePlay(index: UInt32(t), id: queue[t].id) }
                awaiting = (t, Date())
            }
            skipTarget = nil
            sentTarget = nil
            skipWindow = nil
        }
    }

    /// Mêmes informations affichées (le cœur renvoie souvent le même titre plusieurs fois à chaque changement).
    private static func sameTrack(_ a: Track, _ b: Track) -> Bool {
        a.id == b.id && a.title == b.title && a.artist == b.artist && a.album == b.album && a.durationS == b.durationS
            && a.coverUrl == b.coverUrl && a.quality == b.quality && a.artistId == b.artistId && a.albumId == b.albumId
            && a.artists.count == b.artists.count && a.explicit == b.explicit
    }

    /// Mise à jour d'un seul titre de la file (artistes complétés, pochette réparée) : remplacé là où il apparaît.
    private func updateQueued(_ track: Track) {
        for i in queue.indices where queue[i].id == track.id && !Self.sameTrack(queue[i], track) { queue[i] = track }
    }

    /// Titre demandé au cœur et pas encore confirmé par lui (sur réseau lent, il le résout avant de répondre). Un nouvel
    /// appui sur « suivant » part de lui, pas de l'ancien titre : avant, le 2e appui redemandait le même titre.
    /// Oublié au bout de 20 s (titre impossible à charger : le cœur ne le confirmera jamais).
    @ObservationIgnored private var awaiting: (index: Int, at: Date)?
    /// File modifiée avant la confirmation du titre demandé : sa place suit. Sinon, il n'était plus reconnu une fois lancé.
    private func shiftAwaited(_ shift: (Int) -> Int) {
        guard skipTarget != nil || awaiting != nil else { return }
        skipTarget = skipTarget.map(shift)
        sentTarget = sentTarget.map(shift)
        awaiting = awaiting.map { (index: shift($0.index), at: $0.at) }
        shownIndex = shift(shownIndex)
    }

    private var awaitedIndex: Int? {
        guard let a = awaiting, Date().timeIntervalSince(a.at) < 20 else { return nil }
        return a.index
    }

    func seek(seconds: Double) {
        episodeWait = nil // déplacé à la main : ce choix compte tout de suite
        let ms = UInt64(max(0, seconds) * 1000)
        // Dernière écoute pas encore relancée : la position choisie servira à la reprise, gardée aussi sur le disque (comme
        // une modification de la file, voir `editPendingQueue`). Avant, seulement en mémoire : l'app fermée par iOS, elle
        // reprenait à l'ancienne position (`saveLastSession` ne réécrit pas une reprise en attente).
        // Reprise déjà en route : renvoyée avec cette position. Avant, elle arrivait à l'ancienne.
        if pendingRestore != nil {
            pendingRestore?.positionMs = ms
            pendingRestore?.save(wait: false)
            // Profil changé depuis la dernière écriture : la file entière aussi. Avant, il n'en avait que le morceau de `save`.
            if !restoreIsPartial, queueProfile != Self.savedProfile {
                queueProfile = Self.savedProfile
                LastSession.saveQueue(queue)
            }
        } else if loading, restoreRequest == playRequests, var last = unsentSession {
            last.index = shownIndex
            last.positionMs = ms
            last.save(wait: false)
            restoreLastSession(last, index: last.index, position: ms)
        } else {
            attempt { try $0.seek(ms: ms) }
        }
        // Le curseur reste là où on l'a lâché, sans attendre le moteur.
        status = Status(playing: status.playing, positionMs: ms, durationMs: status.durationMs)
        statusAt = Date()
        if sleepTimer == .trackEnd {
            cancelSleepTask() // déplacé à la main : pas pris pour un titre qui se répète (voir `scheduleSleep`)
            scheduleSleep()
        }
    }

    /// Podcast : recule ou avance de quelques secondes, sans dépasser la fin de l'épisode.
    func jump(by seconds: Double) {
        guard !loading else { return } // position pas encore connue
        let end = Double(status.durationMs) / 1000
        let target = position(at: Date()) + seconds
        seek(seconds: end > 0 ? min(target, end - 1) : target)
    }

    // MARK: Minuterie de sommeil

    /// Arrêt de la musique à la fin du titre en cours, tout de suite ou une fois le délai passé (voir `sleepAfterTrack`).
    /// Désactivée par défaut, jamais gardée d'un lancement à l'autre ; réglée dans la bulle « Son » du lecteur.
    enum SleepTimer: Hashable {
        case minutes(Int)
        case trackEnd
    }
    private(set) var sleepTimer: SleepTimer?
    /// Échéance d'une minuterie en minutes (décompte affiché dans la bulle « Son »).
    private(set) var sleepAt: Date?
    @ObservationIgnored private var sleepTask: Task<Void, Never>?
    /// « Fin du titre » : titre et heure d'arrêt de la tâche en cours (voir `scheduleSleep`).
    @ObservationIgnored private var sleepPlan: (id: Int64, end: Date)?
    /// Délai passé, fin du titre attendue (voir `sleepAfterTrack`), et depuis quand la musique est arrêtée avant cette fin.
    @ObservationIgnored private var sleepOverdue = false
    @ObservationIgnored private var sleepQuietSince: Date?
    /// Volume pendant le fondu de fin (1 : normal).
    @ObservationIgnored private var sleepVolume: Float = 1
    /// Le son baisse doucement pendant ces secondes avant la pause (pas d'arrêt net).
    private static let sleepFade: Double = 8

    func setSleepTimer(_ timer: SleepTimer?) {
        cancelSleepTask()
        sleepTimer = timer
        sleepAt = nil
        sleepOverdue = false
        sleepQuietSince = nil
        restoreSleepVolume()
        switch timer {
        case .minutes(let m)?:
            sleepAt = Date().addingTimeInterval(Double(m) * 60)
            showToast(audibleEpisode == nil ? tr("Dans %@ min, la musique s'arrêtera à la fin du titre", "\(m)") : tr("La musique s'arrêtera dans %@ min", "\(m)"),
                      seconds: 3)
        case .trackEnd?:
            showToast(tr("La musique s'arrêtera à la fin du titre"))
        case nil:
            break
        }
        scheduleSleep()
    }

    /// Une seule tâche qui dort jusqu'à l'échéance (aucun réveil régulier), puis 8 s de fondu. Fin du titre : refaite à
    /// chaque changement (autre titre, saut, pause, reprise) ; rien ne tourne en pause.
    private func scheduleSleep() {
        let delay: Double
        switch sleepTimer {
        case .minutes?:
            guard let at = sleepAt else { return }
            delay = at.timeIntervalSinceNow
        case .trackEnd?:
            // En pause : le son est déjà coupé, le volume revient à la normale pour la reprise. Titre demandé en chargement : pareil,
            // l'échéance est refaite à son départ. Avant, « suivant » pendant le fondu le mettait aussitôt en pause.
            guard status.playing, !loading, status.durationMs > 0, let id = current?.id else {
                if sleepOverdue, sleepQuietSince == nil { sleepQuietSince = Date() }
                cancelSleepTask()
                restoreSleepVolume()
                return
            }
            // Délai passé, puis musique arrêtée plus d'un quart d'heure : minuterie oubliée. Avant, elle restait armée : la musique
            // relancée le lendemain s'arrêtait à la fin du premier titre. Plus court (écouteurs remis, appel, tunnel) : gardée.
            if let quiet = sleepQuietSince, quiet.timeIntervalSinceNow < -900 {
                setSleepTimer(nil)
                return
            }
            sleepQuietSince = nil
            // Avec le fondu enchaîné, le titre suivant commence avant la fin : arrêt juste avant lui.
            delay = (Double(status.durationMs) / 1000 - position(at: Date()) - (fadesIntoNext ? Double(crossfade) : 0)) / playRate - 0.3
            let end = Date().addingTimeInterval(delay)
            // Même titre, même échéance (à 1 s près) : la tâche en cours continue. Avant, chaque état envoyé pendant la
            // lecture la relançait : le fondu recommençait sans fin, la pause n'arrivait jamais, et les titres suivants
            // continuaient à jouer sans le son.
            if sleepTask != nil, let plan = sleepPlan, plan.id == id, abs(plan.end.timeIntervalSince(end)) < 1 { return }
            // Titre fini pendant le fondu (durée annoncée un peu plus longue que le son) : c'était la fin demandée, la
            // musique s'arrête maintenant. Avant, le titre suivant jouait en entier à plein volume. « Répéter » : le même titre,
            // reparti de son début juste à l'échéance.
            let looped = repeatMode != .off && position(at: Date()) < 5
            if let plan = sleepPlan, sleepVolume < 1, plan.id != id || (looped && plan.end.timeIntervalSinceNow < 2) {
                cancelSleepTask()
                finishSleep()
                return
            }
            sleepPlan = (id, end)
            // Nouvelle échéance (déplacement dans le titre pendant le fondu…) : le son revient d'abord à la normale,
            // sinon le nouveau fondu partait du volume déjà baissé et la suite jouait à 20 %.
            sleepTask?.cancel()
            restoreSleepVolume()
        case nil:
            cancelSleepTask()
            restoreSleepVolume()
            return
        }
        sleepTask?.cancel()
        sleepTask = Task { [weak self] in
            let fade = min(Self.sleepFade, max(delay, 0))
            try? await Task.sleep(for: .seconds(max(delay - fade, 0)))
            guard !Task.isCancelled else { return }
            // Réveillé après l'échéance, et non 8 s avant : l'app était suspendue (musique en pause), la minuterie est oubliée.
            // Avant, appuyer sur lecture le lendemain relançait la musique, qui baissait puis s'arrêtait au bout de 8 s.
            if let at = self?.sleepAt, at.timeIntervalSinceNow < -1 {
                self?.setSleepTimer(nil)
                return
            }
            // Délai choisi : le titre en cours ira jusqu'au bout. Avant, il était coupé en plein milieu. Un épisode de podcast,
            // lui, peut durer encore une heure : il s'arrête à l'heure dite, comme avant.
            if case .minutes? = self?.sleepTimer, self?.audibleEpisode == nil {
                try? await Task.sleep(for: .seconds(fade))
                guard !Task.isCancelled else { return }
                self?.sleepAfterTrack()
                return
            }
            // Le son baisse par petits pas (5 par seconde), en courbe : la fin s'entend comme un vrai fondu.
            let steps = max(Int(fade * 5), 1)
            let from = self?.sleepVolume ?? 1
            for i in 0..<steps {
                guard !Task.isCancelled, let self else { return }
                let left = 1 - Double(i + 1) / Double(steps)
                self.sleepVolume = from * Float(left * left)
                self.core?.setVolume(volume: self.sleepVolume)
                try? await Task.sleep(for: .milliseconds(200))
            }
            guard !Task.isCancelled, let self else { return }
            self.finishSleep()
        }
    }

    /// Délai passé : la suite est la même que « Fin du titre ». Rien ne joue (pause, appel en cours) : arrêt tout de suite, sinon
    /// la musique repartait seule après l'appel.
    private func sleepAfterTrack() {
        guard status.playing || loading else { finishSleep(); return }
        sleepTimer = .trackEnd
        sleepAt = nil
        sleepOverdue = true
        scheduleSleep()
    }

    private func cancelSleepTask() {
        sleepTask?.cancel()
        sleepTask = nil
        sleepPlan = nil
    }

    /// Le titre en cours finira en fondu dans le suivant : pas le dernier de la file, ni un titre répété, ni avec un podcast (voir
    /// `maybe_prefetch` dans dz-core). Avant, la minuterie les arrêtait jusqu'à 10 s trop tôt.
    private var fadesIntoNext: Bool {
        guard crossfade > 0, current?.isEpisode != true, isFlow || repeatMode != .one else { return false }
        let next = queueIndex + 1 < queue.count || isFlow || repeatMode != .all ? queueIndex + 1 : 0
        return next != queueIndex && queue.indices.contains(next) && !queue[next].isEpisode
    }

    private func finishSleep() {
        sleepTask = nil
        sleepPlan = nil
        sleepTimer = nil
        sleepAt = nil
        sleepOverdue = false
        sleepQuietSince = nil
        pause()
        // Volume normal une fois le son coupé (la pause le fait descendre à zéro) : la reprise se fait normalement.
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            self?.restoreSleepVolume()
        }
    }

    private func restoreSleepVolume() {
        guard sleepVolume < 1 else { return }
        sleepVolume = 1
        core?.setVolume(volume: 1)
    }

    func queueAdd(_ tracks: [Track], next: Bool) {
        resumeEpisodes(tracks)
        let pending = editPendingQueue { queue, index in queue.insert(contentsOf: tracks, at: next ? index + 1 : queue.count) }
        if !pending, let core {
            let ids = tracks.map(\.id)
            // Fiche oubliée par le cœur : redemandée à Deezer avant l'ajout (d'où l'attente).
            Task {
                do { try await core.queueAdd(ids: ids, next: next) } catch { showToast(describe(error), seconds: 4) }
            }
        }
        showToast(next ? tr("Lu juste après") : tr("Ajouté à la file"))
    }

    /// « Lire à partir de » : le titre en cours continue, puis la liste à partir de `index`, dans l'ordre (la suite de la file
    /// est remplacée). Rien en cours (ou dernière écoute pas encore relancée, Flow en chargement) : la liste est lancée là.
    func continueFrom(_ tracks: [Track], at index: Int, from: PlayFrom?) {
        guard tracks.indices.contains(index), let core else { return }
        guard current != nil, current?.id != 0, unsentSession == nil else { play(tracks, at: index, from: from); return }
        // Titres pas encore sortis ou retirés : hors de la file, comme pour une lecture (Deezer les refuse).
        let rest = tracks[index...].filter { !blocked($0) }
        guard let first = rest.first else { return }
        resumeEpisodes(Array(rest))
        let request = playRequests
        Task {
            do {
                try await core.continueWith(ids: rest.map(\.id), from: from)
                guard request == playRequests else { return } // autre lecture lancée entre-temps : la file est la sienne
                isFlow = false // la suite n'est plus le Flow (le cœur l'arrête aussi)
                queueFrom = sourceLine(from)
                showToast(tr("Ensuite : %@", first.title))
            } catch { showToast(describe(error), seconds: 4) }
        }
    }

    /// Oublie les copies hors ligne gardées en mémoire (session rouverte, réseau revenu).
    private func forgetOfflineDetails() {
        noLocalDetail = [:] // téléchargements changés : une page sans copie peut en avoir une maintenant
        let stale = details.filter { $0.value.offline }.map(\.key)
        guard !stale.isEmpty else { return }
        for route in stale { details[route] = nil }
        detailOrder.removeAll { stale.contains($0) }
    }

    /// Oublie la page gardée en mémoire d'une playlist / d'un album, quel que soit le titre sous lequel elle a été ouverte.
    private func forgetDetail(kind: String, id: UInt64) {
        let stale = details.keys.filter {
            if case .detail(let k, let i, _) = $0 { return k == kind && i == id }
            return false
        }
        for route in stale { details[route] = nil }
        detailOrder.removeAll { stale.contains($0) }
    }

    private func trimMemory() {
        details = [:]
        detailOrder = []
        detailDay = [:]
        lyricsCache = [:]
    }

    /// Ouvre une page depuis le lecteur plein écran (qui se ferme), dans l'onglet affiché.
    func navigate(_ route: Route) {
        showFullPlayer = false
        requestedRoute = route
    }

    func showToast(_ text: String, seconds: Double = 2) {
        toast = text
        UIAccessibility.post(notification: .announcement, argument: text) // VoiceOver lit aussi le message
        toastGeneration += 1
        let generation = toastGeneration
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            if toastGeneration == generation { toast = nil }
        }
    }

    /// Playlists où l'on peut ajouter un titre (les siennes, hors Coups de cœur).
    var ownedPlaylists: [Card] { (library[0] ?? []).filter { $0.kind == "playlist" && $0.owned } }

    /// Image de « Coups de cœur » choisie sur Deezer (nil = cœur par défaut).
    var lovedCover: String? {
        customCovers["loved"]
            ?? lovedCard?.coverUrl
            ?? (library[0] ?? []).first { $0.kind == "loved" }?.coverUrl
            ?? home?.lazy.flatMap(\.items).first { $0.kind == "loved" }?.coverUrl
    }

    /// Fiche « Coups de cœur » demandée directement à Deezer (son image ne dépend pas de la liste des playlists).
    private(set) var lovedCard: Card?

    private func refreshLovedCard() async {
        guard let core else { return }
        let gen = profileGeneration
        if let card = try? await core.lovedCard(), gen == profileGeneration { lovedCard = card }
    }

    /// Pochettes perso (clé : `CustomCovers.key`, valeur : adresse du fichier sur le téléphone).
    private(set) var customCovers: [String: String] = CustomCovers.load()
    /// Élément dont on choisit la pochette (sélecteur de photos ouvert).
    var coverTarget: Card?
    var pickingCover = false

    /// Pochette à afficher : la perso si elle existe, sinon celle de Deezer.
    func coverURL(_ card: Card) -> String? {
        if card.kind == "loved" { return lovedCover }
        return CustomCovers.key(card).flatMap { customCovers[$0] } ?? card.coverUrl
    }

    func coverURL(kind: String, id: UInt64, fallback: String?) -> String? {
        if kind == "loved" { return lovedCover ?? fallback }
        return CustomCovers.key(kind: kind, id: id).flatMap { customCovers[$0] } ?? fallback
    }

    func hasCustomCover(_ card: Card) -> Bool { CustomCovers.key(card).map { customCovers[$0] != nil } ?? false }

    func chooseCover(for card: Card) {
        coverTarget = card
        pickingCover = true
    }

    /// Image choisie : recadrée et enregistrée en tâche de fond, puis affichée partout.
    func setCustomCover(_ card: Card, data: Data) async {
        guard let key = CustomCovers.key(card) else { return }
        if coverOnDeezer(card) {
            if await sendCover(data, playlist: card.id, key: key) { showToast(tr("Pochette changée")) }
            return
        }
        guard await saveCustomCover(data, key: key) else {
            showToast(tr("Image illisible : choisis une autre photo."), seconds: 4)
            return
        }
        showToast(tr("Pochette changée sur ce téléphone"))
    }

    /// Image enregistrée pour cette clé et affichée partout ; `false` si elle est illisible.
    private func saveCustomCover(_ data: Data, key: String) async -> Bool {
        let url = await Task.detached(priority: .userInitiated) { CustomCovers.save(data, key: key) }.value
        guard let url else { return false }
        customCovers[key] = url
        CustomCovers.store(customCovers)
        return true
    }

    /// Image propre à ce téléphone retirée (fichier compris) : celle de Deezer revient.
    private func dropCustomCover(_ key: String) {
        guard customCovers[key] != nil else { return }
        customCovers[key] = nil
        CustomCovers.store(customCovers)
        CustomCovers.remove(key: key)
    }

    /// Ses propres playlists (aussi épinglées, dont la carte ne dit pas à qui elles sont) : pochette changée chez Deezer,
    /// partout (app Deezer, site, autres appareils). Avant, sur ce téléphone seulement, alors que le cœur savait l'envoyer.
    /// Les autres (titres aimés, playlists suivies, Flow) : sur ce téléphone, Deezer ne permet pas de changer la leur.
    private func coverOnDeezer(_ card: Card) -> Bool {
        card.kind == "playlist" && (card.owned || ownedPlaylists.contains { $0.id == card.id })
    }

    /// Pochette d'une de ses playlists envoyée chez Deezer, et gardée aussi sur ce téléphone (même image) : affichée tout
    /// de suite partout ici, page ouverte comprise, sans attendre l'envoi ni l'image de Deezer. Refusée : retirée,
    /// l'ancienne revient, message affiché. `true` si Deezer l'a prise.
    /// shortcut: changée ensuite ailleurs (app Deezer, site), ce téléphone garde celle envoyée d'ici jusqu'à « Pochette
    /// d'origine » ou un nouveau changement ; à revoir si ça gêne (comparer avec celle de Deezer à chaque relecture).
    private func sendCover(_ data: Data, playlist id: UInt64, key: String) async -> Bool {
        guard let core else { return false }
        _ = await saveCustomCover(data, key: key)
        do {
            try await core.playlistSetPicture(playlistId: id, jpeg: data)
            return true
        } catch {
            dropCustomCover(key)
            showToast(describe(error), seconds: 4)
            return false
        }
    }

    func removeCustomCover(_ card: Card) {
        guard let key = CustomCovers.key(card) else { return }
        // Ses playlists : celle faite par Deezer remise chez Deezer (et l'éventuelle image gardée ici avant, retirée).
        if coverOnDeezer(card), let core {
            Task {
                do {
                    try await core.playlistResetPicture(playlistId: card.id)
                } catch {
                    showToast(describe(error), seconds: 4)
                    return
                }
                forgetDetail(kind: "playlist", id: card.id)
                await loadLibrary(0, force: true)
                dropCustomCover(key)
                showToast(tr("Pochette d'origine rétablie"))
            }
            return
        }
        dropCustomCover(key)
        showToast(tr("Pochette d'origine rétablie"))
    }

    /// « Pochette d'origine » proposée : image gardée ici, ou une de ses playlists (sa pochette a pu être changée chez
    /// Deezer, ici ou ailleurs ; on ne sait pas laquelle est d'origine).
    func canResetCover(_ card: Card) -> Bool { hasCustomCover(card) || coverOnDeezer(card) }

    // MARK: MP3 importés (Bibliothèque › MP3), comme sur le site de Deezer.

    /// Sélecteur de fichier ouvert (import d'un MP3).
    var importingMp3 = false
    /// Fenêtre nom / artiste / pochette ouverte.
    var mp3Editor: Mp3Edit? {
        // Fenêtre fermée (ou remplacée) : la copie du fichier faite pour l'app est supprimée. Seulement là : cachée un
        // instant par une autre fenêtre, elle restait ouverte mais son fichier disparaissait.
        didSet { if let old = oldValue?.file, old != mp3Editor?.file { try? FileManager.default.removeItem(at: old) } }
    }
    /// MP3 dont la suppression attend la confirmation.
    var deletingMp3: Track?
    /// Titre téléchargé dont la suppression attend la confirmation (menu d'un titre).
    var removingDownload: Track?
    /// Réglages › Général › Langue. Les rangées de l'accueil sont nommées par Deezer : relues dans la nouvelle langue.
    func setLanguage(_ language: AppLanguage) {
        LanguageStore.shared.select(language)
        core?.setLanguage(lang: language.rawValue)
        Task { await loadHome(force: true, quiet: true) }
    }

    /// Réglages › Général › Podcasts : podcasts dans la recherche, l'accueil et la Bibliothèque. Éteint par défaut.
    var podcastsOn = UserDefaults.standard.bool(forKey: "podcasts") {
        didSet {
            UserDefaults.standard.set(podcastsOn, forKey: "podcasts")
            // Accueil relu avec ou sans podcasts : éteints, Deezer met des rangées de musique à leur place.
            core?.setPodcasts(on: podcastsOn)
            syncEpisodesSoon()
            Task { await loadHome(force: true, quiet: true) }
        }
    }
    /// Où en est chaque épisode de podcast (ms) ; -1 : écouté jusqu'au bout. Propre au profil.
    var episodeProgress: [Int64: Int] = [:]
    /// Épisodes avec une avancée, du moins au plus récemment écouté (Bibliothèque › Podcasts › En cours).
    @ObservationIgnored var episodeRecent: [Int64] = []
    /// Date (s) de chaque position, et si Deezer l'a (voir `syncEpisodes`). Sans position dans `episodeProgress` : épisode remis
    /// à « non écouté », à effacer aussi chez Deezer.
    @ObservationIgnored var episodeSync: [Int64: (at: UInt64, sent: Bool)] = [:]
    /// Augmente quand des positions arrivent d'un autre appareil : la page Podcasts se recharge.
    private(set) var episodesMoved = 0
    @ObservationIgnored private var episodesSyncedAt: Date?
    @ObservationIgnored private var episodesSyncing = false
    @ObservationIgnored private var episodesAgain = false
    /// Épisode qu'on entend : sa position est gardée quand on passe à autre chose (voir `noteEpisodeProgress`).
    @ObservationIgnored var audibleEpisode: Track? {
        didSet {
            applySpeed()
            if audibleEpisode?.id != markedEpisode?.id { markedEpisode = nil }
            episodeStarts()
        }
    }
    /// Épisode en cours marqué à la main : sa position n'est plus notée avant `until` (en ms ; écouté : jusqu'à ce qu'on le
    /// quitte ; non écouté : 10 s de plus). Avant, la pause ou le titre suivant annulait le choix.
    @ObservationIgnored private var markedEpisode: (id: Int64, until: Double)?
    /// `markedEpisode` vient d'un autre appareil : oublié dès que l'épisode repart ici.
    @ObservationIgnored private var markedElsewhere = false
    /// Épisode en cours d'écoute, déjà passé par `episodeStarts`.
    @ObservationIgnored private var episodeLive: Int64?
    /// Épisode qui vient de (re)partir : sa position n'est pas notée avant la réponse de Deezer, et une plus récente, d'un autre
    /// appareil, est prise même en lecture. Avant, relancé après une écoute ailleurs, il effaçait cette position plus avancée.
    @ObservationIgnored private var episodeWait: Int64?

    /// Vitesse des épisodes de podcast (bouton du grand lecteur), gardée d'un épisode à l'autre. La musique joue toujours à
    /// la vitesse normale.
    static let episodeSpeeds: [Double] = [0.75, 1, 1.25, 1.5, 1.75, 2]
    var episodeSpeed: Double = Player.savedEpisodeSpeed() {
        didSet {
            UserDefaults.standard.set(episodeSpeed, forKey: "episodeSpeed")
            applySpeed()
        }
    }
    private static func savedEpisodeSpeed() -> Double {
        let saved = UserDefaults.standard.double(forKey: "episodeSpeed")
        return episodeSpeeds.contains(saved) ? saved : 1
    }
    /// Vitesse de ce qu'on entend en ce moment.
    @ObservationIgnored private var playRate: Double = 1

    private func applySpeed() {
        let rate = audibleEpisode == nil ? 1 : episodeSpeed
        guard rate != playRate else { return }
        // Position recalée avec l'ancienne vitesse : la suite est extrapolée avec la nouvelle.
        status = Status(playing: status.playing, positionMs: UInt64(max(0, enginePosition(at: Date()) * 1000)), durationMs: status.durationMs)
        statusAt = Date()
        playRate = rate
        core?.setRate(rate: Float(rate))
        AudioOutput.setSpeed(Float(rate))
        showOnLockScreen(lockScreenStatus)
        if sleepTimer == .trackEnd { scheduleSleep() }
    }

    /// Position du moteur (en secondes de l'épisode ou du titre), sans appel à Rust.
    private func enginePosition(at date: Date) -> Double {
        let base = Double(status.positionMs) / 1000
        return status.playing ? base + date.timeIntervalSince(statusAt) * playRate : base
    }
    /// Augmente après un import, une modification ou une suppression : la page MP3 se recharge.
    private(set) var mp3Revision = 0

    /// Pochette choisie sur ce téléphone pour un MP3 importé (Deezer ne permet pas de la changer une fois envoyé).
    func mp3Cover(_ track: Track?) -> String? {
        guard let track, track.id < 0 else { return nil }
        return customCovers["mp3\(track.id)"]
    }

    /// Écran verrouillé : titre affiché, avec la même pochette que dans l'app (avant, celle de Deezer même pour un MP3
    /// importé avec une pochette choisie). `sharp` : voir `NowPlaying.update`.
    private func showOnLockScreen(_ status: Status, sharp: Bool = true) {
        NowPlaying.update(track: current, status: status, cover: cover(current), sharp: sharp && skipTarget == nil, rate: playRate)
    }

    /// Pochette d'un titre à afficher : celle choisie ici pour un MP3 importé, sinon celle enregistrée sur le téléphone,
    /// sinon celle de Deezer (remplacée si elle n'existe plus, comme dans les listes : avant, les pochettes voisines du
    /// carrousel restaient vides puis changeaient d'un coup).
    func cover(_ track: Track?) -> String? {
        guard let track else { return nil }
        if let mp3 = mp3Cover(track) { return mp3 }
        if let saved = savedCover(track) { return saved }
        if let saved = track.coverUrl, !saved.hasPrefix("http") { return saved }
        return coverFixes[track.id] ?? track.coverUrl
    }

    /// Fichier choisi : nom et artiste lus dans le fichier pour préremplir la fenêtre.
    /// `url` : copie du fichier faite pour l'app ; la fenêtre la garde (lue à l'envoi) et la supprime en se fermant.
    func importMp3(from url: URL) async {
        // Seul le début est lu ici (nom, artiste, album, pochette), hors du fil principal. Copie d'iOS pas encore prête :
        // attendue 2 s au plus. Avant, « Fichier illisible » tout de suite, alors qu'un nouvel essai marchait.
        let head: Data? = await Task.detached(priority: .userInitiated) {
            for wait in [0, 200, 300, 500, 1000] {
                try? await Task.sleep(for: .milliseconds(wait))
                guard let handle = try? FileHandle(forReadingFrom: url) else { continue }
                defer { try? handle.close() }
                if let head = try? handle.read(upToCount: 4 << 20), !head.isEmpty { return head }
            }
            return nil
        }.value
        guard let head, !head.isEmpty else {
            try? FileManager.default.removeItem(at: url)
            showToast(tr("Fichier illisible."), seconds: 4)
            return
        }
        let (tags, picture) = await Task.detached(priority: .userInitiated) { [core] in
            let tags = core?.mp3Tags(head: head)
            return (tags, tags?.cover.flatMap { CoverCropView.load($0) })
        }.value
        mp3Editor = Mp3Edit(track: nil, file: url, fileName: url.lastPathComponent,
                            title: tags?.title ?? url.deletingPathExtension().lastPathComponent, artist: tags?.artist ?? "",
                            album: tags?.album ?? "", picture: picture)
    }

    /// Envoi d'un MP3 en cours : octets partis et taille totale (0 : fichier encore en préparation).
    struct Mp3Upload: Equatable { var sent: UInt64 = 0, total: UInt64 = 0 }
    /// `nil` : aucun envoi. Montré par la fenêtre d'import (voir `Mp3UploadCard`).
    private(set) var mp3Upload: Mp3Upload?
    @ObservationIgnored private var mp3Stopped = false

    /// « Arrêter » pendant l'envoi : la fenêtre reste ouverte avec le fichier et ce qui a été saisi.
    func stopMp3Upload() {
        mp3Stopped = true
        core?.cancelPersonalUpload()
    }

    /// Import (envoi sur le compte) ou modification d'un MP3.
    /// `cut` (import) : partie gardée en ms, `end` 0 = jusqu'à la fin ; `nil` = le fichier entier.
    /// Renvoie `false` en cas d'échec (message affiché) : la fenêtre reste alors ouverte.
    @discardableResult
    func saveMp3(_ edit: Mp3Edit, title: String, artist: String, album: String, cover: Data?, resetCover: Bool = false,
                 cut: (start: UInt64, end: UInt64)? = nil) async -> Bool {
        guard let core else { return false }
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let album = album.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if let url = edit.file {
                // Avancée montrée par la fenêtre pendant tout l'envoi (jusqu'à 5 min). Avant, seulement « Envoi du MP3… ».
                mp3Stopped = false
                mp3Upload = Mp3Upload()
                defer { mp3Upload = nil }
                // App quittée pendant l'envoi : iOS laisse un moment pour le finir. Avant, il était coupé.
                let sent = BackgroundDownloadManager.shared.keepAwake("mp3-upload")
                defer { sent() }
                // Lu seulement maintenant, hors du fil principal. Échec : la raison donnée par iOS est affichée avec.
                let file: Data
                do {
                    file = try await Task.detached(priority: .userInitiated) { try Data(contentsOf: url, options: .mappedIfSafe) }.value
                } catch {
                    showToast(tr("Fichier illisible.") + " " + error.localizedDescription, seconds: 6)
                    return false
                }
                // Arrêté pendant la lecture du fichier : le cœur, lui, n'avait encore rien à arrêter.
                guard !mp3Stopped else { showToast(tr("Envoi arrêté.")); return false }
                let id = try await core.personalUpload(fileName: edit.fileName, mp3: file, title: title, artist: artist, album: album, cover: cover,
                                                  startMs: cut?.start ?? 0, endMs: cut?.end ?? 0)
                // Pochette gardée aussi sur ce téléphone : elle s'affiche tout de suite, même si Deezer ne la reprend pas. Avant, le
                // titre restait alors sans pochette.
                let picture = edit.picture
                if id < 0, let image = await Task.detached(priority: .userInitiated, operation: { cover ?? picture?.jpegData(compressionQuality: 0.9) }).value {
                    _ = await saveCustomCover(image, key: "mp3\(id)")
                }
                showToast(tr("« %@ » importé", title))
                refreshMp3s(again: true)
            } else if let track = edit.track {
                // Champ vidé : l'artiste et l'album d'avant restent (Deezer refuse une modification sans eux).
                if title != track.title || (!artist.isEmpty && artist != track.artist) || (!album.isEmpty && album != track.album) {
                    let artist = artist.isEmpty ? track.artist : artist
                    let album = !album.isEmpty ? album : track.album.isEmpty ? "MP3" : track.album
                    try await core.personalUpdate(id: track.id, title: title, artist: artist, album: album)
                    noteMp3Names(track, title: title, artist: artist, album: album)
                    // Copie téléchargée renommée par le cœur : la liste des téléchargements suit.
                    if downloadedIds.contains(track.id) {
                        forgetOfflineDetails()
                        await refreshDownloadsInBackground()
                    }
                }
                if resetCover, cover == nil {
                    let key = "mp3\(track.id)"
                    customCovers[key] = nil
                    CustomCovers.store(customCovers)
                    CustomCovers.remove(key: key)
                }
                // Pas enregistrée (stockage plein…) : dit, et la fenêtre reste ouverte. Avant, « pochette changée » s'affichait quand même.
                if let cover, !(await saveCustomCover(cover, key: "mp3\(track.id)")) {
                    showToast(tr("Pochette impossible à enregistrer : le stockage est peut-être plein."), seconds: 4)
                    refreshMp3s()
                    return false
                }
                showToast(cover != nil ? tr("MP3 modifié · pochette changée sur ce téléphone seulement") : tr("MP3 modifié"), seconds: cover != nil ? 3 : 2)
                refreshMp3s()
            }
            return true
        } catch {
            if edit.file != nil, mp3Stopped {
                showToast(tr("Envoi arrêté."))
                // Arrêté tout à la fin : Deezer l'a peut-être déjà enregistré, la page MP3 le montrera.
                refreshMp3s(again: true)
                return false
            }
            showToast(describe(error), seconds: 4)
            return false
        }
    }

    /// MP3 renommés depuis le lancement : leurs noms d'avant, et la fiche actuelle.
    @ObservationIgnored private var mp3Renames: [Int64: (before: Set<[String]>, now: Track)] = [:]

    /// MP3 renommé : les pages gardées en mémoire (titres aimés, playlists) aussi. Avant, elles montraient l'ancien nom.
    private func noteMp3Names(_ track: Track, title: String, artist: String, album: String) {
        var now = track
        (now.title, now.artist, now.album) = (title, artist, album)
        var before = mp3Renames[track.id]?.before ?? []
        before.insert([track.title, track.artist, track.album])
        before.remove([title, artist, album])
        mp3Renames[track.id] = (before, now)
        for (route, page) in details {
            for i in page.tracks.indices where page.tracks[i].id == track.id {
                details[route]?.tracks[i].title = title
                details[route]?.tracks[i].artist = artist
                details[route]?.tracks[i].album = album
            }
        }
    }

    /// Fenêtre « Modifier… » d'un MP3. Ligne restée à un ancien nom (file, lecteur) : le nom actuel est repris. Avant, l'ancien repartait
    /// chez Deezer avec la modification.
    func editMp3(_ row: Track) {
        var track = row
        if let renamed = mp3Renames[row.id], renamed.before.contains([row.title, row.artist, row.album]) {
            (track.title, track.artist, track.album) = (renamed.now.title, renamed.now.artist, renamed.now.album)
        }
        mp3Editor = Mp3Edit(track: track, file: nil, fileName: "", title: track.title, artist: track.artist, album: track.album)
    }

    func deleteMp3(_ track: Track) async {
        guard let core else { return }
        do {
            showToast(tr("Suppression du MP3…"), seconds: 30)
            let deleted = try await core.personalDelete(id: track.id)
            // Retiré aussi des titres aimés et des playlists : leurs pages gardées en mémoire seront rechargées.
            lovedIds.remove(track.id)
            details[.loved] = nil
            for id in deleted.playlists { forgetDetail(kind: "playlist", id: id) }
            // Plus sur le compte : la copie téléchargée part aussi.
            // Plus sur le compte : la copie téléchargée (ou en cours de téléchargement) part aussi.
            if downloadedIds.contains(track.id) || downloadStates[track.id] != nil { removeDownload(track.id) }
            let key = "mp3\(track.id)"
            if customCovers[key] != nil {
                customCovers[key] = nil
                CustomCovers.store(customCovers)
                CustomCovers.remove(key: key)
            }
            if deleted.everywhere {
                showToast(tr("MP3 supprimé"))
            } else {
                showToast(tr("MP3 supprimé, mais peut-être encore dans une playlist ou tes titres aimés."), seconds: 4)
            }
            refreshMp3s()
        } catch {
            showToast(describe(error), seconds: 4)
        }
    }

    /// Page MP3 rechargée ; après un envoi, encore une fois quelques secondes plus tard (le titre peut tarder à y apparaître).
    private func refreshMp3s(again: Bool = false) {
        mp3Revision += 1
        guard again else { return }
        Task {
            try? await Task.sleep(for: .seconds(4))
            mp3Revision += 1
        }
    }

    /// « Ajouter à une playlist » (menu d'un titre, sélection) : titres pour lesquels la fenêtre des playlists est ouverte.
    var playlistTracks: TracksToAdd?
    /// Playlist dont la suppression attend la confirmation.
    var deletingPlaylist: Card?
    /// Playlist dont la fenêtre « Renommer » est ouverte.
    var renamingPlaylist: Card?
    /// Dernière playlist renommée : sa page, si elle est ouverte, prend le nouveau nom sans se recharger.
    private(set) var editedPlaylist: EditedPlaylist?
    /// `title` : nouveau nom ; `nil` : titres ajoutés. `edit` : deux ajouts de suite sont deux modifications.
    struct EditedPlaylist: Equatable {
        let id: UInt64
        let title: String?
        let edit = UUID()
    }

    /// Cartes de cette playlist sur l'accueil (« Écouté récemment ») : renommées, ou retirées (`title` nil). Avant, elles restaient
    /// jusqu'à la relecture de l'accueil.
    private func updateHome(playlist id: UInt64, title: String?) {
        guard var shelves = home else { return }
        for s in shelves.indices {
            for i in shelves[s].items.indices.reversed() where shelves[s].items[i].kind == "playlist" && shelves[s].items[i].id == id {
                if let title { shelves[s].items[i].title = title } else { shelves[s].items.remove(at: i) }
            }
        }
        guard shelves != home else { return }
        shelves.removeAll { $0.items.isEmpty }
        home = shelves
    }

    /// Crée une playlist, publique ou privée (avec ces titres, éventuellement aucun), et envoie sa pochette chez Deezer
    /// si une image est choisie. `false` si Deezer refuse (message affiché). Avant, toujours privée.
    @discardableResult
    func createPlaylist(_ title: String, public isPublic: Bool = false, with tracks: [Track] = [], cover: Data? = nil) async -> Bool {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let core, !name.isEmpty else { return false }
        do {
            let id = try await core.playlistCreate(title: name, isPublic: isPublic, trackIds: tracks.map(\.id))
            showToast(tracks.isEmpty ? tr("Playlist « %@ » créée", name) : tr("Ajouté à « %@ »", name))
            // Pochette choisie à la création, envoyée chez Deezer comme « Changer la pochette… » ensuite (avant, possible
            // seulement une fois la playlist créée). À part : la création ne l'attend pas.
            if let cover, let key = CustomCovers.key(kind: "playlist", id: id) {
                Task { _ = await sendCover(cover, playlist: id, key: key) }
            }
            Task { await loadLibrary(0, force: true) } // pas attendue : la fenêtre « Ajouter à une playlist » restait ouverte
            return true
        } catch {
            showToast(describe(error), seconds: 4)
            return false
        }
    }

    /// Rend une de ses playlists publique (lien partageable) ou privée. `true` si Deezer l'a fait ; sinon message affiché.
    func setPlaylistPublic(_ id: UInt64, _ isPublic: Bool) async -> Bool {
        guard let core else { return false }
        do {
            try await core.playlistSetPublic(playlistId: id, isPublic: isPublic)
            // Page gardée en mémoire : relue à la prochaine ouverture, avec son nouveau statut.
            forgetDetail(kind: "playlist", id: id)
            showToast(isPublic ? tr("Playlist publique") : tr("Playlist privée"))
            return true
        } catch {
            showToast(describe(error), seconds: 4)
            return false
        }
    }

    /// Renomme une de ses playlists chez Deezer : le nom change partout (Bibliothèque, accueil, page ouverte).
    func renamePlaylist(_ card: Card, _ name: String) async {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let core, !title.isEmpty, title != card.title else { return }
        do {
            try await core.playlistRename(playlistId: card.id, title: title)
            forgetDetail(kind: "playlist", id: card.id)
            refreshPins([Card(kind: "playlist", id: card.id, title: title, subtitle: card.subtitle, coverUrl: nil, owned: true, key: "")])
            if let i = library[0]?.firstIndex(where: { $0.kind == "playlist" && $0.id == card.id }) { library[0]?[i].title = title }
            updateHome(playlist: card.id, title: title)
            editedPlaylist = EditedPlaylist(id: card.id, title: title)
            showToast(tr("Playlist renommée"))
        } catch {
            showToast(describe(error), seconds: 4)
        }
    }

    /// Supprime une de ses playlists chez Deezer (après confirmation). Elle quitte aussi l'accueil si elle y était épinglée.
    func deletePlaylist(_ card: Card) async {
        guard let core else { return }
        do {
            try await core.playlistDelete(playlistId: card.id)
            if let i = pins.firstIndex(where: { $0.matches(card) }) {
                let removed = HomeItem.pin(pins[i]).id
                pins.remove(at: i)
                forgetHomeItem(removed)
                Pin.save(pins)
            }
            library[0]?.removeAll { $0.kind == "playlist" && $0.id == card.id }
            updateHome(playlist: card.id, title: nil)
            forgetDetail(kind: "playlist", id: card.id)
            if lastPlaylist?.id == card.id { UserDefaults.standard.removeObject(forKey: ProfileData.key("lastPlaylist")) }
            // Sa pochette perso aussi (avant, son fichier restait sur le téléphone).
            if let key = CustomCovers.key(card) { dropCustomCover(key) }
            showToast(tr("Playlist supprimée"))
            await loadLibrary(0, force: true)
        } catch {
            showToast(describe(error), seconds: 4)
        }
    }

    func addToPlaylist(_ playlist: Card, _ tracks: [Track]) {
        guard let core else { return }
        Task {
            do {
                try await core.playlistAdd(playlistId: playlist.id, trackIds: tracks.map(\.id))
                forgetDetail(kind: "playlist", id: playlist.id) // rechargée à la prochaine visite
                editedPlaylist = EditedPlaylist(id: playlist.id, title: nil) // ou tout de suite, ouverte sous le lecteur
                refreshed.remove("library0") // la liste aussi : avant, le nombre de titres restait l'ancien
                showToast(tr("Ajouté à « %@ »", playlist.title))
                // Playlist téléchargée : seul le titre ajouté est téléchargé, sans recharger toute la playlist. Plusieurs :
                // relue une fois, au lieu d'une modification par titre.
                if tracks.count == 1 {
                    addDownloadedTrack(kind: "playlist", id: playlist.id, track: tracks[0])
                } else {
                    // Annulés ou supprimés un jour : redemandés ici, comme pour un seul titre. Avant, ils manquaient sans le dire.
                    if downloadedCollection(kind: "playlist", id: playlist.id) != nil {
                        skippedDownloads.subtract(tracks.map(\.id))
                        saveSkippedDownloads()
                        collectionEdits += 1 // une synchro déjà en route a lu la liste d'avant
                    }
                    await syncDownloadedCollection(kind: "playlist", id: playlist.id)
                }
            } catch { showToast(describe(error), seconds: 4) }
        }
    }

    /// Change au début et à la fin de chaque retrait d'une playlist (voir `detail`).
    @ObservationIgnored private var playlistRemovals = 0

    /// Retire des titres d'une de ses playlists. La page les a déjà enlevés de l'écran ; `false` si Deezer refuse
    /// (la page les remet). Les pages gardées en mémoire suivent, sans rechargement.
    func removeFromPlaylist(_ playlistId: UInt64, _ ids: Set<Int64>) async -> Bool {
        guard let core else { return false }
        playlistRemovals += 1
        defer { playlistRemovals += 1 } // demandée pendant l'envoi : peut-être lue avant le retrait
        do {
            try await core.playlistRemove(playlistId: playlistId, trackIds: Array(ids))
            refreshed.remove("library0") // nombre de titres, voir `addToPlaylist`
            // Retirés ici, même s'il y en a beaucoup : la synchro prend une forte baisse pour une réponse incomplète de Deezer, et
            // les garderait sur le téléphone jusqu'au lancement suivant.
            removeDownloadedTracks(kind: "playlist", id: playlistId, trackIds: Array(ids))
            for route in details.keys {
                if case .detail("playlist", playlistId, _) = route { details[route]?.tracks.removeAll { ids.contains($0.id) } }
            }
            showToast(ids.count == 1 ? tr("Retiré de la playlist") : tr("%@ titres retirés de la playlist", "\(ids.count)"))
            return true
        } catch {
            showToast(describe(error), seconds: 4)
            return false
        }
    }

    /// Range une de ses playlists dans cet ordre. La page l'affiche déjà ; `false` si Deezer refuse (elle remet l'ancien).
    func reorderPlaylist(_ playlistId: UInt64, _ tracks: [Track]) async -> Bool {
        guard let core else { return false }
        do {
            try await core.playlistReorder(playlistId: playlistId, trackIds: tracks.map(\.id))
            for route in details.keys {
                if case .detail("playlist", playlistId, _) = route { details[route]?.tracks = tracks }
            }
            Task { await syncDownloadedCollection(kind: "playlist", id: playlistId) }
            showToast(tr("Nouvel ordre enregistré"))
            return true
        } catch {
            showToast(describe(error), seconds: 4)
            return false
        }
    }

    func queuePlay(_ index: Int) {
        if let last = pendingRestore ?? unsentSession {
            restoreLastSession(last, index: index, position: 0)
            return
        }
        activateOutput()
        // Le titre touché devient celui attendu (le « suivant » d'après part de lui, ses annonces s'affichent).
        endSkipBurst()
        guard queue.indices.contains(index) else { return }
        backToQueue()
        current = queue[index]
        shownIndex = index
        awaiting = (index, Date())
        startLoading()
        attempt { try $0.queuePlay(index: UInt32(index), id: queue[index].id) }
    }

    /// Indicateur jusqu'au signal « son lancé » du cœur ; retiré de toute façon après 20 s (réseau coupé...).
    @ObservationIgnored private var loadingTimeout: Task<Void, Never>?
    /// Change à chaque lecture demandée (titre, file, suivant…) : l'échec d'une demande dépassée ne touche plus à rien.
    @ObservationIgnored private var playRequests = 0
    private func startLoading() {
        leaveEpisode() // avant que le moteur passe à la suite
        if markedEpisode?.id == current?.id { markedEpisode = nil } // le même épisode relancé : son avancée compte à nouveau
        playRequests &+= 1
        loading = true
        // Une rafale de suivant / précédent ne laisse pas une tâche en attente par appui.
        loadingTimeout?.cancel()
        loadingTimeout = Task {
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled else { return }
            // Avant, la roue s'arrêtait sans un mot.
            if loading, !status.playing { showToast(failureReason ?? tr("Ce titre met trop de temps à arriver : réseau trop faible ?"), seconds: 4) }
            loading = false
            if sleepTimer == .trackEnd { scheduleSleep() }
        }
        // Choisi pendant le fondu de la minuterie : fondu abandonné tout de suite. Avant, il finissait pendant le chargement, et ce
        // titre arrivait en pause.
        if sleepTimer == .trackEnd { scheduleSleep() }
    }
    func queueRemove(_ index: Int) {
        let pending = editPendingQueue { queue, current in
            guard queue.indices.contains(index), index != current else { return }
            queue.remove(at: index)
            if index < current { current -= 1 }
        }
        if !pending, queue.indices.contains(index) { attempt { try $0.queueRemove(index: UInt32(index), id: queue[index].id) } }
    }

    /// `to` : position finale du titre (déjà corrigée du décalage de SwiftUI).
    func queueMove(from: Int, to: Int) {
        let pending = editPendingQueue { queue, current in
            guard queue.indices.contains(from), queue.indices.contains(to) else { return }
            queue.insert(queue.remove(at: from), at: to)
            if from == current { current = to }
            else if from < current, to >= current { current -= 1 }
            else if from > current, to <= current { current += 1 }
        }
        if !pending, queue.indices.contains(from) { attempt { try $0.queueMove(from: UInt32(from), to: UInt32(to), id: queue[from].id) } }
    }

    /// Dernière écoute pas encore relancée : le cœur n'a pas encore de file, la modification est faite sur la file
    /// affichée et gardée pour la reprise. Avant, un ajout lançait le titre ajouté pendant que l'app restait affichée
    /// en pause, et le bouton lecture relançait ensuite l'ancienne file. `false` : pas de reprise en attente.
    /// Reprise déjà en route : renvoyée avec la file modifiée. Avant, elle arrivait sans le titre ajouté.
    private func editPendingQueue(_ change: (inout [Track], inout Int) -> Void) -> Bool {
        needWholeQueue()
        let sent = pendingRestore == nil && loading && restoreRequest == playRequests ? unsentSession : nil
        guard var last = pendingRestore ?? sent else { return false }
        // Titre visé (« suivant » pendant la reprise) : il part de son début, seul le titre gardé a une position.
        if shownIndex != last.index { last.positionMs = 0 }
        var tracks = queue, index = shownIndex
        change(&tracks, &index)
        guard tracks.indices.contains(index) else { return true }
        queue = tracks
        queueIndex = index
        shownIndex = index
        last.tracks = tracks.map { LastSession.SavedTrack($0) }
        last.index = index
        last.start = nil
        last.save()
        LastSession.saveQueue(tracks)
        if sent != nil { restoreLastSession(last, index: index, position: last.positionMs) } else { pendingRestore = last }
        return true
    }

    func toggleShuffle() {
        shuffle.toggle()
        let on = shuffle
        attempt { try $0.setShuffle(on: on) }
    }

    func cycleRepeat() {
        repeatMode = switch repeatMode { case .off: .all; case .all: .one; case .one: .off }
        let mode = repeatMode
        attempt { try $0.setRepeat(mode: mode) }
        if sleepTimer == .trackEnd { scheduleSleep() } // voir `fadesIntoNext`
        NowPlaying.setSkips(next: hasNext, previous: hasPrevious)
    }

    /// Position courante, calculée sans appel à Rust.
    func position(at date: Date) -> Double {
        if loading { return 0 }
        let pos = enginePosition(at: date)
        let duration = Double(status.durationMs) / 1000
        return duration > 0 ? min(pos, duration) : pos
    }

    /// Pochettes des 2 titres suivants préparées à l'avance : au changement de titre, elles s'affichent tout de suite.
    private func prefetchCovers() {
        // Les pochettes affichées (voir `cover`) : enregistrée sur le téléphone pour un titre téléchargé, pas celle de Deezer.
        let next = queue.dropFirst(queueIndex + 1).prefix(2).compactMap { cover($0) }
        let previous = queueIndex > 0 && queue.indices.contains(queueIndex - 1) ? cover(queue[queueIndex - 1]) : nil
        let around = Array(next) + [previous].compactMap { $0 }
        guard !around.isEmpty else { return }
        // En arrière-plan, seule la grande pochette du titre suivant sert (écran verrouillé) : pas de vignettes.
        let background = UIApplication.shared.applicationState == .background
        if !background { CoverLoader.shared.prefetch(around, pixels: 150) } // mini-lecteur et listes (suivants et précédent)
        // Le titre suivant en grand : écran verrouillé et lecteur plein écran nets dès le changement de titre.
        if let first = next.first { CoverLoader.shared.prefetch([first], pixels: 1000) }
        if showFullPlayer, !background, let previous { CoverLoader.shared.prefetch([previous], pixels: 1000) }
    }

    /// Vérification unique, 1 s après le démarrage d'un titre (le moment où un état de transition « en pause, 0:00 »
    /// peut rester affiché) : l'état affiché dans l'app et sur l'écran verrouillé est comparé à celui du moteur et
    /// corrigé s'il s'en écarte. Aucun réveil régulier : le reste du temps, ce sont les événements du moteur qui
    /// tiennent l'affichage à jour (et une relecture au verrouillage, au Centre de contrôle et au retour dans l'app).
    @ObservationIgnored private var pendingCheck: Task<Void, Never>?

    private func scheduleCheck() {
        pendingCheck?.cancel()
        pendingCheck = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.checkStatus()
        }
    }

    private func checkStatus() {
        guard let core, current != nil, !loading, pendingRestore == nil else { return }
        let truth = core.status()
        let shownMs = position(at: Date()) * 1000
        let drift = abs(Double(truth.positionMs) - shownMs)
        guard truth.playing != status.playing || truth.durationMs != status.durationMs || drift > 2000 else { return }
        status = truth
        statusAt = Date()
        showOnLockScreen(status)
    }

    private func refreshStatus() {
        syncStatus()
        showOnLockScreen(lockScreenStatus)
    }

    /// État montré sur l'écran verrouillé : à zéro pendant le chargement d'un titre (l'état du moteur est encore celui
    /// du précédent, affiché avec le nouveau nom).
    private var lockScreenStatus: Status { loading ? Status(playing: false, positionMs: 0, durationMs: 0) : status }

    /// Lit l'état du moteur pour un affichage immédiat, et demande au cœur de renvoyer l'état réel juste après :
    /// une lecture faite pendant un chargement (état de transition) est ainsi corrigée aussitôt, dans l'app comme
    /// sur l'écran verrouillé, au lieu de rester affichée.
    private func syncStatus() {
        // Dernière écoute affichée mais pas encore relancée : le moteur ne joue rien, son état (0:00) ne doit pas
        // remplacer la position gardée.
        guard let core, pendingRestore == nil else { return }
        status = core.status()
        statusAt = Date()
        core.refreshState()
    }

    /// Commande de lecture : un refus s'affiche en bulle discrète, pas en alerte à fermer.
    private func attempt(_ body: (Core) throws -> Void) {
        guard let core else { return }
        do { try body(core) } catch { showToast(describe(error), seconds: 4) }
    }

    /// Dernier échec expliqué, et quand : une page restée vide en affiche la raison (voir `RetryNote`).
    @ObservationIgnored private var lastFailure: (text: String, at: Date)?

    /// Pourquoi une page n'a pas pu se charger à l'instant. `nil` : raison inconnue.
    var failureReason: String? {
        if networkSignature == "none" { return tr("Pas de connexion internet.") }
        // Session pas ouverte : c'est elle qui bloque, même si son échec date un peu.
        guard let last = lastFailure, !sessionReady || last.at.timeIntervalSinceNow > -10 else { return nil }
        return last.text
    }

    func describe(_ error: Error) -> String {
        let text = reason(error)
        lastFailure = (text, Date())
        return text
    }

    /// Message du cœur, en français, dans la langue de l'app.
    private func coreText(_ m: String) -> String {
        // Refus de Deezer (playlist bloquée un moment…) : avant, sa réponse brute s'affichait, en anglais et avec les numéros.
        if m.contains("PERMISSION_ERROR") { return tr("Deezer refuse l'accès pour le moment.") }
        // iOS sait qu'il n'y a aucun réseau : dit simplement (le cœur, lui, ne voit que des échecs).
        if networkSignature == "none", BackgroundDownloadManager.networkMessages.contains(where: m.hasPrefix) { return tr("Pas de connexion internet.") }
        return trCore(m)
    }

    private func reason(_ error: Error) -> String {
        switch error as? CoreError {
        case .Api(let m): return coreText(m)
        // Détail du système (souvent en anglais) précédé d'un texte traduit : avant, le texte brut du cœur s'affichait seul.
        case .Keychain(let m): return tr("Trousseau de l'iPhone inaccessible : %@", m)
        case .Player: return tr("Lecteur indisponible.")
        case .UnknownTrack: return tr("Titre inconnu : recharge la page.")
        case .NotBetter: return tr("Pas mieux chez Deezer pour ce titre.")
        case .Busy: return tr("Trop de recherches à la suite. Réessaie dans quelques minutes.")
        case .SessionExpired:
            // ARL expiré ou révoqué pendant que l'app restait ouverte : retour à l'écran de connexion. Avant, tout
            // échouait avec ce message jusqu'à ce que l'app soit tuée. Fait après coup : l'appelant finit d'abord.
            if loggedIn == true { Task { [weak self] in self?.sessionExpired() } }
            return tr("ARL invalide ou expiré.")
        case nil: return error.localizedDescription
        }
    }

    // MARK: Événements du cœur

    func handle(_ event: Event) {
        // Dernière écoute pas encore relancée : le premier état envoyé par le moteur (« en pause, 0:00 ») est ignoré,
        // sinon la reprise partirait du début.
        if pendingRestore != nil, case .state = event { return }
        // Moteur encore vide : la file vide qu'il renvoie (aléatoire activé avant de relancer, ou pendant la reprise) effaçait
        // la file gardée, et lecture, suivant, précédent ne faisaient plus rien.
        if pendingRestore != nil || unsentSession != nil, case .queue(let tracks, _) = event, tracks.isEmpty { return }
        switch event {
        case .queue, .queueInsert, .queueRemove, .queueMove: queueUnsaved = true
        default: break
        }
        switch event {
        case .track(var track):
            // Rafale de suivant / précédent : un titre intermédiaire encore annoncé par le cœur (il traite les demandes une
            // par une) n'écrase plus celui demandé (avant, mini-lecteur, fond et écran verrouillé y repassaient un instant).
            if let target = skipTarget ?? awaitedIndex, queue.indices.contains(target), queue[target].id != track.id { break }
            // Épisode de podcast quitté sans lecture demandée : sa position dit s'il est fini. Avant, il était toujours
            // marqué écouté, même retiré de la file ou coupé en plein milieu.
            if let ended = audibleEpisode, ended.id != track.id, !loading { leaveEpisode() }
            if audibleEpisode?.id != track.id { audibleEpisode = track.isEpisode ? track : nil }
            // Même titre que celui déjà affiché (passage au suivant) : sa pochette reste la même adresse.
            // Un titre téléchargé arrive d'abord avec son image enregistrée puis avec celle de Deezer : changer
            // d'adresse relançait le fondu du fond du lecteur en plein milieu (saut d'image).
            // Deux adresses Deezer différentes, en revanche : pochette réparée par le cœur (l'ancienne n'existait plus).
            // Titre téléchargé atteint par la file (suivant, glissement) : il était affiché avec l'adresse Deezer de la file, et
            // gardait celle-ci au lieu de son image enregistrée. Réseau faible ou absent : pas de pochette (ou celle d'avant
            // sur l'écran verrouillé) malgré le son. Son image enregistrée remplace donc l'adresse Deezer, sauf si celle-ci
            // est déjà en mémoire (rien à recharger, pas de saut d'image). Sauf aussi si cette image en mémoire n'est que
            // l'image vide de Deezer (pochette supprimée chez lui) : avant, le carré gris restait jusqu'au relancement,
            // alors que la bonne pochette était enregistrée sur le téléphone.
            if let shown = current, shown.id == track.id, let cover = shown.coverUrl {
                let local = track.coverUrl.map { !$0.hasPrefix("http") } ?? false
                let loader = CoverLoader.shared
                let takeLocal = local && cover.hasPrefix("http") && (loader.anyCached(url: cover) == nil || loader.isEmptyPicture(cover))
                // Image du téléphone supprimée depuis (téléchargement effacé) : pas gardée. Avant, elle restait grise.
                let gone = !cover.hasPrefix("http") && savedCovers[track.id] == nil
                if !takeLocal, !gone, !(cover.hasPrefix("http") && track.coverUrl?.hasPrefix("http") == true) { track.coverUrl = cover }
            }
            if current.map({ !Self.sameTrack($0, track) }) ?? true { current = track }
            // Aussi pour les enchaînements automatiques (fin de titre), qui n'ont pas de signal « son lancé ».
            scheduleCheck()
            // Nouveau titre : état réel du moteur (lecture, position, durée) relu tout de suite pour l'écran verrouillé.
            syncStatus()
        case .started:
            loading = false
            syncStatus()
            scheduleCheck()
        case .state(let s):
            status = s
            statusAt = Date()
        case .error(let m):
            // Titre demandé impossible à charger : le cœur reste sur l'ancien, l'affichage aussi.
            awaiting = nil
            // Le titre demandé n'a pas pu être chargé : le cœur revient au titre qui joue encore (événements
            // QueueIndex et Track) ; on abandonne aussi la rafale de suivant / précédent en cours.
            loading = false
            skipWindow?.cancel()
            skipWindow = nil
            skipTarget = nil
            sentTarget = nil
            // Épisode fini, suivant impossible à charger (réseau coupé) : le moteur remet aussitôt sa position à zéro. Notée avant
            // de la relire ; sinon l'épisode restait « en cours ».
            noteEpisodeProgress()
            syncStatus()
            // Message court du cœur (en français, traduit s'il est connu) : bulle discrète, pas une alerte à fermer.
            showToast(coreText(m), seconds: 4)
        case .sessionExpired:
            // Session refusée pendant la lecture (suivant, enchaînement, CarPlay) : écran de connexion, comme pour une page.
            awaiting = nil
            loading = false
            if loggedIn == true { sessionExpired() }
        case .stopped:
            loading = false
            syncStatus()
            noteEpisodeProgress() // épisode fini en bout de file : marqué écouté tout de suite
        case .closed:
            playRequests &+= 1
            loading = false
            LastSession.clear()
            unsentSession = nil
            current = nil
            queue = []
            queueIndex = 0
            isFlow = false
            queueFrom = nil
            status = Status(playing: false, positionMs: 0, durationMs: 0)
        case .queue(let tracks, let index):
            if !tracks.isEmpty { unsentSession = nil } // le cœur a sa file
            // Aléatoire touché pendant l'attente d'un mix : la même file, dans un autre ordre, et le mix est toujours attendu.
            var reordered = false
            if waited?.queue == queueGeneration {
                let new = tracks.map(\.id), old = queue.map(\.id)
                reordered = new != old && new.sorted() == old.sorted()
            }
            queueGeneration &+= 1
            if reordered { waited?.queue = queueGeneration }
            queue = tracks
            queueIndex = Int(index)
            // Nouvelle file (autre album, playlist…) : un titre demandé dans l'ancienne n'est plus attendu (sinon le
            // « suivant » d'après partait de son index, dans la nouvelle file, pendant 20 s).
            awaiting = nil
        case .queueIndex(let index):
            let changed = queueIndex != Int(index)
            if changed { queueIndex = Int(index) }
            if awaiting?.index == Int(index) { awaiting = nil } // titre demandé confirmé
            // Dernière écoute gardée à chaque changement de titre : iOS peut fermer l'app suspendue sans prévenir
            // (et ne prévient pas non plus quand CarPlay l'a lancée en arrière-plan). Nouveau titre : gardé à son
            // début ; l'état du moteur peut encore être celui du précédent (fin du titre), qui arrive séparément.
            // Seulement si le titre a changé : avant, aussi pour un index inchangé (encodage et écriture pour rien, au
            // moment du changement de titre). Les modifications de file sont gardées à la pause et en arrière-plan.
            if changed { saveLastSession(atStart: true) }
        case .queueInsert(let at, let tracks, let index):
            queue.insert(contentsOf: tracks, at: min(Int(at), queue.count))
            queueIndex = Int(index)
            shiftAwaited { $0 >= Int(at) ? $0 + tracks.count : $0 }
        case .queueRemove(let at, let index):
            if queue.indices.contains(Int(at)) { queue.remove(at: Int(at)) }
            queueIndex = Int(index)
            shiftAwaited { $0 > Int(at) ? $0 - 1 : $0 }
        case .queueUpdate(let track):
            updateQueued(track)
        case .queueMove(let from, let to, let index):
            if queue.indices.contains(Int(from)), queue.indices.contains(Int(to)) {
                queue.insert(queue.remove(at: Int(from)), at: Int(to))
            }
            queueIndex = Int(index)
            shiftAwaited { i in
                if i == Int(from) { return Int(to) }
                if Int(from) < i, Int(to) >= i { return i - 1 }
                if Int(from) > i, Int(to) <= i { return i + 1 }
                return i
            }
        case .downloadsChanged:
            scheduleDownloadsRefresh() // hors du fil de l'interface (un contrôle de fichier par titre téléchargé)
        case .listened:
            listened()
        case .upload(let sent, let total):
            // Arrivé après la fin de l'envoi : ignoré.
            if mp3Upload != nil { mp3Upload = Mp3Upload(sent: sent, total: total) }
        }
        switch event {
        case .track, .started, .state, .stopped, .closed:
            // Titre demandé en chargement : position et durée à zéro (les états reçus sont encore ceux de l'ancien titre,
            // affichés avec le nouveau nom sur l'écran verrouillé).
            showOnLockScreen(lockScreenStatus)
            // Minuterie « fin du titre » : échéance recalculée (autre titre, pause, reprise).
            if sleepTimer == .trackEnd { scheduleSleep() }
        // Titre demandé raté : l'ancien continue. File changée : il peut finir en fondu, ou plus (voir `fadesIntoNext`).
        case .error, .queue, .queueInsert, .queueRemove, .queueMove: if sleepTimer == .trackEnd { scheduleSleep() }
        default: break
        }
        switch event {
        case .track, .queue, .queueIndex: prefetchCovers()
        default: break
        }
        // Comparé avant d'écrire : avec @Observable, même une valeur identique redessine tout ce qui la lit
        // (carrousels du mini-lecteur et du grand lecteur, file d'attente, CarPlay).
        // Titre demandé pas encore confirmé : l'affichage reste dessus (le cœur peut d'abord renvoyer l'ancien index).
        // Reprise en route après « suivant » : l'affichage reste aussi sur le titre visé. Avant, le moindre événement du cœur le
        // ramenait au titre gardé, et un 2e appui redemandait le même titre.
        if skipTarget == nil, awaitedIndex == nil, unsentSession == nil, shownIndex != queueIndex { shownIndex = queueIndex }
        NowPlaying.setSkips(next: hasNext, previous: hasPrevious)
    }

    // MARK: Session audio : interruptions et sortie

    /// Début d'une coupure (appel, vocal, autre app). `suspended` : app suspendue par iOS pendant une pause (raison 1,
    /// `.appWasSuspended`), annoncée comme une coupure sans fin à venir. Ignorée (rien ne jouait), sinon elle restait « en
    /// cours » et bloquait les reprises automatiques : la session est seulement marquée inactive, et la prochaine lecture
    /// (écran verrouillé, CarPlay) la réactive tout de suite au lieu d'attendre un nouvel essai.
    private func interruptionBegan(suspended: Bool) {
        if suspended {
            AudioSession.invalidate()
            return
        }
        guard let core else { return }
        // « En train de démarrer » compte comme jouer : un titre lancé juste avant l'appel repart après.
        resumePolicy.interruptionBegan(playing: core.status().playing || loading)
        // Comme les autres apps de musique : pause, et l'app reste sur l'écran verrouillé.
        AudioSession.invalidate()
        core.audioInterrupted()
        refreshStatus()
        saveLastSession() // comme une pause : app fermée par iOS ensuite, la reprise revenait au dernier verrouillage
    }

    /// Fin d'une coupure : reprise seulement si l'app qui a pris le son le permet et si la musique jouait.
    private func interruptionEnded(shouldResume: Bool) {
        guard let core else { return }
        if resumePolicy.interruptionEnded(shouldResume: shouldResume) {
            AudioSession.activate()
            core.audioResumed(shouldResume: true)
        } else {
            // Pas de reprise : on ne reprend pas la main sur le son des autres apps.
            needsReopen = true
        }
        refreshStatus()
    }

    /// Sorties « dans les oreilles » : une pause à leur retrait est reprise à leur retour.
    nonisolated private static let earPorts: Set<AVAudioSession.Port> = [.headphones, .bluetoothA2DP, .bluetoothLE, .bluetoothHFP]

    private func observeAudioSession() {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        // Coupures traitées tout de suite (file principale), comme les changements de sortie : avec un `Task`, une fin
        // d'appel pouvait passer après le changement de sortie qui l'accompagne, et la reprise était perdue.
        if #available(iOS 27.0, *) {
            // iOS 27 : début d'une coupure = session désactivée par le système ; fin = recommandation de reprendre ou non.
            // L'ancienne notification y est dépassée ; une seule des deux familles est suivie (sinon chaque coupure serait
            // traitée deux fois). Les désactivations demandées par l'app elle-même ne sont pas des coupures.
            center.addObserver(forName: AVAudioSession.didBecomeInactiveNotification, object: session, queue: .main) { [weak self] n in
                guard let context = n.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext,
                      context.source == .system else { return }
                let reason = context.interruptionContext?.reason.rawValue
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // Raison absente (iOS 27 ne la donne que pour une coupure par une autre app) et rien ne jouait : traitée
                    // comme une suspension de l'app. Notée « en cours », elle le serait restée pour toujours (aucune fin
                    // n'est envoyée), et la reprise après le prochain appel était perdue.
                    let idle = !((self.core?.status().playing ?? false) || self.loading)
                    // Un appel est aussi annoncé de cette façon quand rien ne joue : la musique qui attendait le réseau serait repartie
                    // pendant l'appel. Pas au réveil de l'app (raison 1) : l'appui sur lecture qui vient de la réveiller était annulé.
                    if reason == nil && idle { self.core?.stopWaiting() }
                    self.interruptionBegan(suspended: reason == 1 || (reason == nil && idle))
                }
            }
            center.addObserver(forName: AVAudioSession.resumptionRecommendationNotification, object: session, queue: .main) { [weak self] n in
                let context = n.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext
                let resume = context?.recommendation == .shouldResume
                MainActor.assumeIsolated {
                    // Aussi envoyée par iOS 27 après une activation refusée, hors de toute coupure : rien à faire alors.
                    guard let self, self.resumePolicy.interrupted else { return }
                    self.interruptionEnded(shouldResume: resume)
                }
            }
        } else {
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] n in
                let info = n.userInfo ?? [:]
                let type = (info[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
                let options = AVAudioSession.InterruptionOptions(rawValue: info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
                let suspended = (info[AVAudioSessionInterruptionReasonKey] as? UInt) == 1
                MainActor.assumeIsolated {
                    switch type {
                    case .began: self?.interruptionBegan(suspended: suspended)
                    case .ended: self?.interruptionEnded(shouldResume: options.contains(.shouldResume))
                    default: break
                    }
                }
            }
        }
        center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] n in
            let reason = (n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init)
            let before = (n.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription)?.outputs ?? []
            let previous = before.first { Self.earPorts.contains($0.portType) }?.uid
            // Sortie « mains libres » (casque, voiture) qui disparaît : c'est la fin d'un appel, pas des écouteurs retirés.
            let handsFree = before.contains { $0.portType == .bluetoothHFP }
            let current = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.uid)
            MainActor.assumeIsolated {
                guard let self else { return }
                if reason == .oldDeviceUnavailable {
                    // Fin d'appel en Bluetooth : la coupure en cours décide de la reprise. Avant, cette pause comptait comme
                    // un choix de l'utilisateur et la musique ne reprenait pas après l'appel.
                    if handsFree && self.resumePolicy.interrupted { return }
                    // Écouteurs débranchés, AirPods retirés des oreilles : pause (jamais de bascule sur le haut-parleur),
                    // et reprise s'ils reviennent.
                    let wasPlaying = self.core?.status().playing ?? false
                    self.pause()
                    self.resumePolicy.earbudsRemoved(uid: previous, wasPlaying: wasPlaying)
                } else if !self.resumePolicy.interrupted, self.resumePolicy.earbudsReturned(currentOutputs: current) {
                    // Les mêmes écouteurs sont revenus (AirPods remis) : la musique reprend, comme dans les autres apps.
                    self.resume()
                }
            }
        }
        center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: .main) { [weak self] _ in
            Task { @MainActor in
                AudioSession.invalidate()
                AudioSession.configure()
                self?.needsReopen = true
                self?.pause()
            }
        }
    }

}

/// Confirmation avant de télécharger une collection (avec la place estimée) ou de la supprimer des téléchargements.
struct DownloadAsk: Identifiable {
    let id = UUID()
    let remove: Bool
    let title: String
    var estimate = ""
    let run: () -> Void
}

/// Titres à ajouter à une playlist (voir `PlaylistChooser`) ; `done` : appelé une fois ajoutés.
struct TracksToAdd: Identifiable {
    let id = UUID()
    let tracks: [Track]
    var done: () -> Void = {}
}

/// Élément du haut de l'accueil, déplaçable par appui long.
enum HomeItem: Hashable {
    case flow, loved
    case pin(Pin)

    var id: String {
        switch self {
        case .flow: "flow"
        case .loved: "loved"
        case .pin(let p): "pin:\(p.kind):\(p.id):\(p.key)"
        }
    }

    /// Cette carte est-elle celle de cet élément ?
    func shows(_ card: Card) -> Bool {
        switch self {
        case .flow: card.kind == "flow"
        case .loved: card.kind == "loved"
        case .pin(let p): p.matches(card)
        }
    }
}

// MARK: - Podcasts

extension Player {
    /// Lit `[[id, ms, date, envoyée], …]`, du moins au plus récemment écouté ; `[id, ms]` : écrit par une version d'avant la
    /// synchronisation. 0 ms : remis à « non écouté », pas encore effacé chez Deezer.
    func reloadEpisodeProgress() {
        let data = UserDefaults.standard.data(forKey: ProfileData.key("episode_progress"))
        let saved = data.flatMap { try? JSONDecoder().decode([[Int64]].self, from: $0) } ?? []
        episodeProgress = [:]
        episodeRecent = []
        episodeSync = [:]
        for entry in saved where entry.count >= 2 {
            let id = entry[0]
            if entry.count >= 4 { episodeSync[id] = (at: UInt64(max(0, entry[2])), sent: entry[3] == 1) }
            guard entry[1] != 0 else { continue }
            if episodeProgress.updateValue(Int(entry[1]), forKey: id) == nil { episodeRecent.append(id) }
        }
    }

    private func saveEpisodeProgress() {
        let key = ProfileData.key("episode_progress")
        // shortcut: jamais élagué (quelques octets par épisode écouté), à limiter si la liste devient grosse.
        let cleared = episodeSync.keys.filter { episodeProgress[$0] == nil }
        let saved = (cleared + episodeRecent).map { id -> [Int64] in
            let sync = episodeSync[id]
            return [id, Int64(episodeProgress[id] ?? 0), Int64(sync?.at ?? 0), sync?.sent == true ? 1 : 0]
        }
        guard !saved.isEmpty else { UserDefaults.standard.removeObject(forKey: key); return }
        if let data = try? JSONEncoder().encode(saved) { UserDefaults.standard.set(data, forKey: key) }
    }

    /// Bibliothèque › Podcasts › En cours : les 20 derniers épisodes commencés et pas finis.
    var ongoingEpisodeIds: [Int64] {
        Array(episodeRecent.reversed().filter { (episodeProgress[$0] ?? 0) >= 10_000 }.prefix(20))
    }

    /// Garde la position de l'épisode qu'on entend (changement de titre, pause, arrière-plan). Position lue sur l'état du
    /// moteur, qui est encore celui de l'épisode : `position(at:)` vaut 0 pendant un chargement.
    func noteEpisodeProgress() {
        guard let episode = audibleEpisode, pendingRestore == nil, episodeWait != episode.id else { return }
        let ms = enginePosition(at: Date()) * 1000
        let total = Int(episode.durationS) * 1000
        let done = total > 0 && Int(ms) >= total - 30_000
        // Quitté dans ses 10 premières secondes : l'avancée gardée ne bouge pas (épisode fini relancé puis quitté aussitôt
        // : il reste écouté ; position d'un titre suivant déjà arrivée au changement de titre : rien n'est perdu).
        if !done, ms < 10_000 { return }
        if !done, let marked = markedEpisode, marked.id == episode.id, ms < marked.until { return }
        setEpisodeProgress(episode.id, done ? -1 : Int(ms))
    }

    /// Épisode quitté : sa position est gardée, et rendue au cœur pour y revenir (« précédent », file). Avant, il l'oubliait
    /// après le premier départ : l'épisode repartait de zéro, et sa position était remplacée 10 s plus tard.
    private func leaveEpisode() {
        noteEpisodeProgress()
        if let episode = audibleEpisode { resumeEpisodes([episode]) }
    }

    /// L'épisode qu'on entend vient de partir ou de repartir (voir `episodeWait`).
    private func episodeStarts() {
        guard let id = audibleEpisode?.id else { // musique : revenir ensuite à l'épisode comptera comme un départ
            episodeLive = nil
            return
        }
        guard isPlaying, episodeLive != id else { return }
        episodeLive = id
        if markedElsewhere { markedEpisode = nil }
        markedElsewhere = false
        guard canSyncEpisodes else { return }
        // Pause très courte : Deezer vient déjà de répondre.
        if !episodesSyncing, let last = episodesSyncedAt, Date().timeIntervalSince(last) < 3 { return }
        episodeWait = id
        if !episodesSyncing { syncEpisodesSoon() }
    }

    /// « Marquer comme écouté / non écouté » (et fin d'un épisode).
    func markEpisode(_ episode: Track, played: Bool) {
        setEpisodeProgress(episode.id, played ? -1 : nil)
        markedElsewhere = false
        if audibleEpisode?.id == episode.id {
            markedEpisode = (episode.id, played ? Double.infinity : enginePosition(at: Date()) * 1000 + 10_000)
        } else {
            resumeEpisodes([episode]) // déjà dans la file : il ne reprendra pas à son ancienne position
        }
    }

    private func setEpisodeProgress(_ id: Int64, _ value: Int?) {
        guard episodeProgress[id] != value else { return }
        episodeProgress[id] = value
        episodeRecent.removeAll { $0 == id }
        if value != nil { episodeRecent.append(id) }
        // Toujours après la dernière date connue, donnée par Deezer : sinon, avec une horloge un peu en retard sur la sienne, notre
        // ancienne position revenait.
        episodeSync[id] = (at: max(UInt64(Date().timeIntervalSince1970), (episodeSync[id]?.at ?? 0) + 1), sent: false)
        saveEpisodeProgress()
        syncEpisodesSoon()
    }

    /// `syncEpisodes` sans l'attendre. `ifOlderThan` : rien si la dernière fois date de moins de tant de secondes.
    func syncEpisodesSoon(ifOlderThan age: TimeInterval = 0) {
        if let last = episodesSyncedAt, Date().timeIntervalSince(last) < age { return }
        Task { await syncEpisodes() }
    }

    /// Profils lus : le compte ouvert est connu, et les positions d'un ancien compte oubliées (voir `noteAccount`). Avant, après
    /// une session expirée, elles pouvaient partir sur le compte connecté ensuite.
    private var canSyncEpisodes: Bool {
        podcastsOn && loggedIn == true && sessionReady && !profiles.isEmpty && !choosingProfile && !switchingProfile
    }

    /// Positions partagées par le compte Deezer (iPhone, PC, Mac, apps Deezer) : les nôtres partent, les plus récentes reviennent.
    /// Jamais attendu par une action ; sans réseau, tout part à la prochaine occasion.
    func syncEpisodes() async {
        guard let core, canSyncEpisodes else {
            episodeWait = nil
            return
        }
        if episodesSyncing { episodesAgain = true; return }
        episodesSyncing = true
        // Pause écran verrouillé : iOS laisse à l'app le temps de finir l'envoi.
        let done = BackgroundDownloadManager.shared.keepAwake("episodes")
        defer { done() }
        repeat {
            episodesAgain = false
            episodesSyncedAt = Date()
            defer { endEpisodeWait() }
            let profile = Self.savedProfile
            let epoch = profileEpoch
            let asked = Set(episodeProgress.keys).union(episodeSync.keys).map { id in
                EpisodeMark(id: id, ms: Int64(episodeProgress[id] ?? 0), at: episodeSync[id]?.at ?? 0, sent: episodeSync[id]?.sent ?? false)
            }
            // Du moins au plus récent : reçues en une fois par Deezer, elles gardent leur ordre.
            let order = Dictionary(episodeRecent.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { a, _ in a })
            let marks = asked.sorted { (order[$0.id] ?? -1) < (order[$1.id] ?? -1) }
            guard let changes = try? await core.syncEpisodes(user: profile ?? 0, marks: marks) else { continue }
            // Profil changé ou déconnexion pendant l'échange : ces positions ne sont plus celles affichées.
            guard loggedIn == true, profile == Self.savedProfile, epoch == profileEpoch else { continue }
            if !changes.isEmpty { applyEpisodes(changes, asked: marks) }
        } while episodesAgain
        episodesSyncing = false
    }

    /// Deezer a répondu (ou est injoignable) : la position de l'épisode reparti compte à nouveau.
    private func endEpisodeWait() {
        guard episodeWait != nil else { return }
        episodeWait = nil
        if !isPlaying { noteEpisodeProgress() } // mis en pause entre-temps
    }

    private func applyEpisodes(_ changes: [EpisodeMark], asked: [EpisodeMark]) {
        let before = Dictionary(uniqueKeysWithValues: asked.map { ($0.id, $0) })
        var moved: [Int64] = []
        var resumeCurrent: Int?
        var noteCurrent = false
        for change in changes {
            let id = change.id
            let wasMs = before[id]?.ms ?? 0
            let ours = wasMs == change.ms
            // Changée ici pendant l'échange : elle reste, et partira après celle de Deezer.
            guard Int64(episodeProgress[id] ?? 0) == wasMs, (episodeSync[id]?.at ?? 0) == (before[id]?.at ?? 0) else {
                if let now = episodeSync[id] { episodeSync[id] = (at: max(now.at, change.at + 1), sent: now.sent) }
                continue
            }
            let here = current?.id == id
            // En train d'être écouté ici : c'est cette écoute qui compte. Datée après celle reçue : avant, avec une horloge en
            // retard de 30 s, la pause ramenait à la position de l'autre appareil.
            if !ours, here, loading || (isPlaying && episodeWait != id) {
                if !loading, episodeProgress[id] != nil, markedEpisode?.id != id {
                    episodeSync[id] = (at: change.at + 1, sent: false)
                    noteCurrent = true
                }
                continue
            }
            if change.ms == 0 {
                episodeSync[id] = nil
                episodeProgress[id] = nil
            } else {
                episodeSync[id] = (at: change.at, sent: change.sent)
                episodeProgress[id] = Int(change.ms)
            }
            if ours { continue }
            episodeRecent.removeAll { $0 == id }
            if change.ms != 0 { episodeRecent.append(id) }
            moved.append(id)
            if here {
                // En pause ici, écouté ailleurs depuis : lecture reprendra à la nouvelle position. Sinon, l'ancienne l'aurait remplacée.
                if change.ms >= 10_000 {
                    resumeCurrent = Int(change.ms)
                    markedEpisode = nil // fini ailleurs puis réécouté : avant, la suite de l'écoute ici n'était plus notée
                    markedElsewhere = false
                } else if audibleEpisode?.id == id, !isPlaying {
                    markedEpisode = (id: id, until: change.ms < 0 ? Double.infinity : enginePosition(at: Date()) * 1000 + 10_000)
                    markedElsewhere = true
                }
            }
        }
        if !moved.isEmpty {
            // « En cours » suit l'ordre des dernières écoutes, tous appareils confondus (tri stable : l'ordre d'ici, à date égale).
            episodeRecent = episodeRecent.enumerated().sorted { a, b in
                let (x, y) = (episodeSync[a.element]?.at ?? 0, episodeSync[b.element]?.at ?? 0)
                return x == y ? a.offset < b.offset : x < y
            }.map(\.element)
            resumeEpisodes(ids: moved.filter { $0 != current?.id }) // ceux déjà dans la file
            episodesMoved += 1
        }
        saveEpisodeProgress()
        // Notée ici seulement à la pause : sans ça, la position d'avant cette écoute partait à la prochaine occasion.
        if noteCurrent { noteEpisodeProgress() }
        if let resumeCurrent {
            seek(seconds: Double(resumeCurrent) / 1000)
            if !isPlaying { saveLastSession() } // app fermée avant la lecture : elle se rouvrira aussi à cette position
        }
    }

    /// Épisodes lancés : chacun reprend là où il en était (à partir de 10 s), les autres depuis le début.
    func resumeEpisodes(_ tracks: [Track]) {
        resumeEpisodes(ids: tracks.filter(\.isEpisode).map(\.id))
    }

    private func resumeEpisodes(ids: [Int64]) {
        guard let core else { return }
        let positions = ids.map { id in
            let ms = episodeProgress[id] ?? 0
            return EpisodePosition(id: id, ms: ms >= 10_000 ? UInt64(ms) : 0)
        }
        guard !positions.isEmpty else { return }
        try? core.resumeAt(positions: positions)
    }

    /// Rangées de l'accueil à afficher : celles choisies, sans podcasts si l'option est éteinte, et « Écouté récemment » sans
    /// ce qui est déjà en haut de l'accueil si demandé.
    func shownShelves(_ all: [Shelf]) -> [Shelf] {
        var shelves = reco.shelves(all)
        if reco.hidePinned == true {
            let top = homeItems
            shelves = shelves.compactMap { shelf in
                guard shelf.kind == "recent" else { return shelf }
                let items = shelf.items.filter { card in !top.contains { $0.shows(card) } }
                return items.isEmpty ? nil : Shelf(kind: shelf.kind, title: shelf.title, items: items)
            }
        }
        guard !podcastsOn, shelves.contains(where: { $0.kind == "podcasts" || $0.items.contains { $0.kind == "podcast" } }) else { return shelves }
        return shelves.compactMap { shelf in
            guard shelf.kind != "podcasts" else { return nil }
            let items = shelf.items.filter { $0.kind != "podcast" }
            return items.isEmpty ? nil : Shelf(kind: shelf.kind, title: shelf.title, items: items)
        }
    }
}
