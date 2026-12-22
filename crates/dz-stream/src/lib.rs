//! Bridge async (tokio/reqwest) -> sync (`Read + Seek` pour symphonia).
//!
//! Une tâche tokio télécharge le flux, le découpe en blocs de 2048 octets, passe chaque
//! bloc à un [`ChunkDecryptor`], puis l'ajoute au buffer partagé. Le thread de décodage
//! (thread std dédié, JAMAIS un worker tokio) lit via `Read`/`Seek` et se bloque sur une
//! `Condvar` tant que les octets demandés ne sont pas arrivés.

use std::io::{self, Read, Seek, SeekFrom};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};

use futures_util::{FutureExt, StreamExt};
use symphonia::core::io::MediaSource;
use tokio::runtime::Handle;


/// Taille de bloc du protocole de chiffrement par blocs.
pub const CHUNK: usize = 2048;

/// Reprises successives sans aucune donnée reçue entre deux : au-delà, le titre est abandonné.
const MAX_RESUMES: u32 = 3;

#[derive(Debug, thiserror::Error)]
pub enum StreamError {
    #[error("http: {0}")]
    Http(#[from] reqwest::Error),
    #[error("buffer partagé empoisonné")]
    Poisoned,
    #[error("flux interrompu avant la fin")]
    Truncated,
}

/// Déchiffrement d'un bloc de [`CHUNK`] octets, indexé par sa position dans le flux
/// (permet l'accès aléatoire / seek sans état).
///
/// L'implémentation BF_CBC_STRIPE de Deezer est fournie par `dz-decrypt`.
pub trait ChunkDecryptor: Send + Sync + 'static {
    fn decrypt_chunk(&self, index: u64, chunk: &mut [u8]);
}

/// Flux non chiffré (ou déjà déchiffré en amont).
pub struct Passthrough;
impl ChunkDecryptor for Passthrough {
    fn decrypt_chunk(&self, _index: u64, _chunk: &mut [u8]) {}
}

/// Tampon du titre téléchargé. Il est sur DISQUE (fichier temporaire supprimé à la fermeture) : un titre FLAC fait
/// ~30 Mo et le titre suivant est préchargé, donc les garder en mémoire doublait l'occupation en arrière-plan.
/// Repli sur la mémoire si le fichier ne peut pas être créé.
enum Store {
    Disk { file: std::fs::File, len: u64 },
    Mem(Vec<u8>),
}

static STORE_SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

impl Store {
    fn new() -> Self {
        match Self::open_temp() {
            Ok(file) => Store::Disk { file, len: 0 },
            Err(_) => Store::Mem(Vec::new()),
        }
    }

    fn open_temp() -> io::Result<std::fs::File> {
        use std::fs::OpenOptions;
        let n = STORE_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let path = std::env::temp_dir().join(format!("deezer-lite-stream-{}-{n}.tmp", std::process::id()));
        let mut opts = OpenOptions::new();
        opts.read(true).write(true).create_new(true);
        #[cfg(windows)]
        {
            use std::os::windows::fs::OpenOptionsExt;
            opts.custom_flags(0x0400_0000); // FILE_FLAG_DELETE_ON_CLOSE : supprimé à la fermeture, même après un plantage
        }
        let file = opts.open(&path)?;
        #[cfg(not(windows))]
        let _ = std::fs::remove_file(&path); // Unix : le fichier disparaît dès qu'il est fermé
        Ok(file)
    }

    /// Écrit `buf` à la position `pos` (n'importe où : après un saut, le titre arrive par morceaux).
    fn write_at(&mut self, pos: u64, buf: &[u8]) -> io::Result<()> {
        let end = pos + buf.len() as u64;
        match self {
            Store::Mem(v) => {
                if (v.len() as u64) < end {
                    v.resize(end as usize, 0);
                }
                v[pos as usize..end as usize].copy_from_slice(buf);
                Ok(())
            }
            Store::Disk { file, len } => {
                if let Err(e) = write_all_at(file, buf, pos) {
                    // Écriture refusée en cours de titre (disque plein) : la suite continue en mémoire, avec ce qui est
                    // déjà reçu. Avant, le titre échouait, et chaque nouvel essai recréait un fichier qui échouait pareil.
                    let mut kept = vec![0; *len as usize];
                    read_exact_at(file, &mut kept, 0).map_err(|_| e)?;
                    *self = Store::Mem(kept);
                    return self.write_at(pos, buf);
                }
                *len = (*len).max(end);
                Ok(())
            }
        }
    }

    fn read_at(&self, pos: u64, out: &mut [u8]) -> io::Result<usize> {
        match self {
            Store::Mem(v) => {
                let start = (pos as usize).min(v.len());
                let n = out.len().min(v.len() - start);
                out[..n].copy_from_slice(&v[start..start + n]);
                Ok(n)
            }
            Store::Disk { file, len } => {
                let n = out.len().min(len.saturating_sub(pos) as usize);
                read_exact_at(file, &mut out[..n], pos)?;
                Ok(n)
            }
        }
    }
}

