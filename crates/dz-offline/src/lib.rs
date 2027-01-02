use std::collections::{BTreeMap, BTreeSet};
use std::io;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{SystemTime, UNIX_EPOCH};

use dz_api::{DeezerClient, ListenContext, TrackInfo};
use dz_stream::{ChunkDecryptor, Passthrough, Spliced, CHUNK};
use futures_util::StreamExt;
use serde::{Deserialize, Serialize};
use tokio::io::AsyncReadExt;

#[derive(Debug, thiserror::Error)]
pub enum DownloadError {
    #[error(transparent)]
    Api(#[from] dz_api::DeezerError),
    #[error("http: {}", dz_api::http_text(.0))]
    Http(#[from] reqwest::Error),
    #[error("stockage : {0}")]
    Io(#[from] io::Error),
    #[error("téléchargement annulé")]
    Cancelled,
    #[error("téléchargement incomplet")]
    Incomplete,
    #[error("contenu audio téléchargé invalide")]
    InvalidAudio,
    #[error("format chiffré non pris en charge : {0}")]
    Cipher(String),
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OfflineTrack {
    pub info: TrackInfo,
    pub ext: String,
    pub bytes: u64,
    pub downloaded_at: u64,
    cover: Option<String>,
    #[serde(default)]
    cover_version: u8,
    /// Téléchargé pour lui-même (pas seulement comme titre d'une playlist, d'un album ou des Titres aimés) : il reste
    /// quand ces collections sont supprimées ou qu'il en est retiré.
    #[serde(default)]
    pub pinned: bool,
    /// Vérifications de pochette ratées d'affilée (aucune vraie image trouvée) et date (secondes Unix) avant laquelle
    /// on ne réessaie pas : une pochette introuvable n'est plus redemandée à chaque lancement (voir `cover_retry_delay`).
    #[serde(default)]
    cover_tries: u8,
    #[serde(default)]
    cover_retry_at: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PendingDownload {
    pub info: TrackInfo,
    pub url: String,
    pub stream_id: i64,
    pub ext: String,
    pub encrypted: bool,
    /// Demandé pour lui-même, hors de toute collection téléchargée (voir `OfflineTrack::pinned`).
    #[serde(default)]
    pub pinned: bool,
    /// Épisode de podcast : plages d'octets des pubs insérées par son hébergeur, retirées à l'enregistrement.
    #[serde(default)]
    pub cuts: Vec<(u64, u64)>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OfflineCollection {
    pub kind: String,
    pub id: u64,
    pub owned: bool,
    pub title: String,
    pub subtitle: String,
    pub cover_url: Option<String>,
    pub track_ids: Vec<i64>,
    pub downloaded_at: u64,
    cover: Option<String>,
    /// Titres manquants à la dernière synchro, pas encore retirés (baisse trop forte d'un coup, voir
    /// `store_collection_removing`). Retirés si la synchro suivante les voit manquer de la même façon.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pending_drop: Vec<i64>,
    /// Titres grisés chez Deezer à la dernière lecture complète (pas encore sortis, retirés) : jamais téléchargés.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub unavailable: Vec<i64>,
    /// Titres que Deezer n'envoie plus, gardés parce qu'il les a retirés de son catalogue (voir `withdrawn`).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    hidden: Vec<i64>,
    /// Dernière lecture complète chez Deezer (secondes Unix).
    #[serde(default)]
    read_at: u64,
}

impl OfflineCollection {
    pub fn new(kind: String, id: u64, owned: bool, title: String, subtitle: String, cover_url: Option<String>, track_ids: Vec<i64>) -> Self {
        let downloaded_at = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs();
        Self {
            kind, id, owned, title, subtitle, cover_url, track_ids, downloaded_at,
            cover: None, pending_drop: Vec::new(), unavailable: Vec::new(), hidden: Vec::new(), read_at: downloaded_at,
        }
    }

    pub fn key(&self) -> String {
        collection_key(&self.kind, self.id)
    }
}

/// Écoute pas encore signalée à Deezer (réseau absent au moment de l'envoi), gardée jusqu'au retour du réseau.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PendingListen {
    pub track_id: i64,
    /// Format du rapport (`FLAC`, `MP3_320`…).
    pub format: String,
    /// Début de l'écoute (secondes Unix) : l'heure réelle, même si le rapport part plus tard.
    pub started_at: u64,
    pub listened_s: u64,
    /// Compte (ou profil) qui a écouté ; 0 = inconnu (app lancée sans réseau).
    #[serde(default)]
    pub user_id: u64,
    /// D'où le titre a été lancé (voir `ListenContext`) ; absent des écoutes gardées avant son ajout.
    #[serde(default)]
    pub context: Option<ListenContext>,
}

/// Écoutes en attente, plus l'écoute en cours mise de côté à la dernière pause (comptée au prochain lancement si l'app
/// a été fermée entre-temps).
#[derive(Debug, Default, Serialize, Deserialize)]
struct ListensFile {
    #[serde(default)]
    queue: Vec<PendingListen>,
    #[serde(default)]
    open: Option<PendingListen>,
    /// Dernier compte ou profil ouvert (0 : aucun depuis la dernière déconnexion) : une écoute faite avant l'ouverture de
    /// la session (lancement sans réseau) lui revient.
    #[serde(default)]
    user: u64,
}

/// Écoutes gardées au plus (les plus anciennes sont oubliées au-delà).
const MAX_PENDING_LISTENS: usize = 1000;

/// Une ligne de paroles gardée sur le téléphone ; `ms` = instant d'affichage (0 si non synchronisées).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StoredLyricLine {
    pub ms: u64,
    pub text: String,
}

/// Paroles Deezer d'un titre téléchargé, gardées pour les afficher hors ligne.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StoredLyrics {
    pub synced: bool,
    pub lines: Vec<StoredLyricLine>,
    pub copyright: String,
}

/// Fichier `lyrics/{id}.json` : `lyrics` vide = Deezer n'avait pas de paroles pour ce titre. `checked` : jour de la
/// dernière demande (absent dans les fichiers d'avant : 0). Sans paroles synchronisées, on redemande chaque mois :
/// Deezer en ajoute régulièrement (avant, une absence gardée l'était pour toujours).
#[derive(Debug, Serialize, Deserialize)]
struct LyricsFile {
    lyrics: Option<StoredLyrics>,
    #[serde(default)]
    checked: u64,
}

/// Jours entre deux demandes pour un titre téléchargé sans paroles synchronisées.
const LYRICS_RECHECK_DAYS: u64 = 30; // ouvrir les paroles d'un titre les redemande aussi (une fois par jour)
/// Titres revérifiés au plus à chaque ouverture de session (le reste à la suivante) : pas de rafale de requêtes.
const LYRICS_RECHECK_MAX: usize = 300;

/// Jour de la dernière revue complète des paroles gardées (voir `repair_lyrics`).
const LYRICS_DAY: &str = "lyrics-day";

/// Une collection avec des titres grisés est relue en entier au bout de ce délai : l'un d'eux a pu sortir.
const UNAVAILABLE_RECHECK_S: u64 = 20 * 3600;

fn today() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs() / 86_400)
}

/// Résultat d'une demande de paroles pour un titre téléchargé.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum LyricsFetch {
    /// Paroles (ou absence de paroles) enregistrées sur le téléphone.
    Stored,
    /// Pas de réseau ou pas de session : on arrête, ce sera pour le prochain lancement.
    NetworkDown,
    /// Autre échec pour ce titre seulement : réessayé au prochain lancement.
    Failed,
}

/// Image vide du serveur d'images de Deezer (md5 d'un texte vide) : il redirige vers elle quand il n'a pas l'image
/// demandée (pochette supprimée par Deezer, ou taille indisponible). C'est un vrai JPEG, tout blanc : jamais gardé.
const EMPTY_PICTURE: &str = "d41d8cd98f00b204e9800998ecf8427e";

/// Version des pochettes gardées. 2 : image vide refusée, pochette supprimée remplacée par celle de l'album.
/// 3 : réparée titre par titre (album retiré : la pochette de la sortie vers laquelle Deezer redirige ce titre), et
/// vérifiée à partir de l'adresse d'origine chez Deezer. Une version 2 a pu garder la réparation d'un autre titre
/// du même album retiré (Chanel / Jr Vini) : les titres en version < 3 sont revérifiés une fois (`repair_covers`).
const COVER_VERSION: u8 = 3;

/// Réseau coupé (ou serveur d'images en panne) pendant un téléchargement de pochette : on ne sait pas si l'image existe.
/// Avant, c'était compté comme « pas d'image » : le prochain essai était repoussé d'un jour, puis de 7, puis de 30.
#[derive(Debug, PartialEq)]
struct NetworkDown;

/// Résultat de la vérification de la pochette d'un titre téléchargé.
#[derive(Debug, Clone, PartialEq, Eq)]
struct CoverUpdate {
    id: i64,
    /// Nouvelle image gardée (`None` : celle déjà gardée est bonne).
    cover: Option<String>,
    /// Nouvelle adresse Deezer de la pochette (pochette supprimée remplacée par celle de l'album).
    url: Option<String>,
    /// Aucune vraie image trouvée : rien ne change, le prochain essai est repoussé.
    failed: bool,
}

/// Délai avant de revérifier une pochette introuvable, selon le nombre d'essais ratés : 1 jour, 7 jours, puis 30 jours.
fn cover_retry_delay(tries: u8) -> u64 {
    const DAY: u64 = 24 * 3600;
    match tries {
        0 => 0,
        1 => DAY,
        2 => 7 * DAY,
        _ => 30 * DAY,
    }
}

fn now_s() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs()
}

/// Journal des titres ajoutés depuis la dernière réécriture complète de `downloads.json` : un titre téléchargé n'y
/// ajoute qu'une ligne (au lieu de réécrire tout le manifest, ~400 Ko pour 1000 titres, à chaque titre). Relu et fondu
/// dans `downloads.json` au lancement, et toutes les `JOURNAL_MAX` lignes.
const JOURNAL: &str = "downloads.log";
const JOURNAL_MAX: usize = 100;

/// Une seule vérification des pochettes à la fois (voir `repair_covers`).
static REPAIRING_COVERS: AtomicBool = AtomicBool::new(false);

/// Une seule récupération des paroles manquantes à la fois (ouverture de session et connexion peuvent se suivre).
static REPAIRING_LYRICS: AtomicBool = AtomicBool::new(false);

#[derive(Debug, Clone)]
pub struct LocalTrack {
    pub info: TrackInfo,
    pub path: PathBuf,
    pub ext: String,
}

#[derive(Clone)]
pub struct OfflineStore {
    root: Arc<PathBuf>,
    entries: Arc<RwLock<BTreeMap<i64, OfflineTrack>>>,
    pending: Arc<RwLock<BTreeMap<i64, PendingDownload>>>,
    collections: Arc<RwLock<BTreeMap<String, OfflineCollection>>>,
    listens: Arc<RwLock<ListensFile>>,
    /// Une seule écriture de manifest à la fois : deux écritures parallèles se disputaient le même fichier temporaire,
    /// et un instantané plus ancien pouvait être écrit en dernier (titre perdu, puis son audio effacé comme orphelin).
    persist_lock: Arc<Mutex<()>>,
    /// Incrémenté par `clear()` (déconnexion) : écoutes et compte (voir `generation()`).
    generation: Arc<AtomicU64>,
    /// Lignes du journal depuis la dernière réécriture de `downloads.json` (voir `JOURNAL`), sous `persist_lock`.
    journal_len: Arc<AtomicU64>,
    /// Prévient l'app (voir `on_cover_saved`).
    cover_saved: Arc<std::sync::OnceLock<Box<dyn Fn() + Send + Sync>>>,
    /// Titres dont la pochette et les paroles sont en train d'arriver (voir `extras_settled`).
    extras: Arc<tokio::sync::watch::Sender<usize>>,
    /// Une pochette ou des paroles n'ont pas pu être reçues, faute de réseau (voir `take_lost_extras`).
    extras_lost: Arc<AtomicBool>,
}

/// Titres ajoutés par le journal, dans l'ordre. Une ligne illisible (coupure pendant l'écriture) est ignorée : ce titre
/// n'avait pas été confirmé, il est retéléchargé. Journal présent mais illisible par le système : une erreur, comme pour les
/// autres fichiers ; pris pour vide, l'audio de ses titres était effacé comme orphelin.
fn read_journal(path: &Path) -> io::Result<Vec<OfflineTrack>> {
    let bytes = match std::fs::read(path) {
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
        other => other?,
    };
    Ok(bytes.split(|b| *b == b'\n').filter(|line| !line.is_empty()).filter_map(|line| serde_json::from_slice(line).ok()).collect())
}

fn read_manifest<T>(path: &Path) -> io::Result<T>
where
    T: for<'de> Deserialize<'de> + Default,
{
    match std::fs::read(path) {
        Ok(bytes) => serde_json::from_slice(&bytes).map_err(|error| {
            io::Error::new(io::ErrorKind::InvalidData, format!("manifest {} illisible : {error}", path.display()))
        }),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(T::default()),
        Err(error) => Err(error),
    }
}

/// Liste illisible (abîmée, ou d'un format que cette version ne comprend pas) : renommée en `.corrupt`, sans rien
/// effacer, et remplacée par une liste vide. Avant, l'app ne démarrait plus du tout (même pour écouter en streaming)
/// jusqu'à sa réinstallation. `damaged` passe à vrai dans ce cas.
fn read_or_set_aside<T>(path: &Path, damaged: &mut bool) -> io::Result<T>
where
    T: for<'de> Deserialize<'de> + Default,
{
    match read_manifest(path) {
        Err(error) if error.kind() == io::ErrorKind::InvalidData => {
            *damaged = true;
            std::fs::rename(path, path.with_extension("json.corrupt"))?;
            Ok(T::default())
        }
        other => other,
    }
}

/// Fichier temporaire écrit jusqu'au disque, puis renommé : jamais de manifest vide ou à moitié écrit après une coupure.
fn write_atomic(path: &Path, bytes: &[u8]) -> io::Result<()> {
    write_replace(path, bytes, true)
}

/// Comme `write_atomic`, avec ou sans attendre l'écriture physique sur le disque (`sync`). Sans : toujours remplacé
/// d'un bloc (jamais à moitié écrit), mais une coupure de courant peut faire perdre la dernière version.
fn write_replace(path: &Path, bytes: &[u8], sync: bool) -> io::Result<()> {
    use std::io::Write as _;
    let tmp = path.with_extension("json.tmp");
    let result = (|| {
        let mut file = std::fs::File::create(&tmp)?;
        file.write_all(bytes)?;
        if sync {
            file.sync_all()?;
        }
        drop(file);
        std::fs::rename(&tmp, path)
    })();
    if result.is_err() {
        // Disque plein : le fichier temporaire à moitié écrit ne doit pas garder la place qui manque.
        let _ = std::fs::remove_file(&tmp);
    }
    result
}

/// Garde la première erreur d'une suite d'étapes toutes tentées.
fn keep_first(first: &mut Option<io::Error>, result: io::Result<()>) {
    if let Err(error) = result {
        first.get_or_insert(error);
    }
}

fn is_remote(url: &str) -> bool {
    url.starts_with("https://") || url.starts_with("http://")
}

/// Compare de simples noms de fichiers (chaque dossier est à plat). Avant, des chemins complets triés : ~22 ms au lancement
/// pour 3 000 titres téléchargés, ~1 ms maintenant, avec exactement le même résultat.
fn remove_orphans(root: &Path, entries: &BTreeMap<i64, OfflineTrack>, collections: &BTreeMap<String, OfflineCollection>) {
    use std::collections::HashSet;
    use std::ffi::OsString;
    let name = |path: &Path| path.file_name().map(|n| n.to_os_string());
    let audio: HashSet<OsString> = entries.iter().map(|(id, entry)| OsString::from(format!("{id}.{}", entry.ext))).collect();
    let covers: HashSet<OsString> = entries
        .values()
        .filter_map(|entry| entry.cover.as_ref())
        .chain(collections.values().filter_map(|collection| collection.cover.as_ref()))
        .filter_map(|cover| name(Path::new(cover)))
        .collect();
    let lyrics: HashSet<OsString> = entries.keys().filter_map(|id| name(&lyrics_path(root, *id))).collect();
    for (folder, keep) in [("audio", &audio), ("covers", &covers), ("lyrics", &lyrics)] {
        if let Ok(files) = std::fs::read_dir(root.join(folder)) {
            for file in files.flatten() {
                if !keep.contains(&file.file_name()) {
                    let _ = std::fs::remove_file(file.path());
                }
            }
        }
    }
}

/// Titres dont le fichier audio manque ou n'est pas complet. Un regard sur le disque par titre, au lancement et sur le fil
/// principal de l'iPhone : faits sur plusieurs cœurs à la fois. Avant, l'un après l'autre (3 000 titres sur PC : 65 ms, 26 ms ainsi).
fn missing_audio(root: &Path, entries: &BTreeMap<i64, OfflineTrack>) -> Vec<i64> {
    let gone = |list: &[(&i64, &OfflineTrack)]| -> Vec<i64> {
        list.iter()
            .filter(|(id, entry)| {
                let path = audio_path(root, **id, &entry.ext);
                let whole = |p: &Path| p.metadata().is_ok_and(|m| m.len() == entry.bytes);
                // App arrêtée net pendant la mise à jour de la qualité de ce titre (même format) : son fichier d'avant, mis
                // de côté, est remis en place. Sinon le titre disparaissait des téléchargements.
                !(whole(&path) || {
                    let aside = root.join("audio").join(format!("{id}.old"));
                    whole(&aside) && std::fs::rename(&aside, &path).is_ok()
                })
            })
            .map(|(id, _)| **id)
            .collect()
    };
    let list: Vec<_> = entries.iter().collect();
    let workers = std::thread::available_parallelism().map_or(1, |n| n.get()).min(4);
    // Peu de titres : pas de fil à lancer (il coûterait plus que les regards eux-mêmes).
    if workers < 2 || list.len() < 256 {
        return gone(&list);
    }
    let size = list.len().div_ceil(workers);
    std::thread::scope(|scope| {
        let parts: Vec<_> = list.chunks(size).map(|part| (part, scope.spawn(move || gone(part)))).collect();
        // Fil qui n'a pas pu finir : sa part est revérifiée ici (jamais un titre retiré ou gardé à tort).
        parts.into_iter().flat_map(|(part, h)| h.join().unwrap_or_else(|_| gone(part))).collect()
    })
}

/// Fichiers posés directement dans ce dossier (index, pochettes), sans les sous-dossiers. Un seul accès disque par fichier (avant,
/// trois par pochette, à chaque titre terminé).
fn top_level_bytes(root: &Path) -> u64 {
    std::fs::read_dir(root)
        .map(|dir| dir.flatten().filter_map(|e| e.metadata().ok()).filter(|m| m.is_file()).map(|m| m.len()).sum())
        .unwrap_or(0)
}

impl OfflineStore {
    pub fn open(root: PathBuf) -> io::Result<Self> {
        std::fs::create_dir_all(root.join("audio"))?;
        std::fs::create_dir_all(root.join("covers"))?;
        std::fs::create_dir_all(root.join("lyrics"))?;
        let mut damaged = false;
        let mut entries: BTreeMap<i64, OfflineTrack> = read_or_set_aside(&root.join("downloads.json"), &mut damaged)?;
        let journal = read_journal(&root.join(JOURNAL))?;
        // Journal gardé tel quel tant qu'il est court. Avant, fondu à chaque lancement suivant un téléchargement : tout l'index
        // réécrit (3 Mo pour 5 000 titres) sur le fil principal, avant le premier affichage.
        let lines = journal.len();
        let mut changed = lines >= JOURNAL_MAX;
        for entry in journal {
            entries.insert(entry.info.id, entry);
        }
        let gone = missing_audio(&root, &entries);
        for id in &gone {
            entries.remove(id);
        }
        changed |= !gone.is_empty();
        // File des téléchargements illisible : on repart d'une file vide plutôt que d'empêcher l'app de démarrer
        // (les téléchargements en cours sont redemandés par l'app, qui garde sa propre liste).
        let mut pending: BTreeMap<i64, PendingDownload> = read_manifest(&root.join("pending.json")).unwrap_or_default();
        // Titre enregistré mais retiré de la file sans pouvoir la réécrire (disque plein) : il n'est plus attendu. Gardé
        // s'il est attendu dans une autre qualité que celle enregistrée : mise à jour de la qualité en cours.
        pending.retain(|id, p| entries.get(id).is_none_or(|e| e.ext != p.ext || e.info.quality != p.info.quality));
        let collections: BTreeMap<String, OfflineCollection> = read_or_set_aside(&root.join("collections.json"), &mut damaged)?;
        // Titres hors de toute collection (téléchargés seuls, y compris avant l'existence de `pinned`) : gardés pour eux-mêmes.
        let grouped: BTreeSet<i64> = collections.values().flat_map(|c| c.track_ids.iter().copied()).collect();
        for (id, entry) in entries.iter_mut() {
            if !grouped.contains(id) && !entry.pinned {
                entry.pinned = true;
                changed = true;
            }
        }
        // Fichier des écoutes illisible : mis de côté (`listens.json.corrupt`, avant : écrasé à la première écriture) ;
        // on repart de zéro plutôt que d'empêcher l'app de démarrer. Sans effet sur les fichiers audio (`damaged`).
        let mut listens: ListensFile = read_or_set_aside(&root.join("listens.json"), &mut false).unwrap_or_default();
        // Écoute mise de côté à une pause, puis app fermée avant la fin du titre : elle compte maintenant.
        let reopened = listens.open.take();
        if let Some(listen) = &reopened {
            listens.queue.push(listen.clone());
        }
        // Liste illisible mise de côté, à ce lancement ou à un précédent (`.corrupt` encore là) : rien n'est effacé comme
        // orphelin (fichiers audio intacts). Avant, au lancement suivant, la liste vide faisait supprimer tout l'audio.
        let set_aside = ["downloads.json.corrupt", "collections.json.corrupt"].iter().any(|name| root.join(name).exists());
        if !damaged && !set_aside {
            remove_orphans(&root, &entries, &collections);
        }
        let store = Self {
            root: Arc::new(root),
            entries: Arc::new(RwLock::new(entries)),
            pending: Arc::new(RwLock::new(pending)),
            collections: Arc::new(RwLock::new(collections)),
            listens: Arc::new(RwLock::new(listens)),
            persist_lock: Arc::new(Mutex::new(())),
            generation: Arc::new(AtomicU64::new(0)),
            journal_len: Arc::new(AtomicU64::new(lines as u64)),
            cover_saved: Arc::default(),
            extras: Arc::new(tokio::sync::watch::channel(0).0),
            extras_lost: Arc::default(),
        };
        // Réécrit seulement si quelque chose a changé (avant : à chaque lancement). Un échec n'empêche pas de démarrer :
        // le journal reste et sera fondu plus tard.
        if changed {
            let _ = store.persist();
        }
        if reopened.is_some() {
            let _ = store.persist_listens();
        }
        Ok(store)
    }