#[cfg(windows)]
fn write_all_at(f: &std::fs::File, mut buf: &[u8], mut off: u64) -> io::Result<()> {
    use std::os::windows::fs::FileExt;
    while !buf.is_empty() {
        let n = f.seek_write(buf, off)?;
        if n == 0 {
            return Err(io::Error::from(io::ErrorKind::WriteZero));
        }
        buf = &buf[n..];
        off += n as u64;
    }
    Ok(())
}
#[cfg(windows)]
fn read_exact_at(f: &std::fs::File, mut buf: &mut [u8], mut off: u64) -> io::Result<()> {
    use std::os::windows::fs::FileExt;
    while !buf.is_empty() {
        let n = f.seek_read(buf, off)?;
        if n == 0 {
            return Err(io::Error::from(io::ErrorKind::UnexpectedEof));
        }
        buf = &mut buf[n..];
        off += n as u64;
    }
    Ok(())
}
#[cfg(unix)]
fn write_all_at(f: &std::fs::File, buf: &[u8], off: u64) -> io::Result<()> {
    std::os::unix::fs::FileExt::write_all_at(f, buf, off)
}
#[cfg(unix)]
fn read_exact_at(f: &std::fs::File, buf: &mut [u8], off: u64) -> io::Result<()> {
    std::os::unix::fs::FileExt::read_exact_at(f, buf, off)
}

struct State {
    data: Store,
    /// Plages déjà reçues et déchiffrées `[début, fin)`, triées et disjointes. Le titre peut arriver par morceaux :
    /// un saut loin devant relance le téléchargement à cet endroit, les trous sont comblés ensuite.
    ranges: Vec<(u64, u64)>,
    /// Position où le téléchargement en cours écrit (alignée sur CHUNK).
    cursor: u64,
    /// Position demandée par le lecteur (saut loin devant, ou dans un trou), à télécharger tout de suite.
    want: Option<u64>,
    /// Position vers laquelle le téléchargement est en train d'être relancé.
    seeking_to: Option<u64>,
    /// Le serveur ne sait pas reprendre au milieu : plus de saut, on attend le téléchargement dans l'ordre.
    no_seek: bool,
    total: Option<u64>,
    /// Les en-têtes HTTP sont arrivés (ou la requête a échoué) : `total` est définitif.
    headers: bool,
    done: bool,
    closed: bool,
    /// Lecture annulée par le lecteur (titre suivant, arrêt) : `read` rend la main tout de suite (voir `StreamCancel`).
    cancelled: bool,
    /// Le lecteur attend des octets : plus rien d'avance.
    hungry: bool,
    /// `read` attend le réseau en ce moment, et numéro de cette attente (voir `StreamCancel::interrupt`).
    waiting: bool,
    waits: u64,
    interrupted: bool,
    err: Option<String>,
}

impl Default for State {
    fn default() -> Self {
        Self {
            data: Store::new(),
            ranges: Vec::new(),
            cursor: 0,
            want: None,
            seeking_to: None,
            no_seek: false,
            total: None,
            headers: false,
            done: false,
            closed: false,
            cancelled: false,
            hungry: false,
            waiting: false,
            waits: 0,
            interrupted: false,
            err: None,
        }
    }
}

/// Saut plus proche que ça de l'endroit en cours de téléchargement : on attend qu'il y arrive, c'est plus rapide qu'une
/// nouvelle requête.
const NEAR: u64 = 512 * 1024;

/// Trou laissé par un saut : comblé tout seul jusqu'à cette taille (titres de musique). Au-delà (épisode de podcast repris
/// loin), seulement si le lecteur y revient. Avant, reprendre un épisode à 45 min téléchargeait aussi ces 45 min, ~43 Mo.
const FILL_MAX: u64 = 16 * 1024 * 1024;

/// Ce qui reste à télécharger une fois la fin du titre atteinte.
enum Rest {
    /// Trou à combler, à partir de cet octet.
    Fill(u64),
    /// Seulement de longs trous : rien tant que le lecteur ne les demande pas.
    OnDemand,
    Nothing,
}

impl State {
    /// Octets disponibles d'un seul tenant à partir de `pos`.
    fn available_at(&self, pos: u64) -> u64 {
        self.ranges.iter().find(|(start, end)| *start <= pos && pos < *end).map_or(0, |(_, end)| end - pos)
    }

    /// Enregistre `[start, end)` comme reçu, en fusionnant avec les plages voisines. Renvoie la fin de la plage
    /// fusionnée qui contient `start`.
    fn add_range(&mut self, start: u64, end: u64) -> u64 {
        let (mut start, mut end) = (start, end);
        self.ranges.retain(|&(s, e)| {
            if e < start || s > end {
                true
            } else {
                start = start.min(s);
                end = end.max(e);
                false
            }
        });
        let at = self.ranges.partition_point(|&(s, _)| s < start);
        self.ranges.insert(at, (start, end));
        end
    }

    fn rest(&self, total: u64) -> Rest {
        let (mut expected, mut rest) = (0, Rest::Nothing);
        for &(start, end) in self.ranges.iter().chain(&[(total, total)]) {
            if start > expected {
                // Serveur qui ne sait pas reprendre ailleurs : tout est téléchargé dans l'ordre.
                if self.no_seek || start - expected <= FILL_MAX {
                    return Rest::Fill(expected);
                }
                rest = Rest::OnDemand;
            }
            expected = expected.max(end);
        }
        rest
    }
}

struct Inner {
    state: Mutex<State>,
    cv: Condvar,
    /// Réveille la tâche de téléchargement (le lecteur demande un saut).
    wake: tokio::sync::Notify,
    /// Tâche de téléchargement, arrêtée tout de suite à l'annulation (sans attendre le paquet suivant).
    task: Mutex<Option<tokio::task::AbortHandle>>,
}

/// Message de l'erreur renvoyée par `read` après une annulation : le lecteur la reconnaît et ne l'affiche pas.
pub const CANCELLED: &str = "lecture du flux annulée";