    /// `f` : appelée quand une pochette arrive en arrière-plan. Avant, l'app n'en savait rien : hors ligne, elle restait
    /// grise jusqu'à la relecture suivante des listes.
    pub fn on_cover_saved(&self, f: impl Fn() + Send + Sync + 'static) {
        let _ = self.cover_saved.set(Box::new(f));
    }

    fn cover_saved(&self) {
        if let Some(f) = self.cover_saved.get() {
            f();
        }
    }

    /// Attend la fin des pochettes et paroles en train d'arriver (20 s au plus) : iOS garde l'app éveillée jusque-là. Avant,
    /// suspendue dès le titre enregistré, elle les perdait.
    pub async fn extras_settled(&self) {
        let mut running = self.extras.subscribe();
        let _ = tokio::time::timeout(std::time::Duration::from_secs(20), running.wait_for(|n| *n == 0)).await;
    }

    /// Des pochettes ou paroles manquent faute de réseau : vrai une seule fois, à l'appelant de lancer leur récupération.
    pub fn take_lost_extras(&self) -> bool {
        self.extras_lost.swap(false, Ordering::AcqRel)
    }

    pub fn local(&self, id: i64) -> Option<LocalTrack> {
        let entry = self.entries.read().ok()?.get(&id)?.clone();
        let path = audio_path(&self.root, id, &entry.ext);
        path.metadata().ok()?.len().eq(&entry.bytes).then(|| LocalTrack {
            info: self.display_info(&entry),
            path,
            ext: entry.ext,
        })
    }

    /// Pochette enregistrée sur le téléphone de chaque titre téléchargé (titre → fichier), à son chemin actuel. Un accès
    /// disque par image : les titres d'un même album la partagent.
    pub fn saved_covers(&self) -> std::collections::HashMap<i64, String> {
        let mut out = std::collections::HashMap::new();
        let Ok(entries) = self.entries.read() else { return out };
        let mut files: std::collections::HashMap<&str, Option<String>> = std::collections::HashMap::new();
        for (id, entry) in entries.iter() {
            let Some(cover) = entry.cover.as_deref() else { continue };
            let file = files.entry(cover).or_insert_with(|| {
                let path = self.root.join(cover);
                path.exists().then(|| path.to_string_lossy().into_owned())
            });
            if let Some(file) = file {
                out.insert(*id, file.clone());
            }
        }
        out
    }

    /// Fiche enregistrée d'un titre téléchargé, sans regarder son fichier ni sa pochette (aucun accès disque) : ses artistes
    /// complètent une file d'attente avant le lancement du titre.
    pub fn saved_info(&self, id: i64) -> Option<TrackInfo> {
        self.entries.read().ok()?.get(&id).map(|e| e.info.clone())
    }

    /// Titre téléchargé et son fichier complet sur le téléphone. Sans copier la fiche ni chercher sa pochette (avant, via
    /// `local` : deux copies et deux accès disque, à chaque titre lancé, préparé ou téléchargé).
    pub fn contains(&self, id: i64) -> bool {
        let Some((ext, bytes)) = self.entries.read().ok().and_then(|e| e.get(&id).map(|t| (t.ext.clone(), t.bytes))) else { return false };
        audio_path(&self.root, id, &ext).metadata().is_ok_and(|m| m.len() == bytes)
    }

    /// Nom, artiste et album à jour pour des titres téléchargés (MP3 importés renommés ici ou ailleurs) :
    /// `(id, titre, artiste, album)`. Les autres infos (pochette, fichier) restent. Renvoie le nombre de titres changés.
    pub fn rename(&self, names: &[(i64, String, String, String)]) -> io::Result<usize> {
        let _guard = self.persist_lock.lock().map_err(|_| io::Error::other("écriture des manifests verrouillée"))?;
        let changed = {
            let mut entries = self.entries.write().map_err(|_| io::Error::other("index verrouillé"))?;
            let mut changed = 0;
            for (id, title, artist, album) in names {
                let Some(entry) = entries.get_mut(id) else { continue };
                let info = &mut entry.info;
                if title.trim().is_empty() || (info.title == *title && info.artist == *artist && info.album == *album) {
                    continue;
                }
                info.title.clone_from(title);
                info.artist.clone_from(artist);
                info.album.clone_from(album);
                changed += 1;
            }
            changed
        };
        if changed > 0 {
            self.persist_entries_locked()?;
        }
        Ok(changed)
    }

    /// Titres demandés pour eux-mêmes alors qu'une playlist ou un album les a déjà téléchargés, ou va le faire : gardés si cette
    /// collection est supprimée. Avant, seul un titre pas encore demandé l'était. Vrai si un titre a changé ; sinon rien n'est écrit.
    pub fn pin(&self, ids: &[i64]) -> io::Result<bool> {
        // Attendus d'abord : l'un d'eux rangé entre-temps l'est avec sa marque, ou se retrouve dans `entries` (voir `insert_if_pending`).
        let mut waiting = false;
        {
            let mut pending = self.pending.write().map_err(|_| io::Error::other("file des téléchargements verrouillée"))?;
            for id in ids {
                if let Some(job) = pending.get_mut(id).filter(|job| !job.pinned) {
                    job.pinned = true;
                    waiting = true;
                }
            }
        }
        if waiting {
            self.persist_pending()?;
        }
        let _guard = self.persist_lock.lock().map_err(|_| io::Error::other("écriture des manifests verrouillée"))?;
        let mut stored = false;
        {
            let mut entries = self.entries.write().map_err(|_| io::Error::other("index verrouillé"))?;
            for id in ids {
                if let Some(entry) = entries.get_mut(id).filter(|entry| !entry.pinned) {
                    entry.pinned = true;
                    stored = true;
                }
            }
        }
        if stored {
            self.persist_entries_locked()?;
        }
        Ok(waiting || stored)
    }

    /// Titres explicites vus dans une liste de Deezer : notés sur leur fiche, pour ceux téléchargés avant que l'app le garde.
    /// Renvoie le nombre de fiches changées ; aucune : rien n'est écrit.
    pub fn mark_explicit(&self, ids: &[i64]) -> io::Result<usize> {
        let _guard = self.persist_lock.lock().map_err(|_| io::Error::other("écriture des manifests verrouillée"))?;
        let changed = {
            let mut entries = self.entries.write().map_err(|_| io::Error::other("index verrouillé"))?;
            let mut changed = 0;
            for id in ids {
                if let Some(entry) = entries.get_mut(id).filter(|entry| !entry.info.explicit) {
                    entry.info.explicit = true;
                    changed += 1;
                }
            }
            changed
        };
        if changed > 0 {
            self.persist_entries_locked()?;
        }
        Ok(changed)
    }

    /// Fiche d'un titre téléchargé.
    pub fn entry(&self, id: i64) -> Option<OfflineTrack> {
        self.entries.read().ok().and_then(|entries| entries.get(&id).cloned())
    }

    pub fn list(&self) -> Vec<OfflineTrack> {
        let mut list: Vec<_> = self.entries.read().map(|e| e.values().cloned().collect()).unwrap_or_default();
        list.sort_by_key(|e| std::cmp::Reverse(e.downloaded_at));
        list
    }

    /// Numéros des titres téléchargés : sans copier les fiches ni regarder les fichiers (lancement plus rapide).
    pub fn ids(&self) -> Vec<i64> {
        self.entries.read().map(|e| e.keys().copied().collect()).unwrap_or_default()
    }

    /// Chaque collection, avec ses titres présents sur le téléphone et ceux qui peuvent y être : les grisés n'y comptent
    /// pas. Avant, une playlist avec un titre retiré restait à « 499/500 » pour toujours.
    pub fn collections(&self) -> Vec<(OfflineCollection, usize, usize)> {
        let available: BTreeSet<i64> = self.entries.read().map(|entries| entries.keys().copied().collect()).unwrap_or_default();
        let mut list: Vec<_> = self
            .collections
            .read()
            .map(|collections| {
                collections
                    .values()
                    .map(|collection| {
                        let count = collection.track_ids.iter().filter(|id| available.contains(*id)).count();
                        let grey: BTreeSet<i64> = collection.unavailable.iter().chain(&collection.hidden).copied().collect();
                        let total = collection.track_ids.iter().filter(|id| available.contains(*id) || !grey.contains(*id)).count();
                        (self.display_collection(collection), count, total)
                    })
                    .collect()
            })
            .unwrap_or_default();
        list.sort_by_key(|(collection, ..)| std::cmp::Reverse(collection.downloaded_at));
        list
    }

    /// Collection telle que Deezer l'a envoyée (adresse Deezer de sa pochette, sans les titres gardés qu'il n'envoie plus),
    /// si rien n'y manque sur le téléphone : sa pochette, et ses titres sauf ceux de `known` (retirés à la main, encore en
    /// file) et les grisés. Avant, un seul titre grisé ou supprimé faisait relire toute la playlist à chaque lancement.
    pub fn complete_collection(&self, kind: &str, id: u64, known: &[i64]) -> Option<OfflineCollection> {
        let mut collection = self.collections.read().ok()?.get(&collection_key(kind, id))?.clone();
        if !self.has_current_cover(&collection) {
            return None;
        }
        let known: BTreeSet<i64> = known.iter().copied().collect();
        let grey: BTreeSet<i64> = collection.unavailable.iter().copied().collect();
        {
            let entries = self.entries.read().ok()?;
            let mut missing = collection.track_ids.iter().filter(|id| !entries.contains_key(id) && !known.contains(id)).peekable();
            // Un titre grisé a pu sortir depuis : relue en entier de temps en temps.
            let recent = missing.peek().is_none() || now_s().saturating_sub(collection.read_at) < UNAVAILABLE_RECHECK_S;
            if !recent || !missing.all(|id| grey.contains(id)) {
                return None;
            }
        }
        let hidden: BTreeSet<i64> = collection.hidden.iter().copied().collect();
        collection.track_ids.retain(|id| !hidden.contains(id));
        Some(collection)
    }

    /// Sa pochette actuelle est sur le téléphone (ou elle n'en a pas). Avant, n'importe laquelle suffisait : pochette changée
    /// chez Deezer dont l'image n'avait pas pu être reçue, l'ancienne restait pour toujours.
    fn has_current_cover(&self, collection: &OfflineCollection) -> bool {
        let Some(url) = collection.cover_url.as_deref().filter(|url| is_remote(url)) else { return true };
        let wanted = collection_cover(&collection.kind, collection.id, url);
        collection.cover.as_deref().is_some_and(|cover| Path::new(cover) == wanted) && self.root.join(wanted).is_file()
    }

    /// Lue une seule fois dans l'index, sans regarder chaque fichier audio (leur taille est vérifiée à l'ouverture du
    /// stockage), et chaque pochette d'album partagée n'est cherchée qu'une fois sur le disque. Avant : deux accès disque
    /// par titre (6 000 pour 3 000 titres aimés), sur le fil principal à l'ouverture d'une page hors ligne.
    pub fn collection(&self, kind: &str, id: u64) -> Option<(OfflineCollection, Vec<TrackInfo>)> {
        let collection = self.collections.read().ok()?.get(&collection_key(kind, id))?.clone();
        let entries = self.entries.read().ok()?;
        let mut covers = std::collections::HashMap::new();
        let tracks = collection.track_ids.iter().filter_map(|id| entries.get(id)).map(|entry| self.local_info(entry, &mut covers)).collect();
        Some((self.display_collection(&collection), tracks))
    }

    /// Pareil, avec l'adresse Deezer des pochettes : l'app a déjà la liste de celles du téléphone (`saved_covers`) et la regarde en
    /// premier. Aucun accès disque par titre.
    pub fn saved_collection(&self, kind: &str, id: u64) -> Option<(OfflineCollection, Vec<TrackInfo>)> {
        let collection = self.collections.read().ok()?.get(&collection_key(kind, id))?.clone();
        let entries = self.entries.read().ok()?;
        let tracks = collection.track_ids.iter().filter_map(|id| entries.get(id)).map(|entry| entry.info.clone()).collect();
        Some((self.display_collection(&collection), tracks))
    }