/// Annule la lecture d'un flux depuis un autre thread. Le moteur audio décode et reçoit ses commandes (titre suivant,
/// arrêt) sur le même thread : bloqué dans `read` en attendant des octets (coupure réseau, saut loin devant), il ne
/// voyait plus rien passer pendant des dizaines de secondes. Une annulation le débloque aussitôt.
/// Ne garde pas le flux en vie (référence faible) : sans effet si le lecteur a déjà été fermé.
#[derive(Clone)]
pub struct StreamCancel(std::sync::Weak<Inner>);

/// De quoi ouvrir un titre sans attendre (en-tête et premières trames), voir `StreamCancel::started`.
const OPENABLE: u64 = 64 * 1024;

impl StreamCancel {
    /// La fin du titre est arrivée, ou plus rien n'arrivera.
    pub fn received(&self) -> bool {
        self.check(|st| st.headers && st.total.is_none_or(|t| st.ranges.last().is_some_and(|r| r.1 >= t)))
    }

    /// Le titre entier est là, du premier au dernier octet (contrairement à `received`, faux si le flux a échoué).
    pub fn complete(&self) -> bool {
        self.0.upgrade().is_some_and(|inner| inner.state.lock().is_ok_and(|st| st.total.is_some_and(|t| t > 0 && st.available_at(0) >= t)))
    }

    /// Le début du titre est arrivé : il peut s'ouvrir tout de suite.
    pub fn started(&self) -> bool {
        self.check(|st| st.available_at(0) >= OPENABLE)
    }

    /// Flux fini ou fermé : vrai aussi, rien à attendre.
    fn check(&self, ready: impl Fn(&State) -> bool) -> bool {
        self.0.upgrade().is_none_or(|inner| inner.state.lock().map_or(true, |st| st.done || ready(&st)))
    }

    /// Numéro de l'attente du réseau en cours dans `read`, s'il y en a une.
    pub fn waiting(&self) -> Option<u64> {
        let inner = self.0.upgrade()?;
        let st = inner.state.lock().ok()?;
        st.waiting.then_some(st.waits)
    }

    /// Fait rendre la main à `read` (erreur `WouldBlock`), sans arrêter le téléchargement, s'il est toujours dans l'attente
    /// `wait`. À appeler une fois le saut envoyé au moteur, avec l'attente relevée juste avant : le moteur, sourd pendant
    /// cette attente, trouve le saut en se réveillant, et une attente plus récente (celle du saut lui-même) n'est pas coupée.
    pub fn interrupt(&self, wait: u64) {
        let Some(inner) = self.0.upgrade() else { return };
        if let Ok(mut st) = inner.state.lock() {
            st.interrupted |= st.waiting && st.waits == wait;
        }
        inner.cv.notify_all();
    }

    pub fn cancel(&self) {
        let Some(inner) = self.0.upgrade() else { return };
        if let Ok(mut st) = inner.state.lock() {
            st.cancelled = true;
            st.closed = true;
            // Plus rien à attendre : `total_when_known` rend la main aussi.
            st.headers = true;
        }
        if let Some(task) = inner.task.lock().ok().and_then(|mut t| t.take()) {
            task.abort();
        }
        inner.cv.notify_all();
    }
}

/// Fin de la tâche de téléchargement, quelle qu'en soit la cause (fin normale, erreur, annulation, panique, arrêt du
/// runtime) : le lecteur est toujours débloqué. Avant, une tâche disparue le laissait attendre pour toujours.
struct TaskEnd(Arc<Inner>);

impl Drop for TaskEnd {
    fn drop(&mut self) {
        let mut st = match self.0.state.lock() {
            Ok(st) => st,
            Err(poisoned) => poisoned.into_inner(),
        };
        st.done = true;
        st.headers = true;
        drop(st);
        self.0.cv.notify_all();
    }
}

impl Inner {
    fn lock(&self) -> Result<MutexGuard<'_, State>, StreamError> {
        self.state.lock().map_err(|_| StreamError::Poisoned)
    }
    fn lock_io(&self) -> io::Result<MutexGuard<'_, State>> {
        self.state.lock().map_err(|_| io::Error::other("buffer partagé empoisonné"))
    }
}

/// Lecteur synchrone alimenté par une tâche réseau asynchrone.
pub struct StreamReader {
    inner: Arc<Inner>,
    pos: u64,
}

impl StreamReader {
    /// Démarre le téléchargement sur le runtime `rt` et renvoie immédiatement.
    ///
    /// Un saut loin devant (ou dans un trou) relance le téléchargement à cet endroit (`Range: bytes=<aligné sur
    /// CHUNK>-`, déchiffrement repris au bloc `position / CHUNK`) au lieu d'attendre que tout ce qui précède arrive.
    pub fn spawn(
        rt: &Handle,
        http: reqwest::Client,
        url: String,
        dec: Arc<dyn ChunkDecryptor>,
    ) -> Self {
        let inner = Arc::new(Inner {
            state: Mutex::new(State::default()),
            cv: Condvar::new(),
            wake: tokio::sync::Notify::new(),
            task: Mutex::new(None),
        });
        let task_inner = inner.clone();
        let handle = rt.spawn(async move {
            let _end = TaskEnd(task_inner.clone());
            if let Err(e) = pump(&task_inner, http, &url, dec).await {
                if let Ok(mut st) = task_inner.lock() {
                    st.err = Some(e.to_string());
                }
            }
        });
        if let Ok(mut task) = inner.task.lock() {
            *task = Some(handle.abort_handle());
        }
        Self { inner, pos: 0 }
    }

    /// Poignée pour annuler la lecture de ce flux depuis un autre thread (voir `StreamCancel`).
    pub fn cancel_handle(&self) -> StreamCancel {
        StreamCancel(Arc::downgrade(&self.inner))
    }

    /// Attend que la taille totale soit connue. Appelé depuis le thread audio (jamais un worker tokio) :
    /// symphonia interroge `is_seekable`/`byte_len` dès l'ouverture, avant l'arrivée des en-têtes.
    fn total_when_known(&self) -> Option<u64> {
        let mut st = self.inner.lock().ok()?;
        while !st.headers {
            st = self.inner.cv.wait(st).ok()?;
        }
        st.total
    }

    /// Octets déjà disponibles (pour piloter le préchargement / la jauge de buffer).
    pub fn buffered(&self) -> u64 {
        self.inner.lock().map(|s| s.available_at(0)).unwrap_or(0)
    }
}

/// Ce qui réveille la boucle de téléchargement.
enum Event {
    Data(Option<reqwest::Result<bytes::Bytes>>),
    Switched(Result<ByteStream, NoResume>),
    Wake,
}

/// Pourquoi une relance n'a pas abouti.
enum NoResume {
    /// Le serveur a répondu mais ne sait pas reprendre à cet endroit : inutile de réessayer.
    Refused,
    /// Erreur réseau ou serveur momentanément indisponible (503…) : un nouvel essai peut marcher.
    Failed,
}

/// Échecs passagers d'affilée tolérés pour un saut avant de ne plus en faire (voir `NoResume::Failed`).
const MAX_SEEK_FAILURES: u32 = 3;