    /// Fiche affichée d'un titre téléchargé : avec sa pochette enregistrée sur le téléphone si elle y est. `covers` garde
    /// la réponse par image (les titres d'un même album la partagent : un seul accès disque pour eux tous).
    fn local_info<'a>(&self, entry: &'a OfflineTrack, covers: &mut std::collections::HashMap<&'a str, Option<String>>) -> TrackInfo {
        let mut info = entry.info.clone();
        if let Some(cover) = entry.cover.as_deref() {
            let local = covers.entry(cover).or_insert_with(|| {
                let path = self.root.join(cover);
                path.exists().then(|| path.to_string_lossy().into_owned())
            });
            if let Some(path) = local {
                info.cover_url = Some(path.clone());
            }
        }
        info
    }

    pub fn standalone_infos(&self) -> Vec<TrackInfo> {
        let grouped: BTreeSet<i64> = self
            .collections
            .read()
            .map(|collections| collections.values().flat_map(|collection| collection.track_ids.iter().copied()).collect())
            .unwrap_or_default();
        // Titres téléchargés seuls, même s'ils sont aussi dans une collection téléchargée. Choisis avant d'être copiés, et une
        // vérification de pochette par image : avant, toutes les fiches étaient copiées et triées, puis une pochette
        // vérifiée sur le disque par titre, à chaque fin de téléchargement.
        let Ok(entries) = self.entries.read() else { return Vec::new() };
        let mut alone: Vec<&OfflineTrack> = entries.values().filter(|e| e.pinned || !grouped.contains(&e.info.id)).collect();
        alone.sort_by_key(|e| std::cmp::Reverse(e.downloaded_at));
        let mut covers = std::collections::HashMap::new();
        alone.into_iter().map(|entry| self.local_info(entry, &mut covers)).collect()
    }

    /// Le titre fait-il partie d'une collection téléchargée ?
    pub fn in_collection(&self, id: i64) -> bool {
        self.collections.read().is_ok_and(|collections| collections.values().any(|c| c.track_ids.contains(&id)))
    }

    /// Supprime, parmi ces titres, ceux qui ne sont plus dans aucune collection et n'ont pas été téléchargés pour
    /// eux-mêmes (titre retiré d'une playlist ou des Titres aimés). Renvoie les titres supprimés.
    fn remove_unused(&self, ids: &[i64]) -> io::Result<Vec<i64>> {
        let grouped: BTreeSet<i64> = self
            .collections
            .read()
            .map_err(|_| io::Error::other("index des playlists verrouillé"))?
            .values()
            .flat_map(|collection| collection.track_ids.iter().copied())
            .collect();
        // Un verrou à la fois : `insert_if_pending` prend `pending` puis `entries` ; les tenir ici dans l'autre ordre
        // pouvait bloquer les deux pour toujours (synchro d'une playlist pendant la fin d'un téléchargement : app figée).
        let mut pinned: BTreeSet<i64> = {
            let entries = self.entries.read().map_err(|_| io::Error::other("index des téléchargements verrouillé"))?;
            ids.iter().copied().filter(|id| entries.get(id).is_some_and(|e| e.pinned)).collect()
        };
        {
            let pending = self.pending.read().map_err(|_| io::Error::other("file des téléchargements verrouillée"))?;
            pinned.extend(ids.iter().copied().filter(|id| pending.get(id).is_some_and(|p| p.pinned)));
        }
        let unused: Vec<i64> = ids.iter().copied().filter(|id| !grouped.contains(id) && !pinned.contains(id)).collect();
        self.remove_many(&unused)?;
        Ok(unused)
    }

    /// Paroles gardées d'un titre téléchargé : `None` = rien de gardé (demander à Deezer), `Some(None)` = Deezer n'a
    /// pas de paroles pour ce titre, `Some(Some(_))` = les paroles, lisibles sans réseau.
    /// Paroles à (re)demander : jamais gardées (ou fichier abîmé), ou sans paroles synchronisées et vérifiées il y a
    /// plus d'un mois.
    fn lyrics_due(&self, id: i64) -> bool {
        if dz_api::is_episode(id) {
            return false; // un épisode de podcast n'a pas de paroles
        }
        let Ok(bytes) = std::fs::read(lyrics_path(&self.root, id)) else { return true };
        let Ok(file) = serde_json::from_slice::<LyricsFile>(&bytes) else { return true };
        !file.lyrics.is_some_and(|l| l.synced) && file.checked + LYRICS_RECHECK_DAYS <= today()
    }

    /// Paroles d'un titre téléchargé déjà demandées à Deezer aujourd'hui.
    pub fn lyrics_checked_today(&self, id: i64) -> bool {
        let file = std::fs::read(lyrics_path(&self.root, id)).ok().and_then(|b| serde_json::from_slice::<LyricsFile>(&b).ok());
        file.is_some_and(|f| f.checked == today())
    }

    /// Garde les paroles reçues pour un titre téléchargé (rien s'il ne l'est pas, ou plus).
    pub fn save_lyrics(&self, id: i64, found: Option<StoredLyrics>) -> io::Result<()> {
        if !self.entries.read().map(|e| e.contains_key(&id)).unwrap_or(false) {
            return Ok(());
        }
        let bytes = serde_json::to_vec(&LyricsFile { lyrics: found, checked: today() }).map_err(io::Error::other)?;
        // Sans attendre l'écriture physique (jusqu'à 300 à la suite) : un fichier abîmé est redemandé (voir `lyrics_due`).
        write_replace(&lyrics_path(&self.root, id), &bytes, false)
    }

    pub fn lyrics(&self, id: i64) -> Option<Option<StoredLyrics>> {
        if !self.entries.read().ok()?.contains_key(&id) {
            return None;
        }
        let bytes = std::fs::read(lyrics_path(&self.root, id)).ok()?;
        serde_json::from_slice::<LyricsFile>(&bytes).ok().map(|f| f.lyrics)
    }

    /// Place prise : l'audio d'après l'index (tailles vérifiées à l'ouverture et à chaque téléchargement), plus les
    /// pochettes et les fichiers d'index. Avant, tout le dossier était parcouru (un accès disque par fichier, des milliers
    /// avec les paroles) à chaque fin de téléchargement. Les paroles (quelques Ko par titre) ne sont pas comptées.
    pub fn total_bytes(&self) -> u64 {
        let audio: u64 = self.entries.read().map(|e| e.values().map(|t| t.bytes).sum()).unwrap_or(0);
        audio + top_level_bytes(&self.root.join("covers")) + top_level_bytes(&self.root)
    }

    /// Un titre déjà attendu pour lui-même le reste (adresse renouvelée pendant le téléchargement d'une collection).
    pub fn save_pending(&self, mut download: PendingDownload) -> io::Result<()> {
        {
            let mut pending = self.pending.write().map_err(|_| io::Error::other("file des téléchargements verrouillée"))?;
            download.pinned |= pending.get(&download.info.id).is_some_and(|p| p.pinned);
            pending.insert(download.info.id, download);
        }
        self.persist_pending()
    }

    pub fn pending(&self, id: i64) -> Option<PendingDownload> {
        self.pending.read().ok()?.get(&id).cloned()
    }

    pub fn remove_pending(&self, id: i64) -> io::Result<()> {
        self.remove_pending_many(&[id])
    }

    pub fn remove_pending_many(&self, ids: &[i64]) -> io::Result<()> {
        if ids.is_empty() {
            return Ok(());
        }
        let mut pending = self.pending.write().map_err(|_| io::Error::other("file des téléchargements verrouillée"))?;
        let before = pending.len();
        for id in ids {
            pending.remove(id);
        }
        // Aucun en attente (titres déjà téléchargés qu'on supprime) : rien à réécrire. Avant, la suppression attendait cette
        // écriture sur le fil principal.
        if pending.len() == before {
            return Ok(());
        }
        drop(pending);
        self.persist_pending()
    }

    pub fn clear_pending(&self) -> io::Result<()> {
        self.pending
            .write()
            .map_err(|_| io::Error::other("file des téléchargements verrouillée"))?
            .clear();
        self.persist_pending()
    }

    pub fn remove(&self, id: i64) -> io::Result<()> {
        self.remove_many(&[id])
    }

    /// Index réécrit AVANT de supprimer les fichiers : app tuée au milieu, les titres restants d'une playlist supprimée
    /// revenaient en titres téléchargés seuls, pour toujours ; ce ne sont plus que des orphelins, effacés au lancement.
    /// Disque plein, cette réécriture échoue : les fichiers sont supprimés quand même (c'est ce qui libère la place), puis
    /// elle est retentée.
    pub fn remove_many(&self, ids: &[i64]) -> io::Result<()> {
        if ids.is_empty() {
            return Ok(());
        }
        let was_pending = {
            let mut pending = self.pending.write().map_err(|_| io::Error::other("file des téléchargements verrouillée"))?;
            ids.iter().filter(|id| pending.remove(id).is_some()).count() > 0
        };
        let removed: Vec<OfflineTrack> = {
            let mut entries = self.entries.write().map_err(|_| io::Error::other("index des téléchargements verrouillé"))?;
            ids.iter().filter_map(|id| entries.remove(id)).collect()
        };
        let saved = removed.is_empty() || self.persist().is_ok();
        for entry in &removed {
            let _ = std::fs::remove_file(audio_path(&self.root, entry.info.id, &entry.ext));
            let _ = std::fs::remove_file(lyrics_path(&self.root, entry.info.id));
        }
        // Pochettes partagées entre les titres d'un album : supprimées seulement quand plus aucun titre ne s'en sert.
        let covers: Vec<String> = removed.iter().filter_map(|entry| entry.cover.clone()).collect();
        for cover in self.unused_covers(covers) {
            let _ = std::fs::remove_file(self.root.join(cover));
        }
        let mut first = None;
        if !saved {
            keep_first(&mut first, self.persist());
        }
        if was_pending {
            keep_first(&mut first, self.persist_pending());
        }
        first.map_or(Ok(()), Err)
    }

    /// `None` : titres absents de la collection. Sinon, ceux retirés du téléphone (pas ceux qui restent ailleurs). Tous d'un
    /// coup : avant, un par un, chaque titre réécrivait les index en entier (0,9 s pour 100 titres sur 3 000).
    pub fn remove_collection_tracks(&self, kind: &str, id: u64, track_ids: &[i64]) -> io::Result<Option<Vec<i64>>> {
        let gone: BTreeSet<i64> = track_ids.iter().copied().collect();
        let mut collections = self
            .collections
            .write()
            .map_err(|_| io::Error::other("index des playlists verrouillé"))?;
        let Some(collection) = collections.get_mut(&collection_key(kind, id)) else {
            return Ok(None);
        };
        let previous = collection.track_ids.len();
        let left: BTreeSet<i64> = collection.track_ids.iter().copied().filter(|id| gone.contains(id)).collect();
        collection.track_ids.retain(|candidate| !gone.contains(candidate));
        if collection.track_ids.len() == previous {
            return Ok(None);
        }
        drop(collections);
        let saved = self.persist_collections();
        // Retiré de la playlist (ou des Titres aimés) : plus téléchargé, sauf s'il l'a été pour lui-même ou reste ailleurs.
        let removed = self.remove_unused(&left.into_iter().collect::<Vec<_>>())?;
        saved?;
        Ok(Some(removed))
    }

    /// Ajoute un titre à une collection téléchargée, à la même place que chez Deezer : en tête des Titres aimés (du plus
    /// récent au plus ancien), à la fin d'une playlist. Avant, toujours en tête.
    /// `false` si la collection n'est pas téléchargée ou contient déjà le titre.
    pub fn add_collection_track(&self, kind: &str, id: u64, track_id: i64) -> io::Result<bool> {
        let mut collections = self
            .collections
            .write()
            .map_err(|_| io::Error::other("index des playlists verrouillé"))?;
        let Some(collection) = collections.get_mut(&collection_key(kind, id)) else {
            return Ok(false);
        };
        if collection.track_ids.contains(&track_id) {
            return Ok(false);
        }
        if kind == "loved" {
            collection.track_ids.insert(0, track_id);
        } else {
            collection.track_ids.push(track_id);
        }
        drop(collections);
        self.persist_collections()?;
        Ok(true)
    }

    pub fn remove_collection(&self, kind: &str, id: u64) -> io::Result<Vec<i64>> {
        let Some(collection) = self
            .collections
            .write()
            .map_err(|_| io::Error::other("index des playlists verrouillé"))?
            .remove(&collection_key(kind, id))
        else {
            return Ok(Vec::new());
        };
        if let Some(cover) = &collection.cover {
            let _ = std::fs::remove_file(self.root.join(cover));
        }
        // Disque plein : la réécriture peut échouer, mais les titres sont quand même supprimés (c'est ce qui libère
        // la place), puis la réécriture est retentée.
        let saved = self.persist_collections();
        // Gardés : les titres d'une autre collection téléchargée, et ceux téléchargés pour eux-mêmes.
        let mut first = None;
        let removed = match self.remove_unused(&collection.track_ids) {
            Ok(removed) => removed,
            Err(error) => {
                first = Some(error);
                Vec::new()
            }
        };
        if saved.is_err() {
            keep_first(&mut first, self.persist_collections());
        }
        first.map_or(Ok(removed), Err)
    }

    /// Change l'identifiant d'une collection téléchargée (`from` → `to`), si `to` n'existe pas déjà. Sert aux Titres
    /// aimés : téléchargés avant sous l'identifiant 0, ils sont maintenant gardés sous celui de leur profil.
    pub fn rekey_collection(&self, kind: &str, from: u64, to: u64) -> io::Result<bool> {
        let (old, new) = (collection_key(kind, from), collection_key(kind, to));
        {
            // Lecture d'abord : appelé souvent, le plus souvent pour rien.
            let collections = self.collections.read().map_err(|_| io::Error::other("index des playlists verrouillé"))?;
            if from == to || !collections.contains_key(&old) || collections.contains_key(&new) {
                return Ok(false);
            }
        }
        {
            let mut collections = self.collections.write().map_err(|_| io::Error::other("index des playlists verrouillé"))?;
            if collections.contains_key(&new) {
                return Ok(false);
            }
            let Some(mut collection) = collections.remove(&old) else { return Ok(false) };
            collection.id = to;
            collections.insert(new, collection);
        }
        self.persist_collections()?;
        Ok(true)
    }

    /// Identifiant de la collection de ce type téléchargée le plus récemment.
    pub fn latest_collection_id(&self, kind: &str) -> Option<u64> {
        let collections = self.collections.read().ok()?;
        collections.values().filter(|c| c.kind == kind).max_by_key(|c| c.downloaded_at).map(|c| c.id)
    }

    /// Numéro changé à chaque effacement complet (déconnexion). Une écoute retient celui de son début : elle n'est plus
    /// gardée après une déconnexion, même si sa fin arrive juste après (sinon elle partirait au nom du compte suivant).
    pub fn generation(&self) -> u64 {
        self.generation.load(Ordering::Acquire)
    }

    /// Garde une écoute que le réseau n'a pas permis d'envoyer. `false` : compte déconnecté depuis, rien n'est gardé.
    pub fn queue_listen(&self, listen: PendingListen, generation: u64) -> io::Result<bool> {
        {
            let mut listens = self.listens.write().map_err(|_| io::Error::other("écoutes verrouillées"))?;
            // Vérifié sous le verrou : `clear` change le numéro avant de prendre ce même verrou.
            if self.generation() != generation {
                return Ok(false);
            }
            listens.queue.push(listen);
            let excess = listens.queue.len().saturating_sub(MAX_PENDING_LISTENS);
            listens.queue.drain(..excess);
        }
        self.persist_listens()?;
        Ok(true)
    }

    /// Dernier compte ou profil ouvert (voir `ListensFile::user`).
    pub fn last_user(&self) -> u64 {
        self.listens.read().map(|l| l.user).unwrap_or(0)
    }

    /// Retient le compte ou profil ouvert ; écrit seulement s'il change. Rien après une déconnexion (voir `generation`).
    pub fn set_last_user(&self, user: u64, generation: u64) -> io::Result<()> {
        {
            let mut listens = self.listens.write().map_err(|_| io::Error::other("écoutes verrouillées"))?;
            if self.generation() != generation || listens.user == user {
                return Ok(());
            }
            listens.user = user;
        }
        self.persist_listens()
    }

    /// Écoutes en attente d'envoi, de la plus ancienne à la plus récente.
    pub fn pending_listens(&self) -> Vec<PendingListen> {
        self.listens.read().map(|l| l.queue.clone()).unwrap_or_default()
    }

    /// Retire une écoute envoyée (ou refusée par Deezer) de la file.
    pub fn remove_listen(&self, listen: &PendingListen) -> io::Result<()> {
        {
            let mut listens = self.listens.write().map_err(|_| io::Error::other("écoutes verrouillées"))?;
            let Some(index) = listens.queue.iter().position(|l| l == listen) else { return Ok(()) };
            listens.queue.remove(index);
        }
        // Fichier pas réécrit (disque plein) : l'écoute n'est plus en mémoire, elle ne repart donc plus pendant cette
        // session ; la prochaine écriture réussie l'efface du fichier. Au pire, un seul renvoi au lancement suivant.
        // (La remettre en mémoire la faisait renvoyer à Deezer à chaque envoi : comptée plusieurs fois.)
        // Sans attendre l'écriture physique : une par écoute envoyée (des centaines au retour du réseau), chacune forcée
        // sur le disque usait la mémoire flash et la batterie. Seule une coupure de courant peut perdre la dernière
        // version (au pire, une écoute renvoyée) ; l'app fermée par iOS, non.
        self.write_manifest_sync("listens.json", &*self.listens, false)
    }

    /// Écoute en cours mise de côté (à une pause) ou oubliée (`None`, à la fin de l'écoute). Rien n'est écrit si rien
    /// ne change : appelé à chaque changement de titre, ce n'est le plus souvent qu'une lecture en mémoire.
    /// Une écoute commencée avant une déconnexion n'est pas mise de côté (voir `generation`).
    pub fn set_open_listen(&self, listen: Option<PendingListen>, generation: u64) -> io::Result<()> {
        {
            let mut listens = self.listens.write().map_err(|_| io::Error::other("écoutes verrouillées"))?;
            if listen.is_some() && self.generation() != generation {
                return Ok(());
            }
            if listens.open == listen {
                return Ok(());
            }
            listens.open = listen;
        }
        // Mise de côté répétée pendant la lecture : écrite sans attendre l'écriture physique sur le disque (moins de
        // travail pour la puce de stockage et la batterie). Un plantage de l'app ne perd rien ; seule une coupure de
        // courant pourrait perdre les dernières secondes de durée de cette écoute.
        let _guard = self.persist_lock.lock().map_err(|_| io::Error::other("écriture des manifests verrouillée"))?;
        let bytes = {
            let listens = self.listens.read().map_err(|_| io::Error::other("index verrouillé"))?;
            serde_json::to_vec(&*listens).map_err(io::Error::other)?
        };
        write_replace(&self.root.join("listens.json"), &bytes, false)
    }

    /// Fin d'une écoute, en une seule écriture : l'écoute mise de côté est oubliée et, si elle compte (`Some`), elle
    /// rejoint la file des écoutes à envoyer. Écrite sur le disque AVANT tout envoi : l'app peut être fermée juste après
    /// (titre changé puis app fermée, sans réseau) sans que l'écoute soit perdue ni comptée deux fois.
    /// `false` : rien de mis en file (écoute trop courte, ou compte déconnecté depuis son début).
    pub fn close_listen(&self, listen: Option<PendingListen>, generation: u64) -> io::Result<bool> {
        let queued = {
            let mut listens = self.listens.write().map_err(|_| io::Error::other("écoutes verrouillées"))?;
            let had_open = listens.open.take().is_some();
            let queued = match listen {
                Some(listen) if self.generation() == generation => {
                    listens.queue.push(listen);
                    let excess = listens.queue.len().saturating_sub(MAX_PENDING_LISTENS);
                    listens.queue.drain(..excess);
                    true
                }
                _ => false,
            };
            if !had_open && !queued {
                return Ok(false); // rien n'a changé : aucune écriture
            }
            queued
        };
        self.persist_listens()?;
        Ok(queued)
    }

    /// Déconnexion : téléchargements et écoutes du compte.
    pub fn clear(&self) -> io::Result<()> {
        self.generation.fetch_add(1, Ordering::AcqRel);
        // Écoutes du compte qui se déconnecte : jamais envoyées au nom du compte suivant.
        if let Ok(mut listens) = self.listens.write() {
            *listens = ListensFile::default();
        }
        self.wipe(true)
    }

    /// « Tout effacer » des téléchargements : les écoutes pas encore envoyées et celle en cours restent (avant, elles
    /// étaient effacées avec, et le titre en cours n'était jamais compté).
    pub fn clear_downloads(&self) -> io::Result<()> {
        self.wipe(false)
    }

    fn wipe(&self, with_listens: bool) -> io::Result<()> {
        // Les téléchargements en cours ne seront pas enregistrés après l'effacement : la file vidée ici bloque
        // `insert_if_pending`.
        // Tout est vidé en mémoire et sur le disque AVANT d'écrire quoi que ce soit : disque plein, la première écriture
        // échouait et rien n'était effacé (les téléchargements du compte précédent restaient).
        if let Ok(mut pending) = self.pending.write() {
            pending.clear();
        }
        if let Ok(mut entries) = self.entries.write() {
            entries.clear();
        }
        if let Ok(mut collections) = self.collections.write() {
            collections.clear();
        }
        // Manifests vides écrits AVANT de supprimer les fichiers : l'app tuée entre les deux laissait sinon les
        // playlists de l'ancien compte (titres à 0/N), que la synchro retéléchargeait pour le compte suivant.
        let mut written = vec![
            ("pending.json", self.persist_pending()),
            ("downloads.json", self.persist()),
            ("collections.json", self.persist_collections()),
        ];
        if with_listens {
            written.insert(0, ("listens.json", self.persist_listens()));
        }
        let _ = std::fs::remove_file(self.root.join(JOURNAL));
        // Listes illisibles mises de côté : elles gardaient les titres et playlists du compte effacé.
        for name in ["downloads.json.corrupt", "collections.json.corrupt"] {
            let _ = std::fs::remove_file(self.root.join(name));
        }
        if with_listens {
            let _ = std::fs::remove_file(self.root.join("listens.json.corrupt"));
        }
        for folder in ["audio", "covers", "lyrics"] {
            if let Ok(files) = std::fs::read_dir(self.root.join(folder)) {
                for path in files.flatten().map(|f| f.path()) {
                    let _ = std::fs::remove_file(path);
                }
            }
        }
        // Écriture ratée (disque plein) : réessayée maintenant que la place est libérée, sinon le fichier est supprimé
        // (absent, il se lit comme vide).
        let mut first = None;
        for (name, result) in written {
            if result.is_ok() {
                continue;
            }
            let retried = match name {
                "listens.json" => self.persist_listens(),
                "pending.json" => self.persist_pending(),
                "downloads.json" => self.persist(),
                _ => self.persist_collections(),
            };
            if let Err(error) = retried {
                match std::fs::remove_file(self.root.join(name)) {
                    Ok(()) => {}
                    Err(e) if e.kind() == io::ErrorKind::NotFound => {}
                    Err(_) => {
                        first.get_or_insert(error);
                    }
                }
            }
        }
        first.map_or(Ok(()), Err)
    }

    fn display_info(&self, entry: &OfflineTrack) -> TrackInfo {
        let mut info = entry.info.clone();
        if let Some(cover) = &entry.cover {
            let path = self.root.join(cover);
            if path.exists() {
                info.cover_url = Some(path.to_string_lossy().into_owned());
            }
        }
        info
    }

    fn display_collection(&self, collection: &OfflineCollection) -> OfflineCollection {
        let mut collection = collection.clone();
        if let Some(cover) = &collection.cover {
            let path = self.root.join(cover);
            if path.exists() {
                collection.cover_url = Some(path.to_string_lossy().into_owned());
            }
        }
        collection
    }

    /// Utilisé par les tests ; les téléchargements passent par `insert_if_pending`.
    #[cfg(test)]
    fn insert(&self, mut entry: OfflineTrack) -> io::Result<()> {
        entry.pinned |= !self.in_collection(entry.info.id);
        // Verrou des écritures pris d'abord (même ordre que `write_manifest`) : la ligne du journal ne peut pas arriver
        // après une réécriture complète qui aurait déjà retiré ce titre.
        let _guard = self.persist_lock.lock().map_err(|_| io::Error::other("écriture des manifests verrouillée"))?;
        let previous = {
            let mut entries = self.entries.write().map_err(|_| io::Error::other("index des téléchargements verrouillé"))?;
            entry.pinned |= entries.get(&entry.info.id).is_some_and(|old| old.pinned);
            entries.insert(entry.info.id, entry.clone())
        };
        if let Err(error) = self.journal_entry_locked(&entry) {
            // Pas enregistré sur le disque (plein) : il ne doit pas apparaître téléchargé en mémoire non plus.
            self.restore_entry(entry.info.id, previous);
            return Err(error);
        }
        Ok(())
    }

    /// Enregistre un titre importé seulement s'il est encore attendu : annulé (ou compte déconnecté) pendant
    /// le déchiffrement, il n'est pas remis dans les téléchargements.
    fn insert_if_pending(&self, mut entry: OfflineTrack) -> io::Result<bool> {
        let guard = self.persist_lock.lock().map_err(|_| io::Error::other("écriture des manifests verrouillée"))?;
        let (job, previous) = {
            let mut pending = self.pending.write().map_err(|_| io::Error::other("file des téléchargements verrouillée"))?;
            let Some(job) = pending.remove(&entry.info.id) else {
                return Ok(false);
            };
            let mut entries = self.entries.write().map_err(|_| io::Error::other("index des téléchargements verrouillé"))?;
            entry.pinned |= job.pinned || entries.get(&entry.info.id).is_some_and(|old| old.pinned);
            let previous = entries.insert(entry.info.id, entry.clone());
            (job, previous)
        };
        if let Err(error) = self.journal_entry_locked(&entry) {
            drop(guard);
            // Pas enregistré (disque plein) : retour à l'état d'avant, le titre reste attendu.
            self.restore_entry(entry.info.id, previous);
            if let Ok(mut pending) = self.pending.write() {
                pending.entry(entry.info.id).or_insert(job);
            }
            return Err(error);
        }
        drop(guard);
        // Titre enregistré : si la file ne peut pas être réécrite, il en est retiré au prochain lancement (voir `open`).
        let _ = self.persist_pending();
        Ok(true)
    }

    /// Annule un ajout en mémoire : remet l'ancienne fiche du titre s'il y en avait une, sinon le retire.
    fn restore_entry(&self, id: i64, previous: Option<OfflineTrack>) {
        if let Ok(mut entries) = self.entries.write() {
            match previous {
                Some(old) => {
                    entries.insert(id, old);
                }
                None => {
                    entries.remove(&id);
                }
            }
        }
    }

    fn insert_collection(&self, collection: OfflineCollection) -> io::Result<()> {
        self.collections
            .write()
            .map_err(|_| io::Error::other("index des playlists verrouillé"))?
            .insert(collection.key(), collection);
        self.persist_collections()
    }

    /// Instantané pris sous le verrou d'écriture : le dernier écrit est toujours le plus récent.
    fn write_manifest<T: Serialize>(&self, name: &str, value: &RwLock<T>) -> io::Result<()> {
        self.write_manifest_sync(name, value, true)
    }

    /// `sync` : voir `write_replace`.
    fn write_manifest_sync<T: Serialize>(&self, name: &str, value: &RwLock<T>, sync: bool) -> io::Result<()> {
        let _guard = self.persist_lock.lock().map_err(|_| io::Error::other("écriture des manifests verrouillée"))?;
        let bytes = {
            let value = value.read().map_err(|_| io::Error::other("index verrouillé"))?;
            serde_json::to_vec(&*value).map_err(io::Error::other)?
        };
        write_replace(&self.root.join(name), &bytes, sync)
    }

    /// Réécriture complète de `downloads.json` (le journal y est alors fondu et vidé).
    fn persist(&self) -> io::Result<()> {
        let _guard = self.persist_lock.lock().map_err(|_| io::Error::other("écriture des manifests verrouillée"))?;
        self.persist_entries_locked()
    }

    /// À appeler sous `persist_lock`.
    fn persist_entries_locked(&self) -> io::Result<()> {
        let bytes = {
            let entries = self.entries.read().map_err(|_| io::Error::other("index verrouillé"))?;
            serde_json::to_vec(&*entries).map_err(io::Error::other)?
        };
        write_atomic(&self.root.join("downloads.json"), &bytes)?;
        match std::fs::remove_file(self.root.join(JOURNAL)) {
            Ok(()) => {}
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            // Journal resté là : relu au lancement, ses lignes redonnent les mêmes titres (sans effet).
            Err(_) => {}
        }
        self.journal_len.store(0, Ordering::Release);
        Ok(())
    }

    /// Ajoute un titre au journal (une ligne, écrite jusqu'au disque) ; toutes les `JOURNAL_MAX` lignes, réécriture
    /// complète à la place. À appeler sous `persist_lock`, après l'avoir mis dans `entries`.
    fn journal_entry_locked(&self, entry: &OfflineTrack) -> io::Result<()> {
        use std::io::Write as _;
        if self.journal_len.load(Ordering::Acquire) >= JOURNAL_MAX as u64 {
            return self.persist_entries_locked();
        }
        // Saut de ligne AVANT aussi : une ligne coupée net (coupure de courant) ne se colle plus à la suivante, qui était
        // alors illisible (titre perdu, son audio effacé comme orphelin). Les lignes vides sont ignorées à la lecture.
        let mut line = vec![b'\n'];
        line.extend(serde_json::to_vec(entry).map_err(io::Error::other)?);
        line.push(b'\n');
        let mut file = std::fs::OpenOptions::new().create(true).append(true).open(self.root.join(JOURNAL))?;
        let start = file.metadata()?.len();
        if let Err(error) = file.write_all(&line).and_then(|()| file.sync_data()) {
            // Ligne à moitié écrite (disque plein) : retirée, sinon la suivante s'y collerait et les deux seraient perdues.
            let _ = file.set_len(start);
            return Err(error);
        }
        self.journal_len.fetch_add(1, Ordering::AcqRel);
        Ok(())
    }

    /// Pas d'écriture physique attendue : la file n'est qu'une aide (l'app garde sa propre liste des téléchargements
    /// en cours et redemande ceux qui manquent), et elle est réécrite à chaque titre.
    fn persist_pending(&self) -> io::Result<()> {
        let _guard = self.persist_lock.lock().map_err(|_| io::Error::other("écriture des manifests verrouillée"))?;
        let bytes = {
            let pending = self.pending.read().map_err(|_| io::Error::other("index verrouillé"))?;
            serde_json::to_vec(&*pending).map_err(io::Error::other)?
        };
        write_replace(&self.root.join("pending.json"), &bytes, false)
    }

    /// Parmi ces pochettes, celles qu'aucun titre ni aucune collection n'utilise plus (à supprimer du disque).
    fn unused_covers(&self, candidates: Vec<String>) -> Vec<String> {
        if candidates.is_empty() {
            return candidates;
        }
        let mut used: BTreeSet<String> =
            self.entries.read().map(|e| e.values().filter_map(|entry| entry.cover.clone()).collect()).unwrap_or_default();
        if let Ok(collections) = self.collections.read() {
            used.extend(collections.values().filter_map(|c| c.cover.clone()));
        }
        let mut seen = BTreeSet::new();
        candidates.into_iter().filter(|cover| !used.contains(cover) && seen.insert(cover.clone())).collect()
    }

    fn persist_collections(&self) -> io::Result<()> {
        self.write_manifest("collections.json", &*self.collections)
    }

    fn persist_listens(&self) -> io::Result<()> {
        self.write_manifest("listens.json", &*self.listens)
    }

    #[cfg(test)]
    fn update_cover(&self, id: i64, cover: String) -> io::Result<()> {
        self.apply_cover_updates(&[CoverUpdate { id, cover: Some(cover), url: None, failed: false }]).map(|_| ())
    }

    /// Applique un paquet de vérifications de pochettes en une seule écriture du manifest. Renvoie les anciennes
    /// images remplacées (à supprimer du disque).
    fn apply_cover_updates(&self, updates: &[CoverUpdate]) -> io::Result<Vec<String>> {
        if updates.is_empty() {
            return Ok(Vec::new());
        }
        let mut replaced = Vec::new();
        let mut changed = Vec::new();
        // Verrou des écritures d'abord (même ordre que `write_manifest`).
        let _guard = self.persist_lock.lock().map_err(|_| io::Error::other("écriture des manifests verrouillée"))?;
        {
            let mut entries = self.entries.write().map_err(|_| io::Error::other("index des téléchargements verrouillé"))?;
            for update in updates {
                // Titre supprimé pendant la vérification : rien à faire.
                let Some(entry) = entries.get_mut(&update.id) else { continue };
                changed.push(update.id);
                if let Some(cover) = &update.cover {
                    if let Some(old) = entry.cover.replace(cover.clone()).filter(|old| old != cover) {
                        replaced.push(old);
                    }
                }
                if update.failed {
                    entry.cover_tries = entry.cover_tries.saturating_add(1);
                    entry.cover_retry_at = now_s() + cover_retry_delay(entry.cover_tries);
                    continue;
                }
                if let Some(url) = &update.url {
                    entry.info.cover_url = Some(url.clone());
                }
                entry.cover_version = COVER_VERSION;
                entry.cover_tries = 0;
                entry.cover_retry_at = 0;
            }
        }
        // Peu de titres (pochette d'un titre qui vient d'être téléchargé) : une ligne de journal chacun ; un gros lot
        // (vérification de toute la bibliothèque) : une seule réécriture complète.
        if changed.len() > 10 {
            self.persist_entries_locked()?;
        } else {
            for id in changed {
                let entry = self.entries.read().ok().and_then(|e| e.get(&id).cloned());
                if let Some(entry) = entry {
                    self.journal_entry_locked(&entry)?;
                }
            }
        }
        // Une image remplacée peut servir encore à d'autres titres du même album.
        Ok(self.unused_covers(replaced))
    }

    /// `false` : collection supprimée, ou pochette changée depuis (`url` n'est plus la sienne) ; l'image n'y sert pas.
    fn update_collection_cover(&self, kind: &str, id: u64, url: &str, cover: String) -> io::Result<bool> {
        let mut collections = self.collections.write().map_err(|_| io::Error::other("index des playlists verrouillé"))?;
        let Some(collection) = collections.get_mut(&collection_key(kind, id)).filter(|c| c.cover_url.as_deref() == Some(url)) else {
            return Ok(false);
        };
        collection.cover = Some(cover);
        drop(collections);
        self.persist_collections()?;
        Ok(true)
    }
}

/// Titres retirés d'une collection à la synchro au-delà desquels on soupçonne une réponse incomplète : 20, ou un quart
/// de la collection si elle est grande.
fn sync_removal_limit(previous: usize) -> usize {
    (previous / 4).max(20)
}

/// Parmi ces titres absents de la réponse de Deezer, ceux qu'il a retirés de son catalogue (plus de fiche, ou plus aucun
/// droit) : il ne les envoie plus, mais personne ne les a enlevés de la collection. Avant, la synchro les supprimait du
/// téléphone, alors qu'ils ne peuvent plus être retéléchargés. `None` : Deezer ne répond pas, on ne sait pas.
async fn withdrawn(api: &DeezerClient, dropped: &[i64]) -> Option<BTreeSet<i64>> {
    #[cfg(test)]
    return tests::withdrawn(api, dropped);
    #[cfg(not(test))]
    {
        // MP3 importés et épisodes : retirés par l'utilisateur ou leur éditeur, comme avant.
        let mut gone: BTreeSet<i64> = dropped.iter().copied().filter(|id| *id > 0 && !dz_api::is_episode(*id)).collect();
        let songs: Vec<i64> = gone.iter().copied().collect();
        for chunk in songs.chunks(100) {
            for track in api.tracks_info(chunk).await.ok()? {
                if !(track.restricted && track.fallback_id.is_none()) {
                    gone.remove(&track.id);
                }
            }
        }
        Some(gone)
    }
}

/// `list` avec les titres `keep` remis à leur place de `before` (après le titre qui les précédait).
fn put_back(list: &[i64], before: &[i64], keep: &BTreeSet<i64>) -> Vec<i64> {
    let there: BTreeSet<i64> = list.iter().copied().collect();
    let mut after: BTreeMap<Option<i64>, Vec<i64>> = BTreeMap::new();
    let mut last = None;
    for id in before {
        if there.contains(id) {
            last = Some(*id);
        } else if keep.contains(id) {
            after.entry(last).or_default().push(*id);
        }
    }
    let mut out = after.remove(&None).unwrap_or_default();
    for id in list {
        out.push(*id);
        out.extend(after.remove(&Some(*id)).unwrap_or_default());
    }
    out
}

pub async fn store_collection(api: Arc<DeezerClient>, store: OfflineStore, collection: OfflineCollection) -> Result<OfflineCollection, DownloadError> {
    store_collection_removing(api, store, collection).await.map(|(saved, _)| saved)
}

/// Comme `store_collection`, avec les titres retirés du téléphone parce qu'ils ne sont plus dans la collection chez
/// Deezer (l'app annule leur téléchargement s'il était encore en attente).
pub async fn store_collection_removing(
    api: Arc<DeezerClient>,
    store: OfflineStore,
    mut collection: OfflineCollection,
) -> Result<(OfflineCollection, Vec<i64>), DownloadError> {
    let kind = collection.kind.clone();
    let id = collection.id;
    let previous = store.collections.read().ok().and_then(|collections| collections.get(&collection_key(&kind, id)).cloned());
    let previous_cover = previous.as_ref().and_then(|saved| {
        saved.cover.as_ref().filter(|cover| store.root.join(cover).is_file()).cloned()
    });
    // Adresse locale (copie hors ligne affichée) ou absente : on garde l'adresse Deezer déjà enregistrée,
    // sinon la pochette serait perdue puis effacée comme orpheline.
    if !collection.cover_url.as_deref().is_some_and(is_remote) {
        if let Some(saved) = &previous {
            collection.cover_url = saved.cover_url.clone();
        }
    }
    // L'ancienne pochette reste en place pendant le téléchargement de la nouvelle (gardée si celui-ci échoue).
    collection.cover = previous_cover.clone();
    // Déjà téléchargée : sa date reste. Avant, chaque lancement les redatait une à une, et la page Téléchargements
    // s'inversait. Sauf les titres aimés : leur date dit quel profil a servi en dernier (voir `latest_collection_id`).
    if let Some(saved) = previous.as_ref().filter(|_| kind != "loved") {
        collection.downloaded_at = saved.downloaded_at;
    }
    // Titres retirés de la collection chez Deezer (synchro) : plus téléchargés, sauf s'ils l'ont été pour eux-mêmes ou
    // restent dans une autre collection. Une liste bien plus courte qu'avant peut venir d'une réponse incomplète de
    // Deezer (page manquante) : rien n'est supprimé dans ce cas, mieux vaut garder des titres en trop qu'en perdre.
    // Ils restent alors dans la collection : sortis de toute collection, ils devenaient des titres téléchargés seuls,
    // gardés pour toujours (même la collection supprimée).
    let dropped: Vec<i64> = previous.as_ref().map_or_else(Vec::new, |saved| {
        let kept: BTreeSet<i64> = collection.track_ids.iter().copied().collect();
        saved.track_ids.iter().copied().filter(|id| !kept.contains(id)).collect()
    });
    let gone = if dropped.is_empty() { Some(BTreeSet::new()) } else { withdrawn(&api, &dropped).await };
    // Pas de réponse sur ces titres : aucun n'est supprimé cette fois.
    let unsure = gone.is_none();
    let mut gone = gone.unwrap_or_default();
    // Gardés pour leur fichier : ceux qui n'en ont pas partent comme les autres. Avant, un titre grisé jamais téléchargé, enlevé
    // de la playlist, y restait compté pour toujours (« 100/101 »), et elle était relue en entier à chaque lancement.
    if let Ok(entries) = store.entries.read() {
        gone.retain(|id| entries.contains_key(id));
    }
    let dropped: Vec<i64> = dropped.into_iter().filter(|id| !gone.contains(id)).collect();
    let mut dropped_sorted = dropped.clone();
    dropped_sorted.sort_unstable();
    let large = previous.as_ref().is_some_and(|saved| dropped.len() > sync_removal_limit(saved.track_ids.len()));
    // Même forte baisse (mêmes titres en moins) à deux synchros de suite : c'est un vrai retrait (25 titres retirés d'une
    // playlist de 100…), appliqué. Avant, il ne l'était jamais : les titres restaient téléchargés pour rien.
    let confirmed = large && previous.as_ref().is_some_and(|saved| saved.pending_drop == dropped_sorted);
    let suspicious = unsure || large && !confirmed;
    if let Some(saved) = previous.as_ref().filter(|_| suspicious || !gone.is_empty()) {
        let mut keep = gone.clone();
        if suspicious {
            keep.extend(dropped.iter().copied());
        }
        collection.track_ids = put_back(&collection.track_ids, &saved.track_ids, &keep);
    }
    if suspicious && !unsure {
        collection.pending_drop = dropped_sorted;
    }
    collection.hidden = gone.into_iter().collect();
    store.insert_collection(collection.clone())?;
    let removed = if suspicious || dropped.is_empty() { Vec::new() } else { store.remove_unused(&dropped)? };
    if !store.has_current_cover(&collection) {
        if let Some(url) = collection.cover_url.clone().filter(|url| is_remote(url)) {
            fetch_collection_cover(api, store.clone(), kind.clone(), id, url);
        }
    }
    Ok((store.collection(&kind, id).map(|(collection, _)| collection).unwrap_or(collection), removed))
}

/// Fichier de la pochette d'une collection. Nom qui dépend de l'adresse de l'image : une nouvelle pochette a un nouveau
/// fichier, et l'app ne garde plus l'ancienne affichée (mémoire des images rangée par chemin). L'ancien fichier part au
/// rangement suivant.
fn collection_cover(kind: &str, id: u64, url: &str) -> PathBuf {
    use std::hash::{Hash, Hasher};
    let safe_kind: String = kind.chars().map(|c| if c.is_ascii_alphanumeric() { c } else { '-' }).collect();
    let mut h = std::collections::hash_map::DefaultHasher::new();
    url.hash(&mut h);
    PathBuf::from("covers").join(format!("collection-{safe_kind}-{id}-{:016x}.jpg", h.finish()))
}

/// Pochette d'une collection, en arrière-plan. Avant, attendue : après « Télécharger », aucun titre ne partait tant qu'elle
/// n'était pas arrivée (jusqu'à 20 s sur un réseau faible).
fn fetch_collection_cover(api: Arc<DeezerClient>, store: OfflineStore, kind: String, id: u64, url: String) {
    tokio::spawn(async move {
        let relative = collection_cover(&kind, id, &url);
        if let Ok(Some(cover)) = download_image(&api, &store.root, &url, relative).await {
            match store.update_collection_cover(&kind, id, &url, cover.clone()) {
                Ok(true) => store.cover_saved(),
                // Collection supprimée ou pochette changée pendant ce temps : l'image n'est plus utile.
                Ok(false) => drop(tokio::fs::remove_file(store.root.join(cover)).await),
                Err(_) => {}
            }
        }
    });
}

/// Copie déchiffrée d'un fichier téléchargé par iOS. Synchrone : appelée dans `spawn_blocking`, pour que le
/// déchiffrement (gourmand en CPU) n'occupe pas les deux threads du runtime partagés avec le lecteur.
/// `cuts` : plages d'octets du fichier reçu à ne pas garder (pubs d'un épisode de podcast).
fn decrypt_file(source: &Path, part: &Path, dec: &dyn ChunkDecryptor, cuts: Vec<(u64, u64)>) -> Result<u64, DownloadError> {
    use std::io::{Read as _, Write as _};
    let mut input = Spliced::new(std::fs::File::open(source)?, cuts);
    let mut output = std::io::BufWriter::new(std::fs::File::create(part)?);
    let mut buffer = vec![0u8; CHUNK * 64];
    let mut tail: Vec<u8> = Vec::with_capacity(CHUNK * 65);
    let mut index = 0u64;
    let mut written = 0u64;
    loop {
        let count = input.read(&mut buffer)?;
        if count == 0 {
            break;
        }
        tail.extend_from_slice(&buffer[..count]);
        let full = tail.len() / CHUNK * CHUNK;
        if full == 0 {
            continue;
        }
        for chunk in tail[..full].chunks_exact_mut(CHUNK) {
            dec.decrypt_chunk(index, chunk);
            index += 1;
        }
        output.write_all(&tail[..full])?;
        written += full as u64;
        tail.drain(..full);
    }
    if written == 0 {
        return Err(DownloadError::Incomplete);
    }
    if !tail.is_empty() {
        output.write_all(&tail)?;
        written += tail.len() as u64;
    }
    let file = output.into_inner().map_err(|error| error.into_error())?;
    file.sync_all()?;
    Ok(written)
}

pub async fn import_download(
    api: Arc<DeezerClient>,
    store: OfflineStore,
    pending: PendingDownload,
    source: PathBuf,
) -> Result<OfflineTrack, DownloadError> {
    let PendingDownload { mut info, stream_id, ext, encrypted, cuts, .. } = pending;
    let id = info.id;
    let dec: Arc<dyn ChunkDecryptor> = if encrypted { dz_decrypt::decryptor(stream_id) } else { Arc::new(Passthrough) };
    let part = store.root.join("audio").join(format!("{id}.part"));
    let final_path = audio_path(&store.root, id, &ext);
    // Titre déjà téléchargé (mise à jour de la qualité) : il garde sa pochette, et son fichier actuel n'est retiré qu'une
    // fois le nouveau enregistré (sinon, il est remis en place). Le titre reste écoutable pendant toute la mise à jour.
    let previous = store.entries.read().ok().and_then(|entries| entries.get(&id).cloned());
    let kept = previous.as_ref().map(|p| audio_path(&store.root, id, &p.ext));
    // Date d'ajout (tri hors ligne) : la fiche redemandée pour une mise à jour de la qualité ne l'a pas. Avant, elle était perdue.
    info.added_at = info.added_at.or(previous.as_ref().and_then(|p| p.info.added_at));
    let aside = store.root.join("audio").join(format!("{id}.old"));

    // Épisode dont une pub est retirée au début : la coupe peut laisser quelques octets avant le premier son, que le
    // lecteur saute. C'est donc le fichier reçu qui est vérifié, pas le résultat.
    if !cuts.is_empty() && !valid_audio(&source, &ext).await? {
        return Err(DownloadError::InvalidAudio);
    }
    let spliced = !cuts.is_empty();
    let blocking_part = part.clone();
    let result = tokio::task::spawn_blocking(move || decrypt_file(&source, &blocking_part, dec.as_ref(), cuts))
        .await
        .map_err(|error| DownloadError::Io(io::Error::other(error)))
        .and_then(|result| result);
    let written = match result {
        Ok(written) => written,
        Err(error) => {
            let _ = tokio::fs::remove_file(&part).await;
            return Err(error);
        }
    };
    if !spliced && !valid_audio(&part, &ext).await? {
        let _ = tokio::fs::remove_file(&part).await;
        return Err(DownloadError::InvalidAudio);
    }
    // Même nom de fichier que l'actuel (même format) : l'actuel est mis de côté d'abord.
    let same_file = kept.as_ref() == Some(&final_path);
    let set_aside = same_file && tokio::fs::rename(&final_path, &aside).await.is_ok();
    if !same_file {
        let _ = tokio::fs::remove_file(&final_path).await;
    }
    if let Err(error) = tokio::fs::rename(&part, &final_path).await {
        let _ = tokio::fs::remove_file(&part).await;
        if set_aside {
            let _ = tokio::fs::rename(&aside, &final_path).await;
        }
        return Err(error.into());
    }
    // Enregistré tout de suite : avant, l'app attendait la pochette (jusqu'à une dizaine de requêtes) et les paroles
    // (jusqu'à 3 essais de 20 s) avant de considérer le titre téléchargé, titre après titre. Elles suivent en arrière-plan.
    let entry = OfflineTrack {
        info,
        ext,
        bytes: written,
        // Mise à jour de la qualité : sa date reste. Avant, la liste des titres téléchargés s'inversait.
        downloaded_at: previous.as_ref().map_or_else(now_s, |p| p.downloaded_at),
        cover_version: previous.as_ref().map_or(0, |p| p.cover_version),
        cover: previous.as_ref().and_then(|p| p.cover.clone()),
        pinned: false, // décidé à l'enregistrement
        cover_tries: previous.as_ref().map_or(0, |p| p.cover_tries),
        cover_retry_at: previous.as_ref().map_or(0, |p| p.cover_retry_at),
    };
    let saving = (store.clone(), entry.clone());
    let saved = tokio::task::spawn_blocking(move || saving.0.insert_if_pending(saving.1))
        .await
        .unwrap_or_else(|error| Err(io::Error::other(error)));
    match saved {
        Ok(true) => {
            // Fichier de l'ancienne qualité : retiré maintenant que le nouveau est enregistré.
            if set_aside {
                let _ = tokio::fs::remove_file(&aside).await;
            } else if let Some(old) = kept.filter(|old| *old != final_path) {
                let _ = tokio::fs::remove_file(old).await;
            }
            fetch_extras(api, store, entry.clone());
            Ok(entry)
        }
        Ok(false) => {
            undo_import(&store, id, &final_path, previous.is_some(), set_aside.then_some(&aside), entry.cover.as_deref()).await;
            Err(DownloadError::Cancelled)
        }
        Err(error) => {
            undo_import(&store, id, &final_path, previous.is_some(), set_aside.then_some(&aside), entry.cover.as_deref()).await;
            Err(error.into())
        }
    }
}

/// Titre pas enregistré : mise à jour de la qualité annulée, il garde son fichier d'avant (remis en place s'il avait été
/// mis de côté) ; nouveau titre, ses fichiers partent.
async fn undo_import(store: &OfflineStore, id: i64, audio: &Path, update: bool, aside: Option<&PathBuf>, cover: Option<&str>) {
    if !update {
        discard(store, audio, cover).await;
        return;
    }
    let _ = tokio::fs::remove_file(audio).await;
    if let Some(aside) = aside {
        // Supprimé des téléchargements entre-temps : son ancien fichier part aussi (sinon, orphelin jusqu'au lancement).
        if store.entries.read().is_ok_and(|entries| entries.contains_key(&id)) {
            let _ = tokio::fs::rename(aside, audio).await;
        } else {
            let _ = tokio::fs::remove_file(aside).await;
        }
    }
}

/// Pochette et paroles d'un titre qui vient d'être enregistré, en arrière-plan. Sans réseau ou sans session, rien n'est
/// marqué : la vérification des pochettes et la récupération des paroles à l'ouverture de la session s'en chargent.
fn fetch_extras(api: Arc<DeezerClient>, store: OfflineStore, entry: OfflineTrack) {
    struct Running(OfflineStore);
    impl Drop for Running {
        fn drop(&mut self) {
            self.0.extras.send_modify(|n| *n -= 1);
        }
    }
    store.extras.send_modify(|n| *n += 1);
    let running = Running(store.clone());
    tokio::spawn(async move {
        let _running = running;
        let id = entry.info.id;
        // Mise à jour de la qualité : la pochette du fichier d'avant est gardée (avant, elle était revérifiée à chaque
        // titre mis à jour). Sa vérification habituelle s'en occupe si elle doit changer.
        let kept = entry.cover.as_ref().is_some_and(|cover| store.root.join(cover).exists());
        if !kept {
            let mut info = entry.info;
            let original = info.cover_url.clone();
            let fetched = download_cover(&api, &store.root, &mut info).await;
            let connected = api.session().await.is_some();
            // Réseau coupé pendant le téléchargement de la pochette : rien de noté, la vérification suivante s'en charge.
            let cover = fetched.as_ref().ok().cloned().flatten();
            if cover.is_none() && !(connected && fetched.is_ok()) {
                store.extras_lost.store(true, Ordering::Release);
            }
            if cover.is_some() || (connected && fetched.is_ok()) {
                let url = info.cover_url.filter(|url| original.as_ref() != Some(url));
                let update = CoverUpdate { id, cover: cover.clone(), url, failed: cover.is_none() };
                if let Ok(replaced) = store.apply_cover_updates(&[update]) {
                    if cover.is_some() {
                        store.cover_saved();
                    }
                    for old in replaced {
                        let _ = tokio::fs::remove_file(store.root.join(old)).await;
                    }
                }
            }
            // Titre supprimé pendant ce temps : l'image n'est plus utile.
            for unused in store.unused_covers(cover.into_iter().collect()) {
                let _ = tokio::fs::remove_file(store.root.join(unused)).await;
            }
        }
        // Paroles déjà gardées (mise à jour de la qualité) : redemandées seulement quand c'est dû. Avant, à chaque titre
        // mis à jour.
        if store.lyrics_due(id) {
            fetch_lyrics_if_connected(&api, &store, id).await;
        }
    });
}

/// Fichiers d'un titre finalement non enregistré (annulé pendant son téléchargement).
async fn discard(store: &OfflineStore, audio: &Path, cover: Option<&str>) {
    let _ = tokio::fs::remove_file(audio).await;
    // Pochette partagée avec un autre titre du même album : gardée.
    for cover in store.unused_covers(cover.into_iter().map(str::to_owned).collect()) {
        let _ = tokio::fs::remove_file(store.root.join(cover)).await;
    }
}

/// Paroles d'un titre qui vient d'être téléchargé. Seulement si une session est ouverte : sinon (app lancée sans
/// réseau), elles seront récupérées par `repair_lyrics` à l'ouverture de la session. Un échec ne bloque jamais le titre.
async fn fetch_lyrics_if_connected(api: &DeezerClient, store: &OfflineStore, id: i64) {
    if api.session().await.is_none() || fetch_lyrics(api, store, id).await == LyricsFetch::NetworkDown {
        store.extras_lost.store(true, Ordering::Release);
    }
}

/// Demande les paroles d'un titre à Deezer et les garde sur le téléphone (absence de paroles comprise).
async fn fetch_lyrics(api: &DeezerClient, store: &OfflineStore, id: i64) -> LyricsFetch {
    let found = match api.lyrics(id).await {
        Ok(found) => found,
        Err(dz_api::DeezerError::Http(e)) if e.is_connect() || e.is_timeout() => return LyricsFetch::NetworkDown,
        // Deezer refuse ou est en panne : pareil pour les suivants. Avant, jusqu'à 600 demandes de plus partaient aussitôt.
        Err(dz_api::DeezerError::Http(e)) if e.status().is_some_and(|s| s.as_u16() == 429 || s.is_server_error()) => return LyricsFetch::NetworkDown,
        Err(dz_api::DeezerError::InvalidArl | dz_api::DeezerError::SessionExpired | dz_api::DeezerError::Unreachable) => return LyricsFetch::NetworkDown,
        // Trop de requêtes : Deezer refuse tout pendant un moment, inutile de continuer avec les titres suivants.
        Err(dz_api::DeezerError::Gateway(g)) if g.to_ascii_uppercase().contains("QUOTA") => return LyricsFetch::NetworkDown,
        Err(_) => return LyricsFetch::Failed,
    };
    // Titre supprimé pendant la demande : rien n'est gardé (voir `save_lyrics`).
    match store.save_lyrics(id, found.map(stored_lyrics)) {
        Ok(()) => LyricsFetch::Stored,
        Err(_) => LyricsFetch::Failed,
    }
}

pub fn stored_lyrics(l: dz_api::Lyrics) -> StoredLyrics {
    StoredLyrics {
        synced: l.synced,
        lines: l.lines.into_iter().map(|x| StoredLyricLine { ms: x.ms, text: x.text }).collect(),
        copyright: l.copyright,
    }
}