async fn pump(
    inner: &Inner,
    http: reqwest::Client,
    url: &str,
    dec: Arc<dyn ChunkDecryptor>,
) -> Result<(), StreamError> {
    let resp = http.get(url).send().await?.error_for_status()?;
    let total = resp.content_length();
    {
        let mut st = inner.lock()?;
        st.total = total;
        st.headers = true;
    }
    inner.cv.notify_all();

    let mut stream: Option<ByteStream> = Some(resp.bytes_stream().boxed());
    // Position du flux en cours de réception (toujours alignée sur CHUNK : seuls des blocs complets sont écrits).
    let mut cursor = 0u64;
    let mut pending: Vec<u8> = Vec::with_capacity(CHUNK * 4);
    let mut resumes = 0u32;
    let mut seek_failures = 0u32;
    // Relance en cours ailleurs dans le titre : (position, demandée par le lecteur ?, requête). Le flux en cours continue
    // pendant ce temps : rien n'est perdu si le serveur répond lentement.
    let mut switching: Option<(u64, bool, futures_util::future::BoxFuture<'static, Result<ByteStream, NoResume>>)> = None;
    // Fin du titre reçue, longs trous laissés de côté (`Rest::OnDemand`) : plus de flux, jusqu'à un saut du lecteur.
    let mut idle = false;

    loop {
        // Saut demandé par le lecteur : relance là-bas (remplace une relance interne en cours).
        if let Some(target) = take_want(inner)? {
            if total.is_some() && switching.as_ref().is_none_or(|(t, _, _)| *t != target) {
                switching = Some((target, true, resume_from(http.clone(), url.to_owned(), target, total, false).boxed()));
            }
        }
        let event = tokio::select! {
            biased;
            r = async { (&mut switching.as_mut().expect("relance").2).await }, if switching.is_some() => Event::Switched(r),
            _ = inner.wake.notified() => Event::Wake,
            item = async { stream.as_mut().expect("flux").next().await }, if stream.is_some() => Event::Data(item),
        };
        let failure: StreamError = match event {
            Event::Wake => continue,
            Event::Switched(Ok(next)) => {
                let (target, _, _) = switching.take().expect("relance");
                stream = Some(next);
                idle = false;
                cursor = target;
                pending.clear();
                resumes = 0;
                seek_failures = 0;
                let mut st = inner.lock()?;
                st.cursor = target;
                st.seeking_to = None;
                continue;
            }
            Event::Switched(Err(why)) => {
                let (target, asked, _) = switching.take().expect("relance");
                {
                    let mut st = inner.lock()?;
                    st.seeking_to = None;
                    // Plus aucun flux en cours : les nouveaux essais (plus bas) visent l'endroit demandé.
                    if idle {
                        idle = false;
                        cursor = target;
                        st.cursor = target;
                        pending.clear();
                    }
                    // Le serveur ne sait pas reprendre au milieu : le lecteur attendra le téléchargement dans l'ordre.
                    // Une erreur passagère (réseau, 503) laisse le lecteur redemander le saut, 3 fois de suite au plus.
                    // Avant, un seul échec passager désactivait les sauts rapides pour tout le reste du titre.
                    if asked {
                        seek_failures += 1;
                        if matches!(why, NoResume::Refused) || seek_failures >= MAX_SEEK_FAILURES {
                            st.no_seek = true;
                        }
                    }
                }
                inner.cv.notify_all();
                if stream.is_some() {
                    continue;
                }
                StreamError::Truncated
            }
            Event::Data(Some(Ok(bytes))) => {
                pending.extend_from_slice(&bytes);
                let full = pending.len() / CHUNK * CHUNK;
                if full == 0 {
                    continue;
                }
                // Déchiffrement HORS du verrou, en place, avec le numéro de bloc de cette position dans le titre.
                let first = cursor / CHUNK as u64;
                for (i, chunk) in pending[..full].chunks_exact_mut(CHUNK).enumerate() {
                    dec.decrypt_chunk(first + i as u64, chunk);
                }
                let reached = {
                    let mut st = inner.lock()?;
                    if st.closed {
                        return Ok(());
                    }
                    if let Err(e) = st.data.write_at(cursor, &pending[..full]) {
                        st.err = Some(format!("tampon du flux : {e}"));
                        drop(st);
                        inner.cv.notify_all();
                        return Ok(());
                    }
                    let reached = st.add_range(cursor, cursor + full as u64);
                    st.cursor = cursor + full as u64;
                    reached
                };
                inner.cv.notify_all();
                pending.drain(..full);
                cursor += full as u64;
                // Des données sont arrivées : les coupures précédentes ne comptent plus.
                resumes = 0;
                // Arrivé sur une partie déjà reçue (après un saut) : on passe à la suivante qui manque.
                if reached > cursor && switching.is_none() {
                    if let Some(total) = total {
                        let next = if reached >= total { inner.lock()?.rest(total) } else { Rest::Fill(reached) };
                        match next {
                            Rest::Fill(next) => switching = Some(start_switch(inner, &http, url, next, total)?),
                            Rest::OnDemand => {
                                stream = None;
                                idle = true;
                            }
                            Rest::Nothing => return finish(inner),
                        }
                    }
                }
                continue;
            }
            Event::Data(Some(Err(e))) => e.into(),
            Event::Data(None) => {
                // Fin du flux : complète, ou connexion fermée proprement avant la fin (le titre s'arrêtait alors
                // en plein milieu, sans erreur ni reprise).
                let received = cursor + pending.len() as u64;
                if total.is_some_and(|t| received < t) {
                    StreamError::Truncated
                } else {
                    // Dernier bloc partiel : laissé tel quel (non aligné sur CHUNK).
                    if !pending.is_empty() {
                        let mut st = inner.lock()?;
                        if st.closed {
                            return Ok(());
                        }
                        if let Err(e) = st.data.write_at(cursor, &pending) {
                            st.err = Some(format!("tampon du flux : {e}"));
                            drop(st);
                            inner.cv.notify_all();
                            return Ok(());
                        }
                        st.add_range(cursor, received);
                        drop(st);
                        inner.cv.notify_all();
                        pending.clear();
                    }
                    stream = None;
                    // Fin du titre atteinte après un saut : on revient combler ce qui manque avant.
                    let Some(total) = total else { return finish(inner) };
                    let rest = inner.lock()?.rest(total);
                    match rest {
                        Rest::Fill(gap) => {
                            if switching.is_none() {
                                switching = Some(start_switch(inner, &http, url, gap, total)?);
                            }
                        }
                        Rest::OnDemand => idle = true,
                        Rest::Nothing => return finish(inner),
                    }
                    continue;
                }
            }
        };

        // Coupure en cours de route : on reprend là où on en était (requête partielle) au lieu de tout recommencer.
        // La position est toujours alignée sur CHUNK : le déchiffrement reprend au bon bloc.
        stream = None;
        // Une relance est déjà en route (saut) : elle prend le relais.
        if switching.is_some() {
            continue;
        }
        // Relance ratée pour une raison passagère (réseau pas encore revenu au passage Wi-Fi <-> 4G/5G, 503) : nouvel
        // essai, 3 en tout. Avant, ce premier échec, 0,5 s après la coupure, abandonnait le titre tout de suite.
        loop {
            resumes += 1;
            if inner.lock()?.closed {
                return Ok(());
            }
            // Encore du son d'avance : les essais continuent. Avant, abandon après 3 essais (3 s) même avec deux minutes
            // d'avance : la musique s'arrêtait plus tard, réseau revenu depuis longtemps.
            if total.is_none() || resumes > MAX_RESUMES && inner.lock()?.hungry {
                return Err(failure);
            }
            tokio::time::sleep(std::time::Duration::from_millis(500 * u64::from(resumes.min(4)))).await;
            match resume_from(http.clone(), url.to_owned(), cursor, total, true).await {
                Ok(s) => {
                    stream = Some(s);
                    pending.clear();
                    break;
                }
                Err(NoResume::Failed) => continue,
                Err(NoResume::Refused) => return Err(failure),
            }
        }
    }
}

/// Saut demandé par le lecteur, s'il y en a un (aligné sur CHUNK).
fn take_want(inner: &Inner) -> Result<Option<u64>, StreamError> {
    let mut st = inner.lock()?;
    let want = st.want.take().map(|pos| pos / CHUNK as u64 * CHUNK as u64);
    if want.is_some() {
        st.seeking_to = want;
    }
    Ok(want)
}

/// Relance interne (combler un trou) vers `target`.
fn start_switch(
    inner: &Inner,
    http: &reqwest::Client,
    url: &str,
    target: u64,
    total: u64,
) -> Result<(u64, bool, futures_util::future::BoxFuture<'static, Result<ByteStream, NoResume>>), StreamError> {
    inner.lock()?.seeking_to = Some(target);
    Ok((target, false, resume_from(http.clone(), url.to_owned(), target, Some(total), true).boxed()))
}

/// Titre entièrement reçu.
fn finish(inner: &Inner) -> Result<(), StreamError> {
    inner.lock()?.seeking_to = None;
    inner.cv.notify_all();
    Ok(())
}

type ByteStream = futures_util::stream::BoxStream<'static, reqwest::Result<bytes::Bytes>>;

/// Relance le téléchargement à partir de l'octet `from`. `Refused` si le serveur ne sait pas reprendre ou ne repart pas
/// de l'octet demandé (le son serait alors décalé et le déchiffrement faux), `Failed` si l'échec est passager. Un serveur
/// qui ignore la demande et renvoie tout le fichier (réponse 200 de la bonne taille : certains CDN et proxys) est
/// accepté : les `from` premiers octets, déjà reçus, sont sautés. Avant, le titre s'arrêtait là et tout était
/// retéléchargé depuis le début.
/// `allow_full` : accepter un serveur qui renvoie tout le fichier (utile après une coupure ; inutile pour un saut, qui
/// serait alors aussi long que d'attendre).
async fn resume_from(
    http: reqwest::Client,
    url: String,
    from: u64,
    total: Option<u64>,
    allow_full: bool,
) -> Result<ByteStream, NoResume> {
    let resp = http.get(&url).header(reqwest::header::RANGE, format!("bytes={from}-")).send().await.map_err(|_| NoResume::Failed)?;
    let status = resp.status();
    if status == reqwest::StatusCode::OK {
        if !allow_full || total.is_none() || resp.content_length() != total {
            return Err(NoResume::Refused);
        }
        return Ok(skip_prefix(resp.bytes_stream().boxed(), from));
    }
    if status.is_server_error() || status == reqwest::StatusCode::TOO_MANY_REQUESTS {
        return Err(NoResume::Failed);
    }
    if status != reqwest::StatusCode::PARTIAL_CONTENT {
        return Err(NoResume::Refused);
    }
    // `Content-Range: bytes <début>-<fin>/<total>` : le début doit être celui demandé.
    if let Some(range) = resp.headers().get(reqwest::header::CONTENT_RANGE) {
        let start = range
            .to_str()
            .ok()
            .and_then(|r| r.strip_prefix("bytes "))
            .and_then(|r| r.split('-').next())
            .and_then(|s| s.trim().parse::<u64>().ok());
        if start != Some(from) {
            return Err(NoResume::Refused);
        }
    }
    Ok(resp.bytes_stream().boxed())
}

/// Le même flux, sans ses `skip` premiers octets.
fn skip_prefix(stream: ByteStream, mut skip: u64) -> ByteStream {
    stream
        .filter_map(move |item| {
            let out = match item {
                Ok(bytes) if skip >= bytes.len() as u64 => {
                    skip -= bytes.len() as u64;
                    None
                }
                Ok(bytes) => {
                    let rest = bytes.slice(skip as usize..);
                    skip = 0;
                    Some(Ok(rest))
                }
                Err(e) => Some(Err(e)),
            };
            futures_util::future::ready(out)
        })
        .boxed()
}

impl Read for StreamReader {
    fn read(&mut self, out: &mut [u8]) -> io::Result<usize> {
        if out.is_empty() {
            return Ok(0);
        }
        let mut st = self.inner.lock_io()?;
        let mut waited = false;
        loop {
            // Annulée : rend la main tout de suite. Pas `Interrupted` (`read_exact` réessaierait sans fin), ni `Other` :
            // une coupure du réseau, que le moteur relance (voir `AudioError::Cut`).
            if st.cancelled {
                return Err(io::Error::new(io::ErrorKind::ConnectionAborted, CANCELLED));
            }
            if std::mem::take(&mut st.interrupted) {
                return Err(io::ErrorKind::WouldBlock.into());
            }
            let avail = st.available_at(self.pos);
            st.hungry = avail == 0;
            if avail > 0 {
                let len = out.len().min(avail as usize);
                let n = st.data.read_at(self.pos, &mut out[..len])?;
                self.pos += n as u64;
                return Ok(n);
            }
            if st.total.is_some_and(|total| self.pos >= total) {
                return Ok(0);
            }
            if let Some(e) = &st.err {
                return Err(io::Error::other(e.clone()));
            }
            if st.done {
                // Taille inconnue : fin du flux. Sinon, le téléchargement s'est arrêté avant d'arriver ici.
                return if st.total.is_none() { Ok(0) } else { Err(io::Error::other("flux interrompu avant la fin")) };
            }
            // Loin de l'endroit en cours de téléchargement (saut loin devant, ou dans un trou) : relancé ici tout de
            // suite, au lieu d'attendre que tout ce qui précède arrive.
            let aligned = self.pos / CHUNK as u64 * CHUNK as u64;
            let near = st.cursor <= self.pos && self.pos < st.cursor + NEAR;
            if st.total.is_some() && !st.no_seek && !near && st.want.is_none() && st.seeking_to != Some(aligned) {
                st.want = Some(self.pos);
                self.inner.wake.notify_one();
            }
            if !std::mem::replace(&mut waited, true) {
                st.waits += 1;
            }
            st.waiting = true;
            st = self.inner.cv.wait(st).map_err(|_| io::Error::other("condvar empoisonnée"))?;
            st.waiting = false;
        }
    }
}

impl Seek for StreamReader {
    fn seek(&mut self, to: SeekFrom) -> io::Result<u64> {
        let new = match to {
            SeekFrom::Start(n) => n as i128,
            SeekFrom::Current(d) => self.pos as i128 + d as i128,
            SeekFrom::End(d) => {
                let t = self.total_when_known().ok_or_else(|| io::Error::from(io::ErrorKind::Unsupported))?;
                t as i128 + d as i128
            }
        };
        if new < 0 {
            return Err(io::Error::from(io::ErrorKind::InvalidInput));
        }
        // Un seek au-delà de la zone téléchargée est permis : `read` relancera le téléchargement à cet endroit.
        self.pos = new as u64;
        Ok(self.pos)
    }
}

impl MediaSource for StreamReader {
    fn is_seekable(&self) -> bool {
        self.total_when_known().is_some()
    }
    fn byte_len(&self) -> Option<u64> {
        self.total_when_known()
    }
}

/// Fichier dont des plages d'octets sont retirées (pubs insérées par l'hébergeur d'un podcast) : le décodeur ne les
/// voit jamais, donc la durée, la position et la reprise ne comptent que l'épisode, quelles que soient les pubs du jour.
pub struct Spliced<R> {
    inner: R,
    /// Plages [début, fin) du vrai fichier, triées et disjointes.
    cuts: Vec<(u64, u64)>,
    /// Position vue par le décodeur, et position réelle de `inner`.
    pos: u64,
    real: u64,
}

impl<R: Read + Seek> Spliced<R> {
    /// Plages vides ignorées (emplacement de pub resté libre) ; plages incohérentes (fin avant début, chevauchement) :
    /// rien n'est retiré.
    pub fn new(inner: R, mut cuts: Vec<(u64, u64)>) -> Self {
        cuts.retain(|&(a, b)| a != b);
        cuts.sort_unstable();
        if cuts.iter().any(|&(a, b)| a > b) || cuts.windows(2).any(|w| w[0].1 > w[1].0) {
            cuts.clear();
        }
        Self { inner, cuts, pos: 0, real: 0 }
    }

    /// Position réelle d'une position vue, et fin (exclue) du morceau gardé qui la contient.
    fn locate(&self, v: u64) -> (u64, Option<u64>) {
        let mut r = v;
        for &(a, b) in &self.cuts {
            if r < a {
                return (r, Some(a));
            }
            r += b - a;
        }
        (r, None)
    }
}

impl<R: Read + Seek> Read for Spliced<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let (r, end) = self.locate(self.pos);
        if r != self.real {
            self.real = self.inner.seek(SeekFrom::Start(r))?;
        }
        let max = end.map_or(buf.len(), |e| buf.len().min(usize::try_from(e - r).unwrap_or(usize::MAX)));
        let n = self.inner.read(&mut buf[..max])?;
        self.pos += n as u64;
        self.real += n as u64;
        Ok(n)
    }
}

impl<R: MediaSource> Seek for Spliced<R> {
    fn seek(&mut self, to: SeekFrom) -> io::Result<u64> {
        let p = match to {
            SeekFrom::Start(n) => Some(n),
            SeekFrom::Current(d) => self.pos.checked_add_signed(d),
            SeekFrom::End(d) => self.byte_len().and_then(|l| l.checked_add_signed(d)),
        };
        self.pos = p.ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "position hors du fichier"))?;
        Ok(self.pos)
    }
}

impl<R: MediaSource> MediaSource for Spliced<R> {
    fn is_seekable(&self) -> bool {
        self.inner.is_seekable()
    }
    fn byte_len(&self) -> Option<u64> {
        let len = self.inner.byte_len()?;
        Some(len - self.cuts.iter().map(|&(a, b)| b.min(len) - a.min(len)).sum::<u64>())
    }
}

impl Drop for StreamReader {
    fn drop(&mut self) {
        if let Ok(mut st) = self.inner.lock() {
            st.closed = true;
        }
        // Lecteur fermé : le téléchargement s'arrête tout de suite (avant : au paquet suivant, jusqu'à 20 s si le
        // serveur ne répondait plus), ce qui libère aussitôt la connexion et le fichier temporaire.
        if let Some(task) = self.inner.task.lock().ok().and_then(|mut t| t.take()) {
            task.abort();
        }
        self.inner.cv.notify_all();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Plages retirées : lecture, saut et longueur ne voient que le reste ; plages incohérentes : rien n'est retiré.
    #[test]
    fn spliced_skips_cut_ranges() {
        let data: Vec<u8> = (0..20).collect();
        let mut s = Spliced::new(io::Cursor::new(data.clone()), vec![(12, 15), (2, 5), (7, 7), (18, 25)]);
        assert_eq!(s.byte_len(), Some(12));
        let mut all = Vec::new();
        s.read_to_end(&mut all).unwrap();
        assert_eq!(all, [0, 1, 5, 6, 7, 8, 9, 10, 11, 15, 16, 17]);
        s.seek(SeekFrom::Start(3)).unwrap();
        let mut b = [0u8; 6];
        s.read_exact(&mut b).unwrap();
        assert_eq!(b, [6, 7, 8, 9, 10, 11]);
        assert_eq!(s.seek(SeekFrom::End(-1)).unwrap(), 11);
        let mut bad = Spliced::new(io::Cursor::new(data.clone()), vec![(2, 8), (5, 9)]);
        assert_eq!(bad.byte_len(), Some(20));
        let mut all = Vec::new();
        bad.read_to_end(&mut all).unwrap();
        assert_eq!(all, data);
    }

    /// Réseau figé : un saut fait rendre la main au lecteur, qui relit alors ce qui est déjà reçu. Une attente plus récente
    /// que celle relevée n'est pas coupée.
    #[test]
    fn a_waiting_read_can_be_interrupted() {
        use std::{io::Write, time::Duration};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/t", listener.local_addr().unwrap());
        std::thread::spawn(move || {
            let mut conn = listener.accept().unwrap().0;
            let _ = conn.read(&mut [0; 1024]);
            let _ = conn.write_all(&[b"HTTP/1.1 200 OK\r\nContent-Length: 8192\r\n\r\n".as_slice(), &[7; 4096]].concat());
            std::thread::sleep(Duration::from_secs(20)); // plus rien n'arrive
        });
        let rt = tokio::runtime::Runtime::new().unwrap();
        let mut reader = StreamReader::spawn(rt.handle(), reqwest::Client::new(), url, Arc::new(Passthrough));
        let cancel = reader.cancel_handle();
        reader.read_exact(&mut [0; 4096]).unwrap();
        assert_eq!(cancel.waiting(), None);
        cancel.interrupt(0); // personne n'attend : sans effet
        let waiter = std::thread::spawn(move || {
            let e = reader.read(&mut [0; 8]).unwrap_err();
            (reader, e.kind())
        });
        let wait = loop {
            if let Some(n) = cancel.waiting() { break n }
            std::thread::sleep(Duration::from_millis(5));
        };
        cancel.interrupt(wait - 1);
        std::thread::sleep(Duration::from_millis(100));
        assert!(!waiter.is_finished(), "autre attente : pas coupée");
        cancel.interrupt(wait);
        let (mut reader, kind) = waiter.join().unwrap();
        assert_eq!(kind, io::ErrorKind::WouldBlock);
        reader.seek(SeekFrom::Start(0)).unwrap();
        assert_eq!(reader.read(&mut [0; 8]).unwrap(), 8, "déjà reçu : lu tout de suite");
    }

    /// Coupure en plein titre, puis une relance refusée par un 503 (réseau pas encore revenu) : la relance suivante
    /// réussit et le titre arrive en entier.
    #[test]
    fn cut_then_failed_resume_retries_and_completes() {
        use std::io::{BufRead, BufReader, Write};
        let body: Vec<u8> = (0..8192u32).map(|i| (i % 251) as u8).collect();
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/t", listener.local_addr().unwrap());
        let served = body.clone();
        std::thread::spawn(move || {
            for (n, conn) in listener.incoming().take(3).enumerate() {
                let mut conn = conn.unwrap();
                let mut reader = BufReader::new(conn.try_clone().unwrap());
                let mut line = String::new();
                while reader.read_line(&mut line).unwrap() > 2 {
                    line.clear();
                }
                let _ = match n {
                    // Premier envoi coupé à la moitié.
                    0 => conn.write_all(&[b"HTTP/1.1 200 OK\r\nContent-Length: 8192\r\n\r\n".as_slice(), &served[..4096]].concat()),
                    1 => conn.write_all(b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"),
                    _ => conn.write_all(&[b"HTTP/1.1 206 Partial Content\r\nContent-Length: 4096\r\nContent-Range: bytes 4096-8191/8192\r\n\r\n".as_slice(), &served[4096..]].concat()),
                };
            }
        });
        let rt = tokio::runtime::Runtime::new().unwrap();
        let mut reader = StreamReader::spawn(rt.handle(), reqwest::Client::new(), url, Arc::new(Passthrough));
        let mut out = Vec::new();
        reader.read_to_end(&mut out).unwrap();
        assert_eq!(out, body);
        // Annulé par l'app : reconnu par son message, jamais pris pour une coupure du réseau (`Other`).
        reader.cancel_handle().cancel();
        reader.seek(SeekFrom::Start(0)).unwrap();
        let e = reader.read(&mut [0; 8]).unwrap_err();
        assert_eq!((e.kind(), e.to_string().as_str()), (io::ErrorKind::ConnectionAborted, CANCELLED));
    }

    /// Réseau absent plus longtemps que 3 essais, avec du son d'avance : le titre arrive quand même en entier.
    #[test]
    fn a_long_cut_is_retried_while_sound_is_buffered() {
        use std::io::{BufRead, BufReader, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/t", listener.local_addr().unwrap());
        std::thread::spawn(move || {
            for (n, conn) in listener.incoming().enumerate() {
                let mut conn = conn.unwrap();
                let mut reader = BufReader::new(conn.try_clone().unwrap());
                let mut line = String::new();
                while reader.read_line(&mut line).unwrap() > 2 {
                    line.clear();
                }
                let _ = match n {
                    0 => conn.write_all(&[b"HTTP/1.1 200 OK\r\nContent-Length: 8192\r\n\r\n".as_slice(), &[7; 4096]].concat()),
                    1..=4 => conn.write_all(b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"),
                    _ => conn.write_all(&[b"HTTP/1.1 206 Partial Content\r\nContent-Length: 4096\r\nContent-Range: bytes 4096-8191/8192\r\n\r\n".as_slice(), &[7; 4096]].concat()),
                };
            }
        });
        let rt = tokio::runtime::Runtime::new().unwrap();
        let mut reader = StreamReader::spawn(rt.handle(), reqwest::Client::new(), url, Arc::new(Passthrough));
        let cancel = reader.cancel_handle();
        reader.read_exact(&mut [0; 1024]).unwrap();
        assert!(!cancel.received() && !cancel.complete());
        while !cancel.received() {
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        assert!(cancel.started(), "fini : rien à attendre");
        let mut out = Vec::new();
        reader.read_to_end(&mut out).unwrap();
        assert_eq!(out, [7; 7168]);
    }

    #[test]
    fn disk_write_failure_falls_back_to_memory_with_what_was_received() {
        // Fichier ouvert en lecture seule : toute écriture échoue, comme sur un disque plein.
        let path = std::env::temp_dir().join(format!("deezer-lite-store-test-{}.tmp", std::process::id()));
        std::fs::write(&path, b"deja recu").unwrap();
        let file = std::fs::File::open(&path).unwrap();
        let mut store = Store::Disk { file, len: 9 };
        store.write_at(9, b" puis la suite").unwrap();
        let _ = std::fs::remove_file(&path);
        assert!(matches!(store, Store::Mem(_)));
        let mut out = [0u8; 23];
        assert_eq!(store.read_at(0, &mut out).unwrap(), 23);
        assert_eq!(&out, b"deja recu puis la suite");
    }
}