/// Récupère les paroles des titres téléchargés qui n'en ont pas encore (téléchargés avant cette version, ou sans réseau
/// à ce moment-là). À lancer une fois la session Deezer ouverte ; s'arrête au premier signe d'absence de réseau.
pub async fn repair_lyrics(api: Arc<DeezerClient>, store: OfflineStore) {
    if REPAIRING_LYRICS.swap(true, Ordering::AcqRel) {
        return;
    }
    struct Release;
    impl Drop for Release {
        fn drop(&mut self) {
            REPAIRING_LYRICS.store(false, Ordering::Release);
        }
    }
    let _release = Release;
    // Absentes, illisibles (fichier abîmé), ou sans paroles synchronisées depuis plus d'un mois : redemandées.
    // Hors des fils du cœur, qui servent aussi au lecteur et à l'accueil au moment où la session s'ouvre. Chaque fichier n'est
    // relu qu'une fois par jour ; les autres fois, seuls les titres sans fichier sont cherchés, d'un regard sur le dossier.
    // Avant, tous étaient relus à chaque ouverture de session (0,2 s de calcul pour 5 000 titres sur PC).
    let scan = store.clone();
    let Ok((missing, full)) = tokio::task::spawn_blocking(move || {
        let ids: Vec<i64> = scan.entries.read().map(|e| e.keys().copied().collect()).unwrap_or_default();
        let full = std::fs::read_to_string(scan.root.join(LYRICS_DAY)).ok().and_then(|d| d.parse().ok()) != Some(today());
        let there: std::collections::HashSet<std::ffi::OsString> = match std::fs::read_dir(scan.root.join("lyrics")) {
            Ok(files) if !full => files.flatten().map(|f| f.file_name()).collect(),
            _ => Default::default(),
        };
        let due = |id: &i64| (full || !lyrics_path(&scan.root, *id).file_name().is_some_and(|name| there.contains(name))) && scan.lyrics_due(*id);
        (ids.into_iter().filter(due).take(LYRICS_RECHECK_MAX).collect::<Vec<i64>>(), full)
    })
    .await
    else {
        return;
    };
    // Par petits paquets : quelques requêtes à la fois, et arrêt dès que le réseau manque.
    for chunk in missing.chunks(3) {
        let results = futures_util::future::join_all(chunk.iter().map(|id| fetch_lyrics(&api, &store, *id))).await;
        if results.contains(&LyricsFetch::NetworkDown) {
            store.extras_lost.store(true, Ordering::Release);
            return;
        }
    }
    // Tout revu : pas avant demain. Il en restait : la suite à la prochaine ouverture de session, comme avant.
    if full && missing.len() < LYRICS_RECHECK_MAX {
        let _ = std::fs::write(store.root.join(LYRICS_DAY), today().to_string());
    }
}

/// Vérifie une fois les pochettes des titres téléchargés en version < `COVER_VERSION`, ou dont l'image manque : une
/// pochette supprimée par Deezer avait pu être gardée comme une image toute blanche, ou réparée avec la pochette d'un
/// autre titre. À lancer une fois la session ouverte : les adresses d'origine sont redemandées à Deezer (une requête
/// pour 100 titres), puis chaque pochette est réparée titre par titre si besoin. Sans réseau ou sans session, rien
/// n'est marqué vérifié et tout reprend plus tard. Le manifest est écrit par paquets (pas une écriture par titre).
/// Vrai si des pochettes ont été enregistrées (sinon rien à relire côté interface).
pub async fn repair_covers(api: Arc<DeezerClient>, store: OfflineStore) -> bool {
    // Lancée au démarrage puis à l'ouverture de la session : une seule à la fois.
    if REPAIRING_COVERS.swap(true, Ordering::AcqRel) {
        return false;
    }
    struct Release;
    impl Drop for Release {
        fn drop(&mut self) {
            REPAIRING_COVERS.store(false, Ordering::Release);
        }
    }
    let _release = Release;
    // Pas encore de session (démarrage, ou sans réseau) : relancée à l'ouverture de la session.
    if api.session().await.is_none() {
        return false;
    }
    // Un accès disque par titre : hors des fils du cœur, comme pour les paroles.
    let scan = store.clone();
    let Ok(entries) = tokio::task::spawn_blocking(move || covers_to_check(&scan)).await else { return false };
    if entries.is_empty() {
        return false;
    }
    // Adresses d'origine chez Deezer (celle gardée peut être une réparation fausse) : par paquets de 100.
    let ids: Vec<i64> = entries.iter().map(|e| e.info.id).collect();
    let mut originals: BTreeMap<i64, String> = BTreeMap::new();
    for chunk in ids.chunks(100) {
        match api.tracks_info(chunk).await {
            Ok(found) => originals.extend(found.into_iter().filter_map(|t| Some((t.id, t.cover_url?)))),
            // Pas de réseau, ou Deezer ne répond pas : tout reprend plus tard.
            Err(_) => {
                store.extras_lost.store(true, Ordering::Release);
                return false;
            }
        }
    }
    check_covers(&api, &store, entries, &originals).await
}

/// Titres dont la pochette est à vérifier : jamais vérifiée dans la version actuelle, ou image absente du téléphone.
fn covers_to_check(store: &OfflineStore) -> Vec<OfflineTrack> {
    let now = now_s();
    store
        .list()
        .into_iter()
        .filter(|entry| {
            let remote = entry.info.cover_url.as_deref().is_some_and(is_remote);
            let missing = entry.cover.as_ref().is_none_or(|cover| !store.root.join(cover).exists());
            // Déjà cherchée sans succès : pas avant le délai (1 jour, 7 jours, puis 30 jours).
            let due = entry.cover_retry_at <= now;
            remote && due && (entry.cover_version < COVER_VERSION || missing)
        })
        .collect()
}

/// Vérifie un lot de pochettes, 3 à la fois, et enregistre les résultats par paquets de 30.
async fn check_covers(api: &DeezerClient, store: &OfflineStore, entries: Vec<OfflineTrack>, originals: &BTreeMap<i64, String>) -> bool {
    let mut saved = false;
    let mut checks = futures_util::stream::iter(entries)
        .map(|entry| {
            let original = originals.get(&entry.info.id).cloned();
            let root = store.root.clone();
            let id = entry.info.id;
            async move {
                check_cover(api, &root, entry, original).await.map(|u| u.unwrap_or(CoverUpdate { id, cover: None, url: None, failed: true }))
            }
        })
        .buffer_unordered(3)
        .ready_chunks(30);
    while let Some(batch) = checks.next().await {
        // Réseau coupé : ces titres-là ne sont pas notés, et la suite attend le retour du réseau (voir `take_lost_extras`).
        let offline = batch.iter().any(Result::is_err);
        if offline {
            store.extras_lost.store(true, Ordering::Release);
        }
        let updates: Vec<CoverUpdate> = batch.into_iter().filter_map(Result::ok).collect();
        // Lot vide (réseau coupé dès le premier titre) : rien d'enregistré. Avant, il était compté comme enregistré, et
        // l'app relisait toutes les listes des téléchargements pour rien.
        if updates.is_empty() {
            break;
        }
        if let Ok(replaced) = store.apply_cover_updates(&updates) {
            saved = true;
            for old in replaced {
                let _ = tokio::fs::remove_file(store.root.join(old)).await;
            }
        }
        if offline {
            break;
        }
    }
    saved
}

/// md5 d'une adresse de pochette Deezer (`…/images/cover/<md5>/…`).
fn cover_md5(url: &str) -> Option<&str> {
    url.split("/images/cover/").nth(1)?.split('/').next()
}

/// Vérifie la pochette d'un titre téléchargé, en partant de son adresse d'origine chez Deezer (`original` ; à défaut,
/// celle gardée). `Ok(None)` : aucune vraie image trouvée, revérifiée plus tard ; `Err` : réseau coupé, rien à noter.
async fn check_cover(api: &DeezerClient, root: &Path, entry: OfflineTrack, original: Option<String>) -> Result<Option<CoverUpdate>, NetworkDown> {
    let id = entry.info.id;
    let Some(stored) = entry.info.cover_url.clone() else { return Ok(None) };
    let has_file = entry.cover.as_ref().is_some_and(|cover| root.join(cover).is_file());
    let base = original.unwrap_or_else(|| stored.clone());
    // La bonne pochette de ce titre : celle d'origine si elle existe en entier, sinon sa réparation (album, puis
    // sortie vers laquelle Deezer redirige ce titre).
    let expected = api.repaired_track_cover(&base, entry.info.album_id, id).await.unwrap_or(base);
    // Déjà la bonne image, gardée par une version qui refusait l'image vide : notée vérifiée, sans retélécharger.
    if has_file && entry.cover_version >= 2 && cover_md5(&expected).is_some() && cover_md5(&expected) == cover_md5(&stored) {
        return Ok(Some(CoverUpdate { id, cover: None, url: None, failed: false }));
    }
    // Image vide refusée : sans vraie image, on revérifiera plus tard.
    let Some(cover) = shared_cover(api, root, &expected, id).await? else { return Ok(None) };
    let url = (expected != stored).then_some(expected);
    Ok(Some(CoverUpdate { id, cover: Some(cover), url, failed: false }))
}

/// Télécharge la pochette d'un titre. Pochette supprimée par Deezer : remplacée titre par titre (pochette actuelle de
/// l'album, ou celle de la sortie vers laquelle Deezer redirige ce titre si l'album a été retiré) ; l'adresse de
/// `info` est mise à jour, pour l'affichage et les vérifications suivantes. `Ok(None)` : aucune vraie image trouvée ;
/// `Err` : réseau coupé.
async fn download_cover(api: &DeezerClient, root: &Path, info: &mut TrackInfo) -> Result<Option<String>, NetworkDown> {
    let Some(url) = info.cover_url.clone() else { return Ok(None) };
    if let Some(fixed) = api.repaired_track_cover(&url, info.album_id, info.id).await {
        info.cover_url = Some(fixed);
    }
    let Some(url) = info.cover_url.as_deref() else { return Ok(None) };
    shared_cover(api, root, url, info.id).await
}

/// Pochette d'un titre, partagée par tous les titres qui ont la même image chez Deezer (nommée d'après elle) : un album
/// de 20 titres ne la télécharge et ne la garde plus qu'une fois. Nom propre à cette version, pour qu'une image
/// remplacée ne soit pas confondue avec l'ancienne dans le cache des pochettes. Adresse sans image Deezer reconnaissable :
/// nommée d'après le titre, comme avant.
async fn shared_cover(api: &DeezerClient, root: &Path, url: &str, id: i64) -> Result<Option<String>, NetworkDown> {
    let md5 = cover_md5(url).filter(|md5| md5.len() == 32 && md5.chars().all(|c| c.is_ascii_hexdigit()) && !is_empty_picture(md5));
    let relative = PathBuf::from("covers").join(match md5 {
        Some(md5) => format!("{md5}-v{COVER_VERSION}.jpg"),
        None => format!("{id}-v{COVER_VERSION}.jpg"),
    });
    // Déjà là (autre titre du même album) : rien à télécharger. Seulement pour une image nommée d'après Deezer : un
    // fichier nommé d'après le titre peut être une ancienne image.
    if md5.is_some() && tokio::fs::metadata(root.join(&relative)).await.is_ok_and(|m| m.is_file() && m.len() > 0) {
        return Ok(Some(relative.to_string_lossy().into_owned()));
    }
    download_image(api, root, url, relative).await
}

/// `Ok(None)` : pas de vraie image chez Deezer (image vide, pas un JPEG, trop grande) ; `Err` : réseau coupé ou serveur
/// en panne, on ne sait pas.
async fn download_image(api: &DeezerClient, root: &Path, url: &str, relative: PathBuf) -> Result<Option<String>, NetworkDown> {
    const MAX_COVER_BYTES: u64 = 20 * 1024 * 1024;
    if !is_remote(url) {
        return Ok(None);
    }
    let large = large_cover_url(url);
    for candidate in [large.as_str(), url] {
        let Ok(response) = api.http().get(candidate).send().await else { return Err(NetworkDown) };
        if response.status().is_server_error() {
            return Err(NetworkDown);
        }
        let Ok(response) = response.error_for_status() else { continue };
        // Redirigé vers l'image vide (pochette supprimée, ou taille indisponible) : ce n'est pas la pochette. La grande
        // taille refusée, on essaie la taille d'origine.
        if is_empty_picture(response.url().as_str()) {
            continue;
        }
        if response.content_length().is_some_and(|size| size > MAX_COVER_BYTES) {
            continue;
        }
        let mut bytes = Vec::new();
        let mut stream = response.bytes_stream();
        let mut complete = true;
        while let Some(chunk) = stream.next().await {
            // Coupure en cours de route : réseau.
            let Ok(chunk) = chunk else { return Err(NetworkDown) };
            if bytes.len() as u64 + chunk.len() as u64 > MAX_COVER_BYTES {
                complete = false;
                break;
            }
            bytes.extend_from_slice(&chunk);
        }
        if !complete || bytes.len() < 3 || !bytes.starts_with(&[0xff, 0xd8, 0xff]) {
            continue;
        }
        // Nom de travail unique : deux titres du même album peuvent écrire la même pochette en même temps.
        static PART_SEQ: AtomicU64 = AtomicU64::new(0);
        let n = PART_SEQ.fetch_add(1, Ordering::Relaxed);
        let part = root.join(&relative).with_extension(format!("{n}.part"));
        if tokio::fs::write(&part, bytes).await.is_err() {
            let _ = tokio::fs::remove_file(&part).await;
            return Ok(None);
        }
        let final_path = root.join(&relative);
        // `rename` remplace d'un coup : jamais de moment sans fichier pour un titre qui l'affiche déjà.
        if tokio::fs::rename(&part, &final_path).await.is_err() {
            // Windows ne remplace pas un fichier existant : on retire l'ancien, puis on réessaie.
            let _ = tokio::fs::remove_file(&final_path).await;
            if tokio::fs::rename(&part, &final_path).await.is_err() {
                let _ = tokio::fs::remove_file(&part).await;
                return Ok(None);
            }
        }
        return Ok(Some(relative.to_string_lossy().into_owned()));
    }
    Ok(None)
}

async fn valid_audio(path: &Path, ext: &str) -> io::Result<bool> {
    let mut header = [0; 8];
    let count = tokio::fs::File::open(path).await?.read(&mut header).await?;
    Ok(match ext {
        "flac" => count >= 4 && &header[..4] == b"fLaC",
        // MP3, ou M4A (épisodes de podcast).
        _ => count >= 3 && (&header[..3] == b"ID3" || header[0] == 0xff && header[1] & 0xe0 == 0xe0 || &header[4..] == b"ftyp"),
    })
}

/// Titre téléchargé déjà dans la qualité `wanted` (« FLAC », « MP3 320 », « MP3 128 », comme `format_label`). Fiche
/// sans qualité notée (anciens téléchargements) : jugée sur son format seulement, pour ne rien retélécharger pour rien.
pub fn in_quality(entry: &OfflineTrack, wanted: &str) -> bool {
    match entry.info.quality.as_deref() {
        Some(quality) => quality == wanted,
        None => (entry.ext == "flac") == (wanted == "FLAC"),
    }
}

/// Mise à jour de la qualité vers `wanted` d'un titre téléchargé, Deezer donnant `resolved` : vrai s'il n'y a rien à
/// retélécharger. Même qualité que le fichier gardé, ou qualité supérieure demandée alors que Deezer n'a pas mieux que lui
/// (FLAC demandé mais absent : un MP3 320 n'est pas remplacé par un MP3 128). Une baisse demandée se fait toujours.
pub fn quality_kept(entry: &OfflineTrack, wanted: &str, resolved: &str) -> bool {
    if in_quality(entry, resolved) {
        return true;
    }
    let rank = |quality: &str| match quality {
        "FLAC" => 3,
        "MP3 320" => 2,
        "MP3 128" => 1,
        _ => 0,
    };
    // Sans qualité notée (anciens téléchargements) : un MP3 compte comme un MP3 320, comme dans `in_quality`.
    let stored = entry.info.quality.as_deref().map_or(if entry.ext == "flac" { 3 } else { 2 }, rank);
    rank(wanted) > stored && rank(resolved) <= stored
}

/// Adresse de l'image vide du serveur d'images de Deezer.
fn is_empty_picture(url: &str) -> bool {
    url.contains(EMPTY_PICTURE)
}

fn large_cover_url(url: &str) -> String {
    let Some(slash) = url.rfind('/') else { return url.to_owned() };
    let suffix = &url[slash + 1..];
    let Some(dash) = suffix.find('-') else { return url.to_owned() };
    let dimensions = &suffix[..dash];
    let valid = dimensions.split_once('x').is_some_and(|(width, height)| {
        !width.is_empty() && !height.is_empty() && width.chars().all(|c| c.is_ascii_digit()) && height.chars().all(|c| c.is_ascii_digit())
    });
    if valid { format!("{}/1000x1000-{}", &url[..slash], &suffix[dash + 1..]) } else { url.to_owned() }
}

fn collection_key(kind: &str, id: u64) -> String {
    format!("{kind}:{id}")
}

fn lyrics_path(root: &Path, id: i64) -> PathBuf {
    root.join("lyrics").join(format!("{id}.json"))
}

fn audio_path(root: &Path, id: i64, ext: &str) -> PathBuf {
    root.join("audio").join(format!("{id}.{ext}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Ce que `total_bytes` doit compter, relevé sur le disque : audio, pochettes et fichiers d'index.
    fn counted_on_disk(root: &Path) -> u64 {
        top_level_bytes(&root.join("audio")) + top_level_bytes(&root.join("covers")) + top_level_bytes(root)
    }

    fn root(name: &str) -> PathBuf {
        let n = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        std::env::temp_dir().join(format!("dz-offline-{name}-{}-{n}", std::process::id()))
    }

    fn info(id: i64) -> TrackInfo {
        TrackInfo {
            id,
            title: "Titre".into(),
            artist: "Artiste".into(),
            album: "Album".into(),
            duration_s: 100,
            cover_url: Some("https://example.test/cover.jpg".into()),
            track_token: Some("secret".into()),
            quality: Some("MP3 320".into()),
            added_at: None,
            release_date: None,
            fallback_id: None,
            restricted: false,
            artist_id: 1,
            album_id: 2,
            artists: vec![],
            full_artists: false,
            disk: 0,
            explicit: false,
        }
    }

    fn insert_file(store: &OfflineStore, id: i64) {
        let path = audio_path(&store.root, id, "mp3");
        std::fs::write(&path, b"audio").unwrap();
        store.insert(OfflineTrack { info: info(id), ext: "mp3".into(), bytes: 5, downloaded_at: 1, cover: None, cover_version: 0, pinned: false, cover_tries: 0, cover_retry_at: 0 }).unwrap();
    }

    fn audio_bytes(store: &OfflineStore) -> u64 {
        store.list().iter().map(|entry| entry.bytes).sum()
    }

    fn native_pending(root: &Path) -> (PendingDownload, PathBuf, Vec<u8>) {
        let source = root.join("native.encrypted");
        let mut bytes: Vec<u8> = (0..CHUNK + 17).map(|n| (n % 251) as u8).collect();
        bytes[..3].copy_from_slice(b"ID3");
        std::fs::write(&source, &bytes).unwrap();
        let mut info = info(42);
        info.cover_url = None;
        info.track_token = None;
        let pending = PendingDownload { info, url: "https://example.test/audio".into(), stream_id: 42, ext: "mp3".into(), encrypted: false, pinned: false, cuts: vec![] };
        (pending, source, bytes)
    }

    /// Simule un disque plein : toute réécriture de ces manifests échoue (supprimer des fichiers marche toujours).
    fn block_writes(root: &Path, names: &[&str]) {
        for name in names {
            std::fs::create_dir_all(root.join(format!("{name}.tmp"))).unwrap();
        }
    }

    fn unblock_writes(root: &Path, names: &[&str]) {
        for name in names {
            std::fs::remove_dir_all(root.join(format!("{name}.tmp"))).unwrap();
        }
    }

    /// Assez de titres pour que la vérification se fasse sur plusieurs fils : mêmes titres gardés qu'un par un.
    #[test]
    fn many_downloads_drop_missing_or_partial_files_and_put_back_set_aside_ones() {
        let root = root("many-missing");
        let store = OfflineStore::open(root.clone()).unwrap();
        {
            let mut entries = store.entries.write().unwrap();
            for id in 1..=600 {
                std::fs::write(audio_path(&store.root, id, "mp3"), b"audio").unwrap();
                let track = OfflineTrack { info: info(id), ext: "mp3".into(), bytes: 5, downloaded_at: 1, cover: None, cover_version: 0, pinned: true, cover_tries: 0, cover_retry_at: 0 };
                entries.insert(id, track);
            }
        }
        store.persist().unwrap();
        drop(store);
        std::fs::remove_file(audio_path(&root, 7, "mp3")).unwrap();
        std::fs::write(audio_path(&root, 300, "mp3"), b"au").unwrap(); // incomplet
        std::fs::rename(audio_path(&root, 599, "mp3"), root.join("audio").join("599.old")).unwrap();
        let store = OfflineStore::open(root.clone()).unwrap();
        let ids = store.ids();
        assert_eq!(ids.len(), 598);
        assert!(!ids.contains(&7) && !ids.contains(&300), "fichier absent ou incomplet : retiré");
        assert!(store.local(599).is_some(), "fichier mis de côté : remis en place");
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn saved_info_reads_the_stored_track_without_its_file() {
        let root = root("saved-info");
        let store = OfflineStore::open(root.clone()).unwrap();
        insert_file(&store, 42);
        assert_eq!(store.saved_info(42).map(|i| i.id), Some(42));
        assert!(store.saved_info(7).is_none(), "titre pas téléchargé : rien");
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn renamed_downloads_keep_their_file_and_survive_a_restart() {
        let root = root("rename");
        let store = OfflineStore::open(root.clone()).unwrap();
        insert_file(&store, -42);
        let names = vec![(-42, "Nouveau".to_owned(), "Moi".to_owned(), "MP3".to_owned()), (-7, "Absent".into(), String::new(), String::new())];
        assert_eq!(store.rename(&names).unwrap(), 1, "seul le titre téléchargé change");
        assert_eq!(store.rename(&names).unwrap(), 0, "déjà à jour : rien n'est réécrit");
        assert_eq!(store.rename(&[(-42, " ".into(), "X".into(), "Y".into())]).unwrap(), 0, "nom vide ignoré");
        drop(store);
        let reopened = OfflineStore::open(root.clone()).unwrap();
        let local = reopened.local(-42).expect("le fichier reste lisible");
        assert_eq!((local.info.title.as_str(), local.info.artist.as_str(), local.info.album.as_str()), ("Nouveau", "Moi", "MP3"));
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn explicit_downloads_are_marked_once_and_survive_a_restart() {
        let root = root("explicit");
        let store = OfflineStore::open(root.clone()).unwrap();
        insert_file(&store, 42);
        insert_file(&store, 43);
        assert_eq!(store.mark_explicit(&[42, 99]).unwrap(), 1, "seulement les titres téléchargés");
        assert_eq!(store.mark_explicit(&[42]).unwrap(), 0, "déjà noté : rien n'est réécrit");
        drop(store);
        let reopened = OfflineStore::open(root.clone()).unwrap();
        assert!(reopened.saved_info(42).unwrap().explicit && !reopened.saved_info(43).unwrap().explicit);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn full_disk_removal_still_frees_the_audio_and_stays_removed() {
        let root = root("full-remove");
        let store = OfflineStore::open(root.clone()).unwrap();
        insert_file(&store, 42);
        insert_file(&store, 43);
        let (mut job, _, _) = native_pending(&root);
        job.info.id = 42;
        store.save_pending(job).unwrap();
        block_writes(&root, &["downloads.json", "pending.json"]);

        assert!(store.remove(42).is_err(), "l'échec d'écriture est signalé");
        assert!(!audio_path(&root, 42, "mp3").exists(), "la place est libérée quand même");
        assert!(!store.contains(42) && store.pending(42).is_none());
        assert!(store.contains(43));

        // Relancé sans avoir pu réécrire les manifests : le titre ne revient pas.
        drop(store);
        unblock_writes(&root, &["downloads.json", "pending.json"]);
        let reopened = OfflineStore::open(root.clone()).unwrap();
        assert!(!reopened.contains(42));
        assert!(reopened.contains(43));
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn full_disk_clear_erases_everything_of_the_previous_account() {
        let root = root("full-clear");
        let store = OfflineStore::open(root.clone()).unwrap();
        insert_file(&store, 42);
        store.insert_collection(OfflineCollection::new("playlist".into(), 7, true, "P".into(), String::new(), None, vec![42])).unwrap();
        let (job, _, _) = native_pending(&root);
        store.save_pending(job).unwrap();
        let all = ["downloads.json", "pending.json", "collections.json", "listens.json"];
        block_writes(&root, &all);

        store.clear().unwrap();
        assert!(store.list().is_empty() && store.collections().is_empty() && store.pending(42).is_none());
        assert!(!audio_path(&root, 42, "mp3").exists());

        drop(store);
        unblock_writes(&root, &all);
        let reopened = OfflineStore::open(root.clone()).unwrap();
        assert!(reopened.list().is_empty());
        assert!(reopened.collections().is_empty());
        assert!(reopened.pending(42).is_none());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn failed_save_does_not_leave_a_ghost_download_in_memory() {
        let root = root("full-insert");
        let store = OfflineStore::open(root.clone()).unwrap();
        std::fs::create_dir_all(root.join(JOURNAL)).unwrap(); // journal impossible à écrire
        let entry = OfflineTrack { info: info(42), ext: "mp3".into(), bytes: 5, downloaded_at: 1, cover: None, cover_version: 0, pinned: false, cover_tries: 0, cover_retry_at: 0 };
        assert!(store.insert(entry.clone()).is_err());
        assert!(store.list().is_empty());

        let (job, _, _) = native_pending(&root);
        store.save_pending(job).unwrap();
        assert!(store.insert_if_pending(entry).is_err());
        assert!(store.list().is_empty());
        assert!(store.pending(42).is_some(), "toujours attendu, pour réessayer");
        std::fs::remove_dir_all(root.join(JOURNAL)).unwrap();
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn pending_job_of_an_already_saved_track_is_dropped_at_launch() {
        let root = root("pending-saved");
        let store = OfflineStore::open(root.clone()).unwrap();
        let (job, _, _) = native_pending(&root);
        store.save_pending(job).unwrap();
        insert_file(&store, 42); // enregistré, mais la file n'a pas pu être réécrite
        drop(store);
        let reopened = OfflineStore::open(root.clone()).unwrap();
        assert!(reopened.contains(42));
        assert!(reopened.pending(42).is_none());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn sets_corrupt_manifest_aside_without_deleting_anything() {
        let root = root("corrupt-manifest");
        let store = OfflineStore::open(root.clone()).unwrap();
        insert_file(&store, 42);
        drop(store);
        std::fs::write(root.join("downloads.json"), b"{broken").unwrap();

        // L'app démarre quand même, la liste abîmée est gardée à part, le fichier audio n'est pas effacé, et le titre est
        // retrouvé grâce au journal des ajouts.
        let store = OfflineStore::open(root.clone()).expect("une liste abîmée ne doit plus empêcher l'ouverture");
        assert!(store.contains(42));
        assert_eq!(std::fs::read(root.join("downloads.json.corrupt")).unwrap(), b"{broken");
        assert!(audio_path(&root, 42, "mp3").exists());
        drop(store);

        // Lancement suivant, journal déjà intégré et liste encore vide : avant, tout l'audio était effacé comme orphelin.
        let _ = std::fs::remove_file(root.join(JOURNAL));
        std::fs::write(root.join("downloads.json"), b"{}").unwrap();
        drop(OfflineStore::open(root.clone()).unwrap());
        assert!(audio_path(&root, 42, "mp3").exists(), "fichier audio gardé tant que la liste abîmée est là");
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn restores_complete_downloads_without_tokens() {
        let root = root("restore");
        let store = OfflineStore::open(root.clone()).unwrap();
        insert_file(&store, 42);
        drop(store);

        let restored = OfflineStore::open(root.clone()).unwrap();
        let local = restored.local(42).unwrap();
        assert_eq!(local.info.title, "Titre");
        assert_eq!(local.info.track_token, None);
        assert_eq!(std::fs::read(local.path).unwrap(), b"audio");
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn concurrent_inserts_are_all_persisted() {
        let root = root("concurrent");
        let store = OfflineStore::open(root.clone()).unwrap();
        let threads: Vec<_> = (0..8i64)
            .map(|t| {
                let store = store.clone();
                std::thread::spawn(move || {
                    for i in 0..10i64 {
                        insert_file(&store, t * 100 + i);
                    }
                })
            })
            .collect();
        for thread in threads {
            thread.join().unwrap();
        }
        drop(store);

        let restored = OfflineStore::open(root.clone()).unwrap();
        assert_eq!(restored.list().len(), 80);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn ignores_partial_and_incomplete_files() {
        let root = root("partial");
        let store = OfflineStore::open(root.clone()).unwrap();
        insert_file(&store, 42);
        std::fs::write(audio_path(&store.root, 42, "mp3"), b"x").unwrap();
        std::fs::write(store.root.join("audio/43.part"), b"partial").unwrap();
        drop(store);

        let restored = OfflineStore::open(root.clone()).unwrap();
        assert!(restored.local(42).is_none());
        assert!(!root.join("audio/43.part").exists());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn removes_audio_and_manifest_entry() {
        let root = root("remove");
        let store = OfflineStore::open(root.clone()).unwrap();
        insert_file(&store, 42);
        let path = audio_path(&store.root, 42, "mp3");
        store.remove(42).unwrap();

        assert!(!path.exists());
        assert!(store.list().is_empty());
        assert_eq!(audio_bytes(&store), 0);
        assert_eq!(store.total_bytes(), counted_on_disk(&root));
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn removes_track_from_collection_without_deleting_audio() {
        let root = root("remove-collection-track");
        let store = OfflineStore::open(root.clone()).unwrap();
        insert_file(&store, 42);
        let collection = OfflineCollection::new("playlist".into(), 10, true, "Ma playlist".into(), String::new(), None, vec![42]);
        store_collection(Arc::new(DeezerClient::new().unwrap()), store.clone(), collection).await.unwrap();

        assert!(store.remove_collection_tracks("playlist", 10, &[42]).unwrap().is_some());
        assert!(store.remove_collection_tracks("playlist", 10, &[42]).unwrap().is_none());
        assert!(store.collection("playlist", 10).unwrap().1.is_empty());
        assert!(store.local(42).is_some());
        assert!(audio_path(&store.root, 42, "mp3").exists());
        assert_eq!(store.standalone_infos().iter().map(|track| track.id).collect::<Vec<_>>(), vec![42]);
        std::fs::remove_dir_all(root).unwrap();
    }

    fn api() -> Arc<DeezerClient> {
        Arc::new(DeezerClient::new().unwrap())
    }

    /// Titre retiré du catalogue de Deezer, et titre pour lequel Deezer ne répond pas (voir `withdrawn`).
    const WITHDRAWN: i64 = 7777;
    const NO_ANSWER: i64 = 8888;

    pub(super) fn withdrawn(_: &DeezerClient, dropped: &[i64]) -> Option<BTreeSet<i64>> {
        (!dropped.contains(&NO_ANSWER)).then(|| dropped.iter().copied().filter(|id| *id == WITHDRAWN).collect())
    }

    #[tokio::test]
    async fn a_track_withdrawn_by_deezer_stays_on_the_phone() {
        let root = root("withdrawn");
        let store = OfflineStore::open(root.clone()).unwrap();
        store_collection(api(), store.clone(), playlist(10, vec![1, WITHDRAWN, 2, 3])).await.unwrap();
        for id in [1, WITHDRAWN, 2, 3] {
            insert_file(&store, id);
        }
        // Deezer n'envoie plus ni le titre retiré du catalogue, ni le 3, enlevé de la playlist : seul le 3 part.
        for _ in 0..2 {
            let (saved, removed) = store_collection_removing(api(), store.clone(), playlist(10, vec![1, 2, 4])).await.unwrap();
            assert_eq!(saved.track_ids, vec![1, WITHDRAWN, 2, 4], "gardé, à sa place");
            assert!(removed.is_empty() || removed == vec![3]);
            assert!(store.local(WITHDRAWN).is_some() && store.local(3).is_none());
        }
        insert_file(&store, 4);
        // Comparée à Deezer sans lui : c'est ce qu'il envoie.
        assert_eq!(store.complete_collection("playlist", 10, &[]).unwrap().track_ids, vec![1, 2, 4]);
        // Playlist supprimée : lui aussi.
        store.remove_collection("playlist", 10).unwrap();
        assert!(store.local(WITHDRAWN).is_none());
        std::fs::remove_dir_all(root).unwrap();
    }

    /// Titre grisé jamais téléchargé, enlevé de la playlist : il en sort. Gardé puis supprimé à la main : plus compté non plus.
    #[tokio::test]
    async fn a_withdrawn_track_without_a_file_is_not_counted() {
        let root = root("withdrawn-absent");
        let store = OfflineStore::open(root.clone()).unwrap();
        let mut list = playlist(10, vec![1, WITHDRAWN]);
        list.unavailable = vec![WITHDRAWN];
        store_collection(api(), store.clone(), list).await.unwrap();
        insert_file(&store, 1);
        let counts = || { let (_, there, total) = store.collections().remove(0); (there, total) };
        assert_eq!(counts(), (1, 1));
        let (saved, _) = store_collection_removing(api(), store.clone(), playlist(10, vec![1])).await.unwrap();
        assert_eq!((saved.track_ids, counts()), (vec![1], (1, 1)));
        assert!(store.complete_collection("playlist", 10, &[]).is_some(), "pas relue en entier");
        // Gardé pour son fichier, puis supprimé à la main.
        store_collection(api(), store.clone(), playlist(11, vec![1, WITHDRAWN])).await.unwrap();
        insert_file(&store, WITHDRAWN);
        store_collection_removing(api(), store.clone(), playlist(11, vec![1])).await.unwrap();
        store.remove(WITHDRAWN).unwrap();
        assert!(store.collections().iter().all(|(_, there, total)| (*there, *total) == (1, 1)));
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn nothing_is_removed_when_deezer_does_not_say_what_happened_to_a_track() {
        let root = root("unsure");
        let store = OfflineStore::open(root.clone()).unwrap();
        store_collection(api(), store.clone(), playlist(10, vec![NO_ANSWER, 1, 2])).await.unwrap();
        for id in [NO_ANSWER, 1, 2] {
            insert_file(&store, id);
        }
        let (saved, removed) = store_collection_removing(api(), store.clone(), playlist(10, vec![2])).await.unwrap();
        assert!(removed.is_empty());
        assert_eq!(saved.track_ids, vec![NO_ANSWER, 1, 2]);
        assert!(store.local(1).is_some() && store.local(NO_ANSWER).is_some());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn grey_or_known_missing_tracks_do_not_make_a_collection_incomplete() {
        let root = root("grey");
        let store = OfflineStore::open(root.clone()).unwrap();
        let mut list = playlist(10, vec![1, 2, 3, 4]);
        list.unavailable = vec![2, 4];
        store_collection(api(), store.clone(), list).await.unwrap();
        insert_file(&store, 1);
        insert_file(&store, 4); // grisé depuis, mais téléchargé avant
        let (_, there, total) = store.collections().remove(0);
        assert_eq!((there, total), (2, 3), "le titre grisé absent ne compte pas");
        assert!(store.complete_collection("playlist", 10, &[]).is_none(), "le 3 manque sans raison connue");
        assert!(store.complete_collection("playlist", 10, &[3]).is_some(), "le 3 a été supprimé à la main");
        // Dernière lecture complète trop ancienne : le titre grisé a pu sortir.
        store.collections.write().unwrap().get_mut("playlist:10").unwrap().read_at = now_s() - UNAVAILABLE_RECHECK_S;
        assert!(store.complete_collection("playlist", 10, &[3]).is_none());
        assert!(store.complete_collection("playlist", 10, &[2, 3]).is_some(), "aucun titre grisé à surveiller");
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn an_added_track_takes_the_same_place_as_on_deezer() {
        let root = root("add-order");
        let store = OfflineStore::open(root.clone()).unwrap();
        store_collection(api(), store.clone(), playlist(10, vec![1, 2])).await.unwrap();
        store_collection(api(), store.clone(), OfflineCollection::new("loved".into(), 5, false, String::new(), String::new(), None, vec![1, 2])).await.unwrap();
        assert!(store.add_collection_track("playlist", 10, 3).unwrap());
        assert!(store.add_collection_track("loved", 5, 3).unwrap());
        assert_eq!(store.collection("playlist", 10).unwrap().0.track_ids, vec![1, 2, 3]);
        assert_eq!(store.collection("loved", 5).unwrap().0.track_ids, vec![3, 1, 2]);
        std::fs::remove_dir_all(root).unwrap();
    }

    fn playlist(id: u64, tracks: Vec<i64>) -> OfflineCollection {
        OfflineCollection::new("playlist".into(), id, true, "Ma playlist".into(), String::new(), None, tracks)
    }

    #[tokio::test]
    async fn groups_existing_tracks_and_preserves_shared_audio() {
        let root = root("collections");
        let store = OfflineStore::open(root.clone()).unwrap();
        // Playlist enregistrée avant ses titres (comme dans l'app), puis un titre téléchargé seul.
        store_collection(api(), store.clone(), playlist(10, vec![3, 1, 2])).await.unwrap();
        for id in [1, 2, 3, 4] {
            insert_file(&store, id);
        }

        assert_eq!(store.collection("playlist", 10).unwrap().1.iter().map(|track| track.id).collect::<Vec<_>>(), vec![3, 1, 2]);
        // Même liste, même ordre, sans regarder les pochettes du téléphone (ouverture d'une page téléchargée).
        let saved = store.saved_collection("playlist", 10).unwrap();
        assert_eq!((saved.0.track_ids.clone(), saved.1.iter().map(|track| track.id).collect::<Vec<_>>()), (vec![3, 1, 2], vec![3, 1, 2]));
        assert_eq!(store.standalone_infos().iter().map(|track| track.id).collect::<Vec<_>>(), vec![4]);
        assert_eq!(store.collections()[0].1, 3);

        let second = OfflineCollection::new("loved".into(), 0, false, "Titres aimés".into(), String::new(), None, vec![1, 4]);
        store_collection(api(), store.clone(), second).await.unwrap();
        for id in [1, 2] {
            store.save_pending(PendingDownload { info: info(id), url: String::new(), stream_id: id, ext: "mp3".into(), encrypted: false, pinned: false, cuts: vec![] }).unwrap();
        }
        let removed = store.remove_collection("playlist", 10).unwrap();
        assert_eq!(removed, vec![3, 2]);
        assert!(store.pending(1).is_some());
        assert!(store.pending(2).is_none());
        assert!(store.local(1).is_some());
        assert!(store.local(2).is_none());
        assert!(store.local(3).is_none());
        assert!(store.local(4).is_some());
        assert_eq!(audio_bytes(&store), 10);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn a_track_downloaded_alone_survives_its_playlist() {
        let root = root("pinned");
        let store = OfflineStore::open(root.clone()).unwrap();
        insert_file(&store, 5); // téléchargé seul
        store_collection(api(), store.clone(), playlist(10, vec![5, 6])).await.unwrap();
        insert_file(&store, 6); // téléchargé avec la playlist
        assert_eq!(store.standalone_infos().iter().map(|t| t.id).collect::<Vec<_>>(), vec![5], "toujours dans « Titres »");

        assert_eq!(store.remove_collection("playlist", 10).unwrap(), vec![6]);
        assert!(store.local(5).is_some());
        assert!(store.local(6).is_none());
        assert_eq!(store.standalone_infos().iter().map(|t| t.id).collect::<Vec<_>>(), vec![5]);

        // Survit aussi à un redémarrage.
        drop(store);
        let store = OfflineStore::open(root.clone()).unwrap();
        store_collection(api(), store.clone(), playlist(11, vec![5])).await.unwrap();
        store.remove_collection("playlist", 11).unwrap();
        assert!(store.local(5).is_some());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn a_track_requested_alone_stays_pinned_when_its_address_is_renewed() {
        let root = root("pinned-pending");
        let store = OfflineStore::open(root.clone()).unwrap();
        let job = |pinned| PendingDownload { info: info(8), url: String::new(), stream_id: 8, ext: "mp3".into(), encrypted: false, pinned, cuts: vec![] };
        store.save_pending(job(true)).unwrap();
        store.save_pending(job(false)).unwrap();
        assert!(store.pending(8).unwrap().pinned);
        // Attendu pour une collection, puis demandé pour lui-même.
        store.remove_pending(8).unwrap();
        store.save_pending(job(false)).unwrap();
        assert!(store.pin(&[8]).unwrap() && store.pending(8).unwrap().pinned);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn unliked_or_removed_track_is_no_longer_downloaded_unless_pinned() {
        let root = root("unlike");
        let store = OfflineStore::open(root.clone()).unwrap();
        insert_file(&store, 1); // seul
        let loved = OfflineCollection::new("loved".into(), 0, false, "Titres aimés".into(), String::new(), None, vec![1, 2, 3]);
        store_collection(api(), store.clone(), loved).await.unwrap();
        store_collection(api(), store.clone(), playlist(10, vec![3])).await.unwrap();
        insert_file(&store, 2);
        insert_file(&store, 3);

        assert!(store.remove_collection_tracks("loved", 0, &[2]).unwrap().is_some());
        assert!(store.local(2).is_none(), "retiré des Titres aimés : plus téléchargé");
        assert!(!audio_path(&root, 2, "mp3").exists());
        assert_eq!(store.remove_collection_tracks("loved", 0, &[1, 3]).unwrap(), Some(vec![]));
        assert!(store.local(1).is_some(), "téléchargé seul : gardé");
        assert!(store.local(3).is_some(), "encore dans une playlist téléchargée");
        assert!(store.standalone_infos().iter().all(|t| t.id != 3));
        // Téléchargé par la playlist, puis demandé pour lui-même : gardé quand il en sort, même après un relancement.
        assert!(store.pin(&[3, 99]).unwrap() && !store.pin(&[3]).unwrap());
        let store = OfflineStore::open(root.clone()).unwrap();
        assert!(store.remove_collection_tracks("playlist", 10, &[3]).unwrap().is_some());
        assert!(store.local(3).is_some());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn sync_removes_dropped_tracks_but_not_after_a_suspiciously_short_answer() {
        let root = root("sync");
        let store = OfflineStore::open(root.clone()).unwrap();
        let all: Vec<i64> = (1..=40).collect();
        store_collection(api(), store.clone(), playlist(10, all.clone())).await.unwrap();
        for id in &all {
            insert_file(&store, *id);
        }
        // Un titre retiré chez Deezer : supprimé du téléphone, et signalé (son téléchargement en attente est annulé).
        let (_, removed) = store_collection_removing(api(), store.clone(), playlist(10, (1..=39).collect())).await.unwrap();
        assert_eq!(removed, vec![40]);
        assert!(store.local(40).is_none());
        assert!(store.local(39).is_some());
        // Réponse tronquée (page manquante) : 34 titres en moins d'un coup, rien n'est supprimé, et ils restent dans la
        // collection (pas des titres téléchargés seuls, gardés pour toujours).
        let (_, removed) = store_collection_removing(api(), store.clone(), playlist(10, (1..=5).collect())).await.unwrap();
        assert!(removed.is_empty());
        assert!((1..=39).all(|id| store.local(id).is_some()));
        assert_eq!(store.collection("playlist", 10).unwrap().0.track_ids.len(), 39);
        assert!((1..=39).all(|id| store.in_collection(id)));
        // La même liste courte à la synchro suivante : c'est un vrai retrait, appliqué cette fois.
        let (_, removed) = store_collection_removing(api(), store.clone(), playlist(10, (1..=5).collect())).await.unwrap();
        assert_eq!(removed.len(), 34);
        assert!(store.local(6).is_none() && store.local(5).is_some());
        assert_eq!(store.collection("playlist", 10).unwrap().0.track_ids.len(), 5);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn tracks_outside_any_collection_are_pinned_at_launch() {
        let root = root("pinned-migration");
        let store = OfflineStore::open(root.clone()).unwrap();
        store_collection(api(), store.clone(), playlist(10, vec![9])).await.unwrap();
        insert_file(&store, 9);
        drop(store);
        // Ancienne version : la collection a disparu sans supprimer le titre (orphelin), il est visible dans « Titres ».
        std::fs::remove_file(root.join("collections.json")).unwrap();
        let store = OfflineStore::open(root.clone()).unwrap();
        store_collection(api(), store.clone(), playlist(11, vec![9])).await.unwrap();
        store.remove_collection("playlist", 11).unwrap();
        assert!(store.local(9).is_some());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn upgrades_deezer_cover_resolution() {
        let url = "https://cdn-images.dzcdn.net/images/cover/abc/250x250-000000-80-0-0.jpg";
        assert_eq!(large_cover_url(url), "https://cdn-images.dzcdn.net/images/cover/abc/1000x1000-000000-80-0-0.jpg");
        assert_eq!(large_cover_url("https://example.test/image.jpg"), "https://example.test/image.jpg");
    }

    // --- Pochettes : un petit serveur d'images qui se comporte comme celui de Deezer.

    const GOOD_JPEG: &[u8] = &[0xff, 0xd8, 0xff, 0xe0, b'g', b'o', b'o', b'd'];
    const SMALL_JPEG: &[u8] = &[0xff, 0xd8, 0xff, 0xe0, b's', b'm', b'a', b'l', b'l'];
    const WHITE_JPEG: &[u8] = &[0xff, 0xd8, 0xff, 0xe0, b'w', b'h', b'i', b't', b'e'];
    const OTHER_JPEG: &[u8] = &[0xff, 0xd8, 0xff, 0xe0, b'o', b't', b'h', b'e', b'r'];

    /// `good` : pochette normale ; `gone` : supprimée (redirige vers l'image vide) ; `nolarge` : la taille 1000x1000
    /// n'existe pas (redirige vers l'image vide) mais la taille d'origine oui.
    fn image_server() -> String {
        use std::io::{BufRead, BufReader, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        std::thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut line = String::new();
                if reader.read_line(&mut line).is_err() {
                    continue;
                }
                // En-têtes ignorés.
                let mut header = String::new();
                while reader.read_line(&mut header).is_ok_and(|n| n > 2) {
                    header.clear();
                }
                let mut parts = line.split_whitespace();
                let method = parts.next().unwrap_or("").to_owned();
                let path = parts.next().unwrap_or("").to_owned();
                let empty = format!("/images/cover/{EMPTY_PICTURE}/1000x1000-000000-80-0-0.jpg");
                let (status, location, body): (&str, Option<String>, &[u8]) = if path.contains(EMPTY_PICTURE) {
                    ("200 OK", None, WHITE_JPEG)
                } else if path.contains("/gone/") || (path.contains("/nolarge/") && path.contains("1000x1000")) {
                    ("302 Found", Some(empty), &[])
                } else if path.contains("/nolarge/") {
                    ("200 OK", None, SMALL_JPEG)
                } else if path.contains("/good/") {
                    ("200 OK", None, GOOD_JPEG)
                } else if path.contains("/other/") {
                    ("200 OK", None, OTHER_JPEG)
                } else {
                    ("404 Not Found", None, &[])
                };
                let mut out = stream;
                let mut head = format!("HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n", body.len());
                if let Some(location) = location {
                    head.push_str(&format!("Location: {location}\r\n"));
                }
                head.push_str("\r\n");
                let _ = out.write_all(head.as_bytes());
                if method != "HEAD" {
                    let _ = out.write_all(body);
                }
            }
        });
        base
    }

    fn cover_url(base: &str, md5: &str) -> String {
        format!("{base}/images/cover/{md5}/250x250-000000-80-0-0.jpg")
    }

    fn track_with_cover(id: i64, url: String) -> TrackInfo {
        let mut t = info(id);
        t.cover_url = Some(url);
        t.album_id = 0; // pas de recherche de la pochette de l'album dans ces tests (API publique de Deezer)
        t
    }

    #[tokio::test]
    async fn new_downloads_never_keep_the_white_image() {
        let base = image_server();
        let root = root("cover-download");
        std::fs::create_dir_all(root.join("covers")).unwrap();
        let api = DeezerClient::new().unwrap();

        // Pochette normale : la grande taille est gardée.
        let mut t = track_with_cover(1, cover_url(&base, "good"));
        let cover = download_cover(&api, &root, &mut t).await.unwrap().unwrap();
        assert_eq!(cover, "covers/1-v3.jpg");
        assert_eq!(std::fs::read(root.join(&cover)).unwrap(), GOOD_JPEG);

        // Grande taille indisponible : la taille d'origine est gardée (avant : l'image blanche).
        let mut t = track_with_cover(2, cover_url(&base, "nolarge"));
        let cover = download_cover(&api, &root, &mut t).await.unwrap().unwrap();
        assert_eq!(std::fs::read(root.join(&cover)).unwrap(), SMALL_JPEG);

        // Pochette supprimée, rien de mieux trouvé : aucune image gardée (avant : l'image blanche).
        let mut t = track_with_cover(3, cover_url(&base, "gone"));
        assert_eq!(download_cover(&api, &root, &mut t).await, Ok(None));
        assert!(!root.join("covers/3-v3.jpg").exists());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn an_unreachable_image_server_is_not_a_missing_cover() {
        let root = root("cover-offline");
        let api = DeezerClient::new().unwrap();
        // Serveur injoignable (réseau coupé) : « on ne sait pas », pas « pas d'image ».
        let mut t = track_with_cover(4, "http://127.0.0.1:9/images/cover/x/500x500-000000-80-0-0.jpg".into());
        assert_eq!(download_cover(&api, &root, &mut t).await, Err(NetworkDown));
    }

    fn downloaded(store: &OfflineStore, id: i64, url: String, image: &[u8], version: u8) {
        std::fs::write(audio_path(&store.root, id, "mp3"), b"audio").unwrap();
        let cover = format!("covers/{id}-v{version}.jpg");
        std::fs::write(store.root.join(&cover), image).unwrap();
        store
            .insert(OfflineTrack { info: track_with_cover(id, url), ext: "mp3".into(), bytes: 5, downloaded_at: 1, cover: Some(cover), cover_version: version, pinned: false, cover_tries: 0, cover_retry_at: 0 })
            .unwrap();
    }

    #[tokio::test]
    async fn already_downloaded_covers_are_rechecked_from_the_original_address() {
        let base = image_server();
        let root = root("cover-repair");
        let store = OfflineStore::open(root.clone()).unwrap();
        // 1 : vérifiée par la version précédente, et bonne : seulement notée vérifiée.
        downloaded(&store, 1, cover_url(&base, "good"), GOOD_JPEG, 2);
        // 2 : image blanche gardée à la place de la grande taille, jamais vérifiée.
        downloaded(&store, 2, cover_url(&base, "nolarge"), WHITE_JPEG, 1);
        // 3 : pochette supprimée, rien de mieux trouvé.
        downloaded(&store, 3, cover_url(&base, "gone"), WHITE_JPEG, 1);
        // 4 : « réparée » par la version précédente avec la pochette d'un autre titre (Chanel / Jr Vini) : l'adresse
        //     gardée est une vraie image, mais pas la sienne. Son adresse d'origine chez Deezer donne la bonne.
        downloaded(&store, 4, cover_url(&base, "good"), GOOD_JPEG, 2);
        let originals: BTreeMap<i64, String> = [
            (1, cover_url(&base, "good")),
            (2, cover_url(&base, "nolarge")),
            (3, cover_url(&base, "gone")),
            (4, cover_url(&base, "other")),
        ]
        .into_iter()
        .collect();

        let api = DeezerClient::new().unwrap();
        check_covers(&api, &store, covers_to_check(&store), &originals).await;
        let entry = |id: i64| store.entries.read().unwrap().get(&id).cloned().unwrap();

        assert_eq!(entry(1).cover.as_deref(), Some("covers/1-v2.jpg"), "bonne : pas retéléchargée");
        assert_eq!(entry(1).cover_version, COVER_VERSION);

        assert_eq!(entry(2).cover.as_deref(), Some("covers/2-v3.jpg"));
        assert_eq!(std::fs::read(root.join("covers/2-v3.jpg")).unwrap(), SMALL_JPEG, "la vraie image, plus la blanche");
        assert!(!root.join("covers/2-v1.jpg").exists(), "l'image blanche est supprimée");

        assert!(entry(3).cover_version < COVER_VERSION, "rien trouvé : revérifiée plus tard");

        assert_eq!(std::fs::read(root.join(entry(4).cover.unwrap())).unwrap(), OTHER_JPEG, "sa propre pochette");
        assert_eq!(entry(4).info.cover_url, Some(cover_url(&base, "other")));
        assert!(!root.join("covers/4-v2.jpg").exists());

        // Lancement suivant : le titre 3 n'est pas redemandé tout de suite (un jour d'attente, puis 7, puis 30)…
        assert_eq!(entry(3).cover_tries, 1);
        assert!(covers_to_check(&store).is_empty());
        // … puis, le délai passé, c'est le seul à revérifier.
        store.entries.write().unwrap().get_mut(&3).unwrap().cover_retry_at = 1;
        assert_eq!(covers_to_check(&store).iter().map(|e| e.info.id).collect::<Vec<_>>(), vec![3]);
        check_covers(&api, &store, covers_to_check(&store), &originals).await;
        assert_eq!(entry(3).cover_tries, 2);
        assert!(entry(3).cover_retry_at >= now_s() + 6 * 24 * 3600);
        std::fs::remove_dir_all(root).unwrap();
    }

    /// Serveur d'images qui compte les téléchargements (GET).
    fn counting_image_server() -> (String, Arc<AtomicU64>) {
        use std::io::{BufRead, BufReader, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let gets = Arc::new(AtomicU64::new(0));
        let counter = gets.clone();
        std::thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut line = String::new();
                if reader.read_line(&mut line).is_err() {
                    continue;
                }
                let mut header = String::new();
                while reader.read_line(&mut header).is_ok_and(|n| n > 2) {
                    header.clear();
                }
                let get = line.starts_with("GET");
                if get {
                    counter.fetch_add(1, Ordering::SeqCst);
                }
                let mut out = stream;
                let _ = out.write_all(format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", GOOD_JPEG.len()).as_bytes());
                if get {
                    let _ = out.write_all(GOOD_JPEG);
                }
            }
        });
        (base, gets)
    }

    #[tokio::test]
    async fn tracks_of_one_album_share_a_single_cover_file() {
        let (base, gets) = counting_image_server();
        let root = root("shared-cover");
        let store = OfflineStore::open(root.clone()).unwrap();
        let api = DeezerClient::new().unwrap();
        let md5 = "0123456789abcdef0123456789abcdef";
        let url = cover_url(&base, md5);
        let mut covers = Vec::new();
        for id in [1, 2, 3] {
            let mut t = track_with_cover(id, url.clone());
            let cover = download_cover(&api, &root, &mut t).await.unwrap().unwrap();
            std::fs::write(audio_path(&root, id, "mp3"), b"audio").unwrap();
            store.insert(OfflineTrack { info: t, ext: "mp3".into(), bytes: 5, downloaded_at: 1, cover: Some(cover.clone()), cover_version: COVER_VERSION, pinned: false, cover_tries: 0, cover_retry_at: 0 }).unwrap();
            covers.push(cover);
        }
        assert!(covers.iter().all(|c| *c == format!("covers/{md5}-v3.jpg")), "{covers:?}");
        assert_eq!(gets.load(Ordering::SeqCst), 1, "téléchargée une seule fois");
        // Supprimée seulement avec le dernier titre qui l'utilise.
        store.remove(1).unwrap();
        store.remove(2).unwrap();
        assert!(root.join(&covers[0]).exists());
        assert!(store.local(3).unwrap().info.cover_url.unwrap().ends_with(".jpg"));
        store.remove(3).unwrap();
        assert!(!root.join(&covers[0]).exists());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn downloads_are_journaled_then_folded_into_the_manifest() {
        let root = root("journal");
        let store = OfflineStore::open(root.clone()).unwrap();
        for id in [1, 2, 3] {
            insert_file(&store, id);
        }
        // Une ligne par titre, sans réécrire tout le manifest.
        let journal = std::fs::read_to_string(root.join(JOURNAL)).unwrap();
        assert_eq!(journal.lines().filter(|l| !l.is_empty()).count(), 3);
        assert!(!root.join("downloads.json").exists());
        // Coupure pendant l'écriture d'une ligne : elle est ignorée, les autres restent.
        std::io::Write::write_all(&mut std::fs::OpenOptions::new().append(true).open(root.join(JOURNAL)).unwrap(), b"{\"info\":{\"id\":4").unwrap();
        drop(store);

        let store = OfflineStore::open(root.clone()).unwrap();
        assert_eq!(store.list().len(), 3);
        assert!(!root.join("downloads.json").exists(), "journal court : rien de réécrit au lancement");
        // Le titre suivant s'ajoute au même journal, sans se coller à la ligne coupée.
        insert_file(&store, 4);
        drop(store);
        let store = OfflineStore::open(root.clone()).unwrap();
        assert_eq!(store.ids(), vec![1, 2, 3, 4]);
        // Fichier manquant : l'index est réécrit, et le journal y est fondu.
        std::fs::remove_file(audio_path(&root, 4, "mp3")).unwrap();
        drop(store);
        let store = OfflineStore::open(root.clone()).unwrap();
        assert_eq!(store.ids(), vec![1, 2, 3]);
        assert!(!root.join(JOURNAL).exists() && root.join("downloads.json").exists());

        // Au-delà de `JOURNAL_MAX` lignes, réécriture complète et journal vidé.
        for id in 10..10 + JOURNAL_MAX as i64 + 1 {
            insert_file(&store, id);
        }
        assert!(std::fs::read_to_string(root.join(JOURNAL)).map_or(0, |j| j.lines().filter(|l| !l.is_empty()).count()) <= 1);
        drop(store);
        assert_eq!(OfflineStore::open(root.clone()).unwrap().list().len(), 3 + JOURNAL_MAX + 1);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn loved_tracks_of_each_profile_are_kept_apart() {
        let root = root("loved-profiles");
        let store = OfflineStore::open(root.clone()).unwrap();
        let loved = |owner: u64, tracks: Vec<i64>| OfflineCollection::new("loved".into(), owner, false, "Titres aimés".into(), String::new(), None, tracks);
        // Version précédente : une seule collection, identifiant 0. Attribuée au premier profil vu.
        store_collection(api(), store.clone(), loved(0, vec![1, 2])).await.unwrap();
        assert!(store.rekey_collection("loved", 0, 100).unwrap());
        assert!(!store.rekey_collection("loved", 0, 200).unwrap(), "déjà attribuée");
        assert_eq!(store.collection("loved", 100).unwrap().0.track_ids, vec![1, 2]);
        // Le profil 200 télécharge les siens : ceux de 100 ne bougent pas.
        store_collection(api(), store.clone(), loved(200, vec![3])).await.unwrap();
        assert_eq!(store.collection("loved", 100).unwrap().0.track_ids, vec![1, 2]);
        assert_eq!(store.collection("loved", 200).unwrap().0.track_ids, vec![3]);
        assert!(store.latest_collection_id("loved").is_some());
        drop(store);
        let store = OfflineStore::open(root.clone()).unwrap();
        assert!(store.collection("loved", 100).is_some() && store.collection("loved", 200).is_some());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn unreadable_pending_file_does_not_block_the_app() {
        let root = root("pending-corrupt");
        let store = OfflineStore::open(root.clone()).unwrap();
        insert_file(&store, 1);
        drop(store);
        std::fs::write(root.join("pending.json"), b"{abim").unwrap();
        let store = OfflineStore::open(root.clone()).expect("l'app démarre");
        assert!(store.contains(1));
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn covers_wait_for_the_session_before_being_checked() {
        let root = root("cover-no-session");
        let store = OfflineStore::open(root.clone()).unwrap();
        downloaded(&store, 1, "https://cdn-images.dzcdn.net/images/cover/abc/250x250-000000-80-0-0.jpg".into(), WHITE_JPEG, 1);
        // Démarrage : pas encore de session (lancement sans réseau) : rien n'est fait ni marqué vérifié.
        repair_covers(Arc::new(DeezerClient::new().unwrap()), store.clone()).await;
        let entry = store.entries.read().unwrap().get(&1).cloned().unwrap();
        assert_eq!(entry.cover_version, 1);
        assert_eq!(entry.cover.as_deref(), Some("covers/1-v1.jpg"));
        // Et la vérification suivante peut démarrer (pas de verrou resté pris).
        assert!(!REPAIRING_COVERS.load(Ordering::Acquire));
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn nothing_is_marked_checked_without_network() {
        let root = root("cover-offline");
        let store = OfflineStore::open(root.clone()).unwrap();
        // Adresse injoignable (port fermé) : comme sans réseau.
        let unreachable = "http://127.0.0.1:9/images/cover/x/250x250-000000-80-0-0.jpg".to_string();
        downloaded(&store, 1, unreachable.clone(), WHITE_JPEG, 1);
        let originals: BTreeMap<i64, String> = [(1, unreachable)].into_iter().collect();
        check_covers(&DeezerClient::new().unwrap(), &store, covers_to_check(&store), &originals).await;
        let entry = store.entries.read().unwrap().get(&1).cloned().unwrap();
        assert_eq!(entry.cover_version, 1, "revérifiée plus tard, avec du réseau");
        assert_eq!(entry.cover.as_deref(), Some("covers/1-v1.jpg"));
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn removes_orphans_and_counts_all_stored_files() {
        let root = root("orphans");
        let store = OfflineStore::open(root.clone()).unwrap();
        insert_file(&store, 42);
        let cover = "covers/42-v1.jpg";
        std::fs::write(root.join(cover), [0xff, 0xd8, 0xff, 0xd9]).unwrap();
        store.update_cover(42, cover.into()).unwrap();
        std::fs::write(root.join("audio/43.mp3"), b"orphan").unwrap();
        std::fs::write(root.join("covers/orphan.jpg"), b"orphan").unwrap();
        std::fs::create_dir_all(root.join("Incoming")).unwrap();
        std::fs::write(root.join("Incoming/44.download"), b"incoming").unwrap();
        std::fs::write(root.join("native-jobs.json"), b"[]").unwrap();
        drop(store);

        let restored = OfflineStore::open(root.clone()).unwrap();
        assert!(!root.join("audio/43.mp3").exists());
        assert!(!root.join("covers/orphan.jpg").exists());
        assert!(root.join(cover).exists());
        assert!(root.join("Incoming/44.download").exists());
        assert_eq!(restored.total_bytes(), counted_on_disk(&root));
        std::fs::remove_dir_all(root).unwrap();
    }

    /// « Télécharger » n'attend pas la pochette ; elle arrive ensuite, sauf si la collection a été supprimée entre-temps.
    #[tokio::test]
    async fn a_collection_does_not_wait_for_its_cover() {
        let root = root("collection-cover-later");
        let store = OfflineStore::open(root.clone()).unwrap();
        // Serveur d'images qui accepte sans jamais répondre.
        let silent = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let slow = format!("http://{}/x.jpg", silent.local_addr().unwrap());
        let with = |id, url: String| OfflineCollection::new("playlist".into(), id, true, "P".into(), String::new(), Some(url), vec![]);
        let saved = tokio::time::timeout(std::time::Duration::from_secs(3), store_collection(api(), store.clone(), with(10, slow))).await;
        assert!(saved.is_ok());

        let calls = Arc::new(AtomicU64::new(0));
        let seen = calls.clone();
        store.on_cover_saved(move || { seen.fetch_add(1, Ordering::SeqCst); });
        let url = cover_url(&image_server(), "good");
        store_collection(api(), store.clone(), with(11, url.clone())).await.unwrap();
        let cover = || store.collections.read().unwrap().get("playlist:11").and_then(|c| c.cover.clone());
        for _ in 0..100 {
            if cover().is_some() { break }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert!(root.join(cover().unwrap()).is_file());
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        assert_eq!(calls.load(Ordering::SeqCst), 1, "l'app est prévenue");
        assert!(!store.update_collection_cover("playlist", 11, "http://autre", "x.jpg".into()).unwrap());
        assert!(!store.update_collection_cover("playlist", 12, &url, "x.jpg".into()).unwrap());
        let _ = std::fs::remove_dir_all(root);
    }

    #[tokio::test]
    async fn preserves_collection_cover_when_refresh_fails() {
        let root = root("collection-cover");
        let store = OfflineStore::open(root.clone()).unwrap();
        let original_url = "https://example.test/original.jpg".to_string();
        let original = OfflineCollection::new("playlist".into(), 10, true, "Ma playlist".into(), String::new(), Some(original_url.clone()), vec![]);
        store.insert_collection(original).unwrap();
        let relative = "covers/collection-playlist-10-v1.jpg";
        std::fs::write(root.join(relative), [0xff, 0xd8, 0xff, 0xd9]).unwrap();
        assert!(store.update_collection_cover("playlist", 10, &original_url, relative.into()).unwrap());
        let api = Arc::new(DeezerClient::new().unwrap());

        let unchanged = OfflineCollection::new("playlist".into(), 10, true, "Ma playlist".into(), String::new(), Some(original_url), vec![]);
        let saved = store_collection(api.clone(), store.clone(), unchanged).await.unwrap();
        assert_eq!(saved.cover_url.as_deref(), root.join(relative).to_str());

        let changed = OfflineCollection::new("playlist".into(), 10, true, "Ma playlist".into(), String::new(), Some("http://127.0.0.1:9/unavailable.jpg".into()), vec![]);
        let saved = store_collection(api.clone(), store.clone(), changed).await.unwrap();
        assert_eq!(saved.cover_url.as_deref(), root.join(relative).to_str());
        assert!(store.complete_collection("playlist", 10, &[]).is_none(), "nouvelle pochette pas reçue : à redemander");

        // Même adresse à la synchro suivante, image disponible : redemandée. Avant, l'ancienne restait pour toujours.
        let url = cover_url(&image_server(), "good");
        let again = || OfflineCollection::new("playlist".into(), 10, true, "Ma playlist".into(), String::new(), Some(url.clone()), vec![]);
        let mut late = again();
        late.cover = Some(relative.into());
        store.insert_collection(late).unwrap();
        store_collection(api, store.clone(), again()).await.unwrap();
        for _ in 0..100 {
            if store.complete_collection("playlist", 10, &[]).is_some() { break }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert!(store.complete_collection("playlist", 10, &[]).is_some());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn offline_copy_keeps_collection_cover_and_remote_url() {
        let root = root("collection-offline-copy");
        let store = OfflineStore::open(root.clone()).unwrap();
        let original_url = "https://example.test/original.jpg".to_string();
        let original = OfflineCollection::new("playlist".into(), 10, true, "Ma playlist".into(), String::new(), Some(original_url.clone()), vec![]);
        store.insert_collection(original).unwrap();
        let relative = "covers/collection-playlist-10-v1.jpg";
        std::fs::write(root.join(relative), [0xff, 0xd8, 0xff, 0xd9]).unwrap();
        assert!(store.update_collection_cover("playlist", 10, &original_url, relative.into()).unwrap());

        // Fiche venue de la copie hors ligne : adresse de pochette locale.
        let local = root.join(relative).to_string_lossy().into_owned();
        let copy = OfflineCollection::new("playlist".into(), 10, true, "Ma playlist".into(), String::new(), Some(local.clone()), vec![]);
        let saved = store_collection(Arc::new(DeezerClient::new().unwrap()), store.clone(), copy).await.unwrap();
        assert_eq!(saved.cover_url.as_deref(), Some(local.as_str()));
        let stored = store.collections.read().unwrap().get("playlist:10").unwrap().cover_url.clone();
        assert_eq!(stored, Some(original_url));
        assert!(root.join(relative).exists());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn a_file_set_aside_by_an_interrupted_update_is_put_back() {
        let root = root("quality-crash");
        let store = OfflineStore::open(root.clone()).unwrap();
        insert_file(&store, 42);
        drop(store);
        // Arrêt net juste après la mise de côté (même format) : le titre n'a plus que `42.old`.
        std::fs::rename(audio_path(&root, 42, "mp3"), root.join("audio/42.old")).unwrap();
        let store = OfflineStore::open(root.clone()).unwrap();
        assert!(store.local(42).is_some(), "toujours téléchargé");
        assert!(!root.join("audio/42.old").exists());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn a_quality_update_only_downloads_a_different_quality() {
        let stored = |quality: Option<&str>, ext: &str| {
            let mut info = info(1);
            info.quality = quality.map(str::to_owned);
            OfflineTrack { info, ext: ext.into(), bytes: 5, downloaded_at: 1, cover: None, cover_version: 0, pinned: false, cover_tries: 0, cover_retry_at: 0 }
        };
        let mp3 = stored(Some("MP3 320"), "mp3");
        assert!(quality_kept(&mp3, "FLAC", "MP3 320"), "pas de FLAC chez Deezer : rien à retélécharger");
        assert!(quality_kept(&mp3, "FLAC", "MP3 128"), "jamais moins bien lors d'une montée");
        assert!(!quality_kept(&mp3, "FLAC", "FLAC"));
        assert!(!quality_kept(&mp3, "MP3 128", "MP3 128"), "baisse demandée");
        let flac = stored(Some("FLAC"), "flac");
        assert!(!quality_kept(&flac, "MP3 320", "MP3 320"), "un FLAC peut passer en MP3");
        assert!(!quality_kept(&flac, "MP3 320", "MP3 128"), "baisse : faite même si Deezer n'a que plus bas");
        assert!(quality_kept(&flac, "FLAC", "FLAC"));
        let low = stored(Some("MP3 128"), "mp3");
        assert!(!quality_kept(&low, "FLAC", "MP3 320"), "mieux qu'avant, même sans FLAC");
        assert!(quality_kept(&stored(None, "mp3"), "FLAC", "MP3 320"), "ancien MP3 sans qualité notée");
    }

    #[tokio::test]
    async fn a_quality_update_replaces_the_file_only_once_saved() {
        let root = root("quality-update");
        let store = OfflineStore::open(root.clone()).unwrap();
        let api = Arc::new(DeezerClient::new().unwrap());
        // Titre 42 déjà téléchargé en FLAC, avec sa pochette.
        std::fs::write(audio_path(&root, 42, "flac"), b"fLaCold").unwrap();
        store.insert(OfflineTrack { info: info(42), ext: "flac".into(), bytes: 7, downloaded_at: 1, cover: Some("covers/x.jpg".into()), cover_version: COVER_VERSION, pinned: true, cover_tries: 0, cover_retry_at: 0 }).unwrap();

        // Mise à jour annulée (plus attendue) : le titre garde son fichier.
        let (pending, source, _) = native_pending(&root);
        let result = import_download(api.clone(), store.clone(), pending, source).await;
        assert!(matches!(result, Err(DownloadError::Cancelled)));
        assert!(store.local(42).is_some_and(|t| t.ext == "flac"), "toujours écoutable");
        assert!(!audio_path(&root, 42, "mp3").exists());

        // Passage en MP3 : le nouveau fichier remplace l'ancien, la pochette est gardée.
        let (pending, source, bytes) = native_pending(&root);
        store.save_pending(pending.clone()).unwrap();
        let entry = import_download(api.clone(), store.clone(), pending, source).await.unwrap();
        assert_eq!((entry.ext.as_str(), entry.cover.as_deref()), ("mp3", Some("covers/x.jpg")));
        assert_eq!(entry.downloaded_at, 1, "sa date reste");
        assert!(!audio_path(&root, 42, "flac").exists(), "ancienne qualité retirée");
        assert!(store.local(42).is_some_and(|t| t.ext == "mp3"));

        // Même format, mise à jour annulée : le fichier mis de côté est remis en place.
        let (pending, source, _) = native_pending(&root);
        let mut other = bytes.clone();
        other[10] ^= 0xff;
        std::fs::write(&source, &other).unwrap();
        assert!(import_download(api, store.clone(), pending, source).await.is_err());
        assert_eq!(std::fs::read(audio_path(&root, 42, "mp3")).unwrap(), bytes);
        assert!(!root.join("audio/42.old").exists());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn rejects_invalid_native_audio() {
        let root = root("invalid-native");
        let store = OfflineStore::open(root.clone()).unwrap();
        let source = root.join("native.encrypted");
        std::fs::write(&source, vec![b'x'; CHUNK + 17]).unwrap();
        let mut info = info(42);
        info.cover_url = None;
        info.track_token = None;
        let pending = PendingDownload { info, url: "https://example.test/audio".into(), stream_id: 42, ext: "mp3".into(), encrypted: false, pinned: false, cuts: vec![] };
        store.save_pending(pending.clone()).unwrap();

        let result = import_download(Arc::new(DeezerClient::new().unwrap()), store.clone(), pending, source).await;
        assert!(matches!(result, Err(DownloadError::InvalidAudio)));
        assert!(store.local(42).is_none());
        assert!(store.pending(42).is_some());
        assert!(!audio_path(&root, 42, "mp3").exists());
        std::fs::remove_dir_all(root).unwrap();
    }

    /// Faux déchiffreur qui dépend du numéro de bloc : un compteur de blocs faux se verrait.
    struct XorIndex;
    impl ChunkDecryptor for XorIndex {
        fn decrypt_chunk(&self, index: u64, chunk: &mut [u8]) {
            chunk.iter_mut().for_each(|b| *b ^= 0xFF ^ index as u8);
        }
    }

    /// Avant, les imports n'étaient testés que non chiffrés : le numéro de bloc (sur plusieurs lectures du fichier) et le
    /// dernier bloc partiel de `decrypt_file` n'étaient jamais vérifiés.
    #[test]
    fn decrypt_file_numbers_blocks_across_reads_and_keeps_the_partial_tail() {
        let root = root("decrypt-file");
        std::fs::create_dir_all(&root).unwrap();
        let (source, part) = (root.join("native.encrypted"), root.join("native.part"));
        // Plus de 64 blocs : le fichier est lu en plusieurs fois.
        let bytes: Vec<u8> = (0..CHUNK * 130 + 17).map(|n| (n % 251) as u8).collect();
        std::fs::write(&source, &bytes).unwrap();

        let written = decrypt_file(&source, &part, &XorIndex, vec![]).unwrap();
        assert_eq!(written, bytes.len() as u64);
        let out = std::fs::read(&part).unwrap();
        let full = bytes.len() / CHUNK * CHUNK;
        assert!(out[..full].iter().zip(&bytes).enumerate().all(|(i, (a, b))| *a == b ^ 0xFF ^ (i / CHUNK) as u8));
        assert_eq!(&out[full..], &bytes[full..], "dernier bloc partiel laissé tel quel");
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn imports_native_download_and_clears_pending_entry() {
        let root = root("native");
        let store = OfflineStore::open(root.clone()).unwrap();
        let (pending, source, bytes) = native_pending(&root);
        store.save_pending(pending.clone()).unwrap();

        import_download(Arc::new(DeezerClient::new().unwrap()), store.clone(), pending, source).await.unwrap();
        assert_eq!(std::fs::read(store.local(42).unwrap().path).unwrap(), bytes);
        assert!(store.pending(42).is_none());
        std::fs::remove_dir_all(root).unwrap();
    }

    /// Épisode de podcast téléchargé : ses pubs ne sont pas dans le fichier gardé, et aucune parole ne lui est demandée.
    #[tokio::test]
    async fn an_episode_is_saved_without_its_ads() {
        let root = root("episode");
        let store = OfflineStore::open(root.clone()).unwrap();
        let (mut pending, source, bytes) = native_pending(&root);
        let id = dz_api::EPISODE_BASE + 42;
        pending.info.id = id;
        pending.cuts = vec![(10, 12), (14, 20)];
        store.save_pending(pending.clone()).unwrap();

        let entry = import_download(Arc::new(DeezerClient::new().unwrap()), store.clone(), pending, source).await.unwrap();
        let kept = [&bytes[..10], &bytes[12..14], &bytes[20..]].concat();
        assert_eq!(std::fs::read(store.local(id).unwrap().path).unwrap(), kept);
        assert_eq!(entry.bytes, kept.len() as u64);
        assert!(!store.lyrics_due(id) && store.lyrics_due(42));
        std::fs::remove_dir_all(root).unwrap();
    }

    fn listen(track_id: i64, started_at: u64) -> PendingListen {
        PendingListen { track_id, format: "FLAC".into(), started_at, listened_s: 120, user_id: 7, context: None }
    }

    #[test]
    fn pending_listens_survive_restart_and_are_removed_once_sent() {
        let root = root("listens");
        let store = OfflineStore::open(root.clone()).unwrap();
        store.queue_listen(listen(1, 100), 0).unwrap();
        store.queue_listen(listen(2, 200), 0).unwrap();
        drop(store);

        let restored = OfflineStore::open(root.clone()).unwrap();
        assert_eq!(restored.pending_listens(), vec![listen(1, 100), listen(2, 200)]);
        restored.remove_listen(&listen(1, 100)).unwrap();
        assert_eq!(restored.pending_listens(), vec![listen(2, 200)]);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn last_listener_survives_restart_and_is_forgotten_at_logout() {
        let root = root("listens-user");
        let store = OfflineStore::open(root.clone()).unwrap();
        assert_eq!(store.last_user(), 0);
        store.set_last_user(42, store.generation()).unwrap();
        drop(store);
        let store = OfflineStore::open(root.clone()).unwrap();
        assert_eq!(store.last_user(), 42, "app relancée sans réseau : écoutes rendues au dernier compte ouvert");
        let before = store.generation();
        store.clear().unwrap();
        assert_eq!(store.last_user(), 0, "déconnexion : plus aucun compte retenu");
        store.set_last_user(42, before).unwrap();
        assert_eq!(store.last_user(), 0, "compte d'avant la déconnexion jamais réécrit");
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn open_listen_counts_after_the_app_was_closed() {
        let root = root("open-listen");
        let store = OfflineStore::open(root.clone()).unwrap();
        // Mise de côté à une pause, puis app fermée sans que le titre se termine.
        store.set_open_listen(Some(listen(5, 500)), 0).unwrap();
        drop(store);

        let restored = OfflineStore::open(root.clone()).unwrap();
        assert_eq!(restored.pending_listens(), vec![listen(5, 500)]);
        drop(restored);
        // Comptée une seule fois : pas de nouveau doublon au lancement suivant.
        assert_eq!(OfflineStore::open(root.clone()).unwrap().pending_listens().len(), 1);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn finished_listen_is_not_counted_twice() {
        let root = root("open-listen-done");
        let store = OfflineStore::open(root.clone()).unwrap();
        store.set_open_listen(Some(listen(5, 500)), 0).unwrap();
        // Le titre se termine normalement : l'écoute mise de côté est oubliée.
        store.set_open_listen(None, 0).unwrap();
        drop(store);
        assert!(OfflineStore::open(root.clone()).unwrap().pending_listens().is_empty());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn logout_forgets_pending_listens_and_corrupt_file_is_ignored() {
        let root = root("listens-clear");
        let store = OfflineStore::open(root.clone()).unwrap();
        store.queue_listen(listen(1, 100), 0).unwrap();
        store.set_open_listen(Some(listen(2, 200)), 0).unwrap();
        store.clear().unwrap();
        assert!(store.pending_listens().is_empty());
        drop(store);
        assert!(OfflineStore::open(root.clone()).unwrap().pending_listens().is_empty());

        std::fs::write(root.join("listens.json"), b"{broken").unwrap();
        assert!(OfflineStore::open(root.clone()).unwrap().pending_listens().is_empty());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn torn_journal_line_does_not_lose_the_next_download() {
        let root = root("journal-torn");
        let store = OfflineStore::open(root.clone()).unwrap();
        // Ligne coupée net par une coupure de courant (pas de saut de ligne final).
        std::fs::write(root.join(JOURNAL), b"{\"info\":{\"id\":4").unwrap();
        insert_file(&store, 42);
        drop(store);
        assert!(OfflineStore::open(root.clone()).unwrap().local(42).is_some());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn unreadable_listens_file_is_set_aside() {
        let root = root("listens-corrupt");
        std::fs::create_dir_all(&root).unwrap();
        std::fs::write(root.join("listens.json"), b"{broken").unwrap();
        let store = OfflineStore::open(root.clone()).unwrap();
        assert!(store.pending_listens().is_empty());
        assert_eq!(std::fs::read(root.join("listens.json.corrupt")).unwrap(), b"{broken");
        store.clear().unwrap();
        assert!(!root.join("listens.json.corrupt").exists());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn clearing_downloads_keeps_listens_waiting_to_be_sent() {
        let root = root("downloads-clear");
        let store = OfflineStore::open(root.clone()).unwrap();
        insert_file(&store, 42);
        let gen = store.generation();
        store.queue_listen(listen(1, 100), gen).unwrap();
        store.set_open_listen(Some(listen(2, 200)), gen).unwrap();
        store.clear_downloads().unwrap();
        assert!(store.list().is_empty() && !audio_path(&root, 42, "mp3").exists());
        // Le titre qui jouait pendant l'effacement est toujours compté à sa fin.
        assert!(store.close_listen(Some(listen(2, 200)), gen).unwrap());
        drop(store);
        assert_eq!(OfflineStore::open(root.clone()).unwrap().pending_listens(), vec![listen(1, 100), listen(2, 200)]);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn listen_started_before_logout_is_never_kept() {
        let root = root("listens-generation");
        let store = OfflineStore::open(root.clone()).unwrap();
        // Écoute commencée sur le compte A…
        let before = store.generation();
        store.clear().unwrap(); // … déconnexion pendant qu'elle se termine…
        // … sa fin arrive après : ni gardée, ni mise de côté pour le compte suivant.
        assert!(!store.queue_listen(listen(1, 100), before).unwrap());
        store.set_open_listen(Some(listen(1, 100)), before).unwrap();
        drop(store);
        assert!(OfflineStore::open(root.clone()).unwrap().pending_listens().is_empty());
        // Une écoute du nouveau compte, elle, est bien gardée.
        let store = OfflineStore::open(root.clone()).unwrap();
        assert!(store.queue_listen(listen(2, 200), store.generation()).unwrap());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn finished_listen_is_written_before_any_send_and_replaces_the_saved_one() {
        let root = root("listens-close");
        let store = OfflineStore::open(root.clone()).unwrap();
        let gen = store.generation();
        // Écoute mise de côté pendant la lecture, puis titre changé (en mode avion) : elle passe dans la file, et
        // l'écoute mise de côté disparaît dans la même écriture.
        store.set_open_listen(Some(listen(1, 100)), gen).unwrap();
        assert!(store.close_listen(Some(listen(1, 100)), gen).unwrap());
        drop(store); // app fermée aussitôt, avant tout envoi

        // Relancée avec du réseau : l'écoute est là, une seule fois.
        let store = OfflineStore::open(root.clone()).unwrap();
        assert_eq!(store.pending_listens(), vec![listen(1, 100)]);
        // Écoute trop courte : rien en file, l'écoute mise de côté est seulement oubliée.
        store.set_open_listen(Some(listen(2, 200)), gen).unwrap();
        assert!(!store.close_listen(None, gen).unwrap());
        // Commencée avant une déconnexion : jamais mise en file.
        store.clear().unwrap();
        assert!(!store.close_listen(Some(listen(3, 300)), gen).unwrap());
        drop(store);
        assert!(OfflineStore::open(root.clone()).unwrap().pending_listens().is_empty());
        std::fs::remove_dir_all(root).unwrap();
    }

    fn write_lyrics(root: &Path, id: i64, lyrics: Option<StoredLyrics>) {
        std::fs::write(lyrics_path(root, id), serde_json::to_vec(&LyricsFile { lyrics, checked: today() }).unwrap()).unwrap();
    }

    #[test]
    fn missing_or_unsynced_lyrics_are_asked_again_after_a_month() {
        let root = root("lyrics-due");
        let store = OfflineStore::open(root.clone()).unwrap();
        for id in [1, 2, 3, 4] {
            insert_file(&store, id);
        }
        write_lyrics(&root, 1, Some(sample_lyrics())); // synchronisées : jamais redemandées
        write_lyrics(&root, 2, None); // absence vérifiée aujourd'hui : pas encore
        // Fichier d'avant cette version (sans date) : absence redemandée.
        std::fs::write(lyrics_path(&root, 3), br#"{"lyrics":null}"#).unwrap();
        assert!(!store.lyrics_due(1) && !store.lyrics_due(2) && store.lyrics_due(3) && store.lyrics_due(4));
        assert!(store.lyrics_checked_today(2) && !store.lyrics_checked_today(3) && !store.lyrics_checked_today(4));
        assert_eq!(store.lyrics(3), Some(None), "l'ancien fichier se lit toujours");
        // Paroles arrivées : gardées, et lues sans réseau.
        store.save_lyrics(3, Some(sample_lyrics())).unwrap();
        assert_eq!(store.lyrics(3), Some(Some(sample_lyrics())));
        assert!(!store.lyrics_due(3));
        std::fs::remove_dir_all(root).unwrap();
    }

    fn sample_lyrics() -> StoredLyrics {
        StoredLyrics {
            synced: true,
            lines: vec![StoredLyricLine { ms: 1200, text: "Première ligne".into() }, StoredLyricLine { ms: 4800, text: "Deuxième".into() }],
            copyright: "© Éditeur".into(),
        }
    }

    #[test]
    fn lyrics_of_downloaded_tracks_are_read_offline() {
        let root = root("lyrics-read");
        let store = OfflineStore::open(root.clone()).unwrap();
        insert_file(&store, 1);
        insert_file(&store, 2);
        insert_file(&store, 3);
        write_lyrics(&root, 1, Some(sample_lyrics()));
        write_lyrics(&root, 2, None); // Deezer n'a pas de paroles pour ce titre
        assert_eq!(store.lyrics(1), Some(Some(sample_lyrics())));
        assert_eq!(store.lyrics(2), Some(None), "absence connue : pas besoin de redemander");
        assert_eq!(store.lyrics(3), None, "pas encore gardées : à demander");
        // Fichier abîmé : considéré comme absent (sera redemandé).
        std::fs::write(lyrics_path(&root, 3), b"{broken").unwrap();
        assert_eq!(store.lyrics(3), None);
        // Titre non téléchargé : rien, même si un fichier traîne.
        write_lyrics(&root, 99, Some(sample_lyrics()));
        assert_eq!(store.lyrics(99), None);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn lyrics_are_removed_with_the_track_and_on_logout() {
        let root = root("lyrics-remove");
        let store = OfflineStore::open(root.clone()).unwrap();
        // Le titre 2 est téléchargé avec sa playlist (enregistrée avant lui).
        let collection = OfflineCollection::new("playlist".into(), 10, true, "P".into(), String::new(), None, vec![2]);
        store_collection(Arc::new(DeezerClient::new().unwrap()), store.clone(), collection).await.unwrap();
        for id in [1, 2, 3] {
            insert_file(&store, id);
            write_lyrics(&root, id, Some(sample_lyrics()));
        }
        // Supprimé seul, ou avec sa playlist : ses paroles partent aussi.
        store.remove(1).unwrap();
        assert!(!lyrics_path(&root, 1).exists());
        store.remove_collection("playlist", 10).unwrap();
        assert!(!lyrics_path(&root, 2).exists());
        assert!(lyrics_path(&root, 3).exists());
        // Déconnexion : plus rien.
        store.clear().unwrap();
        assert!(std::fs::read_dir(root.join("lyrics")).unwrap().next().is_none());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn orphan_lyrics_are_cleaned_at_startup() {
        let root = root("lyrics-orphans");
        let store = OfflineStore::open(root.clone()).unwrap();
        insert_file(&store, 1);
        write_lyrics(&root, 1, Some(sample_lyrics()));
        write_lyrics(&root, 2, Some(sample_lyrics())); // titre plus téléchargé
        std::fs::write(root.join("lyrics/1.json.tmp"), b"partiel").unwrap(); // écriture interrompue
        drop(store);
        let store = OfflineStore::open(root.clone()).unwrap();
        assert!(lyrics_path(&root, 1).exists());
        assert!(!lyrics_path(&root, 2).exists());
        assert!(!root.join("lyrics/1.json.tmp").exists());
        assert_eq!(store.lyrics(1), Some(Some(sample_lyrics())));
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn pending_listens_are_capped() {
        let root = root("listens-cap");
        let store = OfflineStore::open(root.clone()).unwrap();
        for i in 0..(MAX_PENDING_LISTENS as u64 + 5) {
            store.queue_listen(listen(1, i), 0).unwrap();
        }
        let list = store.pending_listens();
        assert_eq!(list.len(), MAX_PENDING_LISTENS);
        assert_eq!(list[0].started_at, 5, "les plus anciennes sont oubliées");
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn imported_track_is_saved_before_its_cover_which_follows_in_background() {
        let (base, _) = counting_image_server();
        let root = root("import-cover-later");
        let store = OfflineStore::open(root.clone()).unwrap();
        let (mut pending, source, _) = native_pending(&root);
        pending.info.cover_url = Some(cover_url(&base, "0123456789abcdef0123456789abcdef"));
        pending.info.album_id = 0;
        store.save_pending(pending).unwrap();
        let pending = store.pending(42).unwrap();
        let entry = import_download(api(), store.clone(), pending, source).await.unwrap();
        // Rendu sans attendre la pochette.
        assert_eq!(entry.cover, None);
        assert!(store.contains(42));
        // Elle arrive juste après.
        let mut cover = None;
        for _ in 0..100 {
            cover = store.entries.read().unwrap().get(&42).and_then(|e| e.cover.clone());
            if cover.is_some() {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        }
        let cover = cover.expect("pochette enregistrée en arrière-plan");
        assert_eq!(std::fs::read(root.join(&cover)).unwrap(), GOOD_JPEG);
        assert_eq!(store.entries.read().unwrap()[&42].cover_version, COVER_VERSION);
        // Gardée aussi après une relance.
        drop(store);
        assert!(OfflineStore::open(root.clone()).unwrap().local(42).unwrap().info.cover_url.unwrap().ends_with(".jpg"));
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn cancelled_native_import_is_not_stored() {
        let root = root("native-cancelled");
        let store = OfflineStore::open(root.clone()).unwrap();
        let (pending, source, _) = native_pending(&root);
        store.save_pending(pending.clone()).unwrap();
        // Annulé (ou compte déconnecté) pendant le déchiffrement.
        store.remove_pending(42).unwrap();

        let result = import_download(Arc::new(DeezerClient::new().unwrap()), store.clone(), pending, source).await;
        assert!(matches!(result, Err(DownloadError::Cancelled)));
        assert!(store.local(42).is_none());
        assert!(!audio_path(&root, 42, "mp3").exists());
        std::fs::remove_dir_all(root).unwrap();
    }
}
