//! Pont entre le cœur Rust (`dz-core`) et l'app iOS, généré par UniFFI.
//!
//! Aucun son ne traverse ce pont : `dz-audio` écrit le PCM directement dans le tampon de sortie
//! de RemoteIO. Ici ne passent que des commandes, des fiches à afficher et des événements rares
//! (changement de titre, play/pause/seek), jamais la position à chaque seconde.

use std::collections::{BTreeMap, HashMap};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant};

use dz_api::{Card as ApiCard, Collection as ApiCollection, DeezerClient, ListenContext, Quality, TrackInfo};
use dz_core::{spawn_player, CoreEvent, PlayerCmd, PlayerHandle, QueueEdit, RepeatMode};
use dz_offline::{DownloadError, OfflineCollection, OfflineStore, PendingDownload};
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use tokio::runtime::Runtime;

/// Augmenté à chaque oubli des copies du compte (changement de profil, connexion) : voir `persist`.
static COPIES_GEN: AtomicU64 = AtomicU64::new(0);

uniffi::setup_scaffolding!();

// Même trousseau que la version bureau.
const SERVICE: &str = "deezer-lite";
const USER: &str = "arl";
/// Fiches de titres gardées côté Rust (Swift n'a que les identifiants) ; au-delà, les plus anciennes sont oubliées.
const MAX_TRACKS: usize = 5000;
/// Écart toléré entre la position extrapolée par Swift et la vraie avant de renvoyer un état.
const DRIFT_MS: u64 = 1500;

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum CoreError {
    #[error("{0}")]
    Api(String),
    #[error("trousseau : {0}")]
    Keychain(String),
    #[error("lecteur indisponible")]
    Player,
    #[error("titre inconnu : recharge la page")]
    UnknownTrack,
    /// ARL refusé par Deezer (expiré, révoqué) : l'app revient à l'écran de connexion.
    #[error("arl invalide ou expiré")]
    SessionExpired,
    /// Mise à jour de la qualité d'un titre téléchargé inutile, rien n'est retéléchargé : Deezer n'a pas mieux que le
    /// fichier gardé. Contient la qualité demandée (« FLAC »…) que Deezer n'a pas, vide si le titre y est déjà.
    #[error("pas mieux chez Deezer")]
    NotBetter(String),
    /// Reconnaissance de musique : trop de demandes à la suite, à refaire un peu plus tard.
    #[error("trop de demandes à la suite")]
    Busy,
}

impl From<dz_api::DeezerError> for CoreError {
    fn from(e: dz_api::DeezerError) -> Self {
        if matches!(e, dz_api::DeezerError::InvalidArl) {
            return Self::SessionExpired;
        }
        if matches!(e, dz_api::DeezerError::Busy) {
            return Self::Busy;
        }
        // Même message lisible que pour le lecteur (réseau trop faible, etc.).
        let raw = e.to_string();
        Self::Api(friendly_error(&raw).unwrap_or(raw))
    }
}

/// Qualité telle qu'elle est notée sur les titres (`format_label`).
fn quality_label(quality: Quality) -> &'static str {
    match quality {
        Quality::Flac => "FLAC",
        Quality::Mp3320 => "MP3 320",
        Quality::Mp3128 => "MP3 128",
    }
}

impl From<DownloadError> for CoreError {
    fn from(e: DownloadError) -> Self {
        let raw = e.to_string();
        Self::Api(friendly_error(&raw).unwrap_or(raw))
    }
}

/// Page d'où une lecture est lancée (`album`, `playlist`, `artist`) : envoyée à Deezer avec chaque écoute (voir
/// `ListenContext`). `title` : son nom, affiché par l'app dans la file (« de … »), jamais envoyé.
#[derive(Debug, Clone, uniffi::Record)]
pub struct PlayFrom {
    pub kind: String,
    pub id: u64,
    #[uniffi(default = "")]
    pub title: String,
}

fn context(from: Option<PlayFrom>) -> Option<ListenContext> {
    from.and_then(|f| ListenContext::from_page(&f.kind, f.id as i64))
}

/// Un profil d'un compte Deezer Famille (ou le compte lui-même, pour un compte solo).
#[derive(Debug, Clone, uniffi::Record)]
pub struct Profile {
    pub id: u64,
    pub name: String,
    pub picture_url: Option<String>,
    /// Profil enfant (Deezer Kids).
    pub kid: bool,
    /// Titulaire du compte.
    pub main: bool,
    /// Profil ouvert en ce moment.
    pub current: bool,
}

impl From<dz_api::Profile> for Profile {
    fn from(p: dz_api::Profile) -> Self {
        Self { id: p.id, name: p.name, picture_url: p.picture_url, kid: p.kid, main: p.main, current: p.current }
    }
}

/// « Mon mois » : récap mensuel officiel de Deezer (My Deezer Month).
#[derive(Debug, Clone, uniffi::Record)]
pub struct MonthStats {
    pub year: u32,
    pub month: u32,
    pub minutes: u32,
    pub average_minutes: u32,
    pub previous_minutes: Option<u32>,
    pub streams: u32,
    pub tracks: u32,
    pub artists: u32,
    pub discovered: u32,
    pub top_artists: Vec<StatArtist>,
    pub top_tracks: Vec<StatTrack>,
    pub top_genres: Vec<StatGenre>,
    /// Artistes écoutés pour la première fois ce mois-là (souvent aucun).
    pub new_artists: Vec<StatNewArtist>,
    pub fan: Option<StatFan>,
    /// « morning », « afternoon », « evening » ou « night ».
    pub period: Option<String>,
    /// Mois disponibles, du plus récent au plus ancien.
    pub months: Vec<StatMonth>,
}

/// Un style du Flow (voir `dz_api::FlowStyle`).
#[derive(Debug, Clone, uniffi::Record)]
pub struct FlowStyle {
    pub id: String,
    pub title: String,
    pub artists: Vec<String>,
    pub pictures: Vec<String>,
    pub enabled: bool,
    pub edited: bool,
}

impl From<dz_api::FlowStyle> for FlowStyle {
    fn from(s: dz_api::FlowStyle) -> Self {
        Self { id: s.id, title: s.title, artists: s.artists, pictures: s.pictures, enabled: s.enabled, edited: s.edited }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FlowStyles {
    pub included: Vec<FlowStyle>,
    pub others: Vec<FlowStyle>,
    pub more: bool,
}

/// Un titre ou un artiste refusé (voir `dz_api::Refused`).
#[derive(Debug, Clone, uniffi::Record)]
pub struct Refused {
    pub id: i64,
    pub title: String,
    pub subtitle: String,
    pub picture: Option<String>,
}

impl From<dz_api::Refused> for Refused {
    fn from(r: dz_api::Refused) -> Self {
        Self { id: r.id, title: r.title, subtitle: r.subtitle, picture: r.picture }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct RefusedList {
    pub tracks: Vec<Refused>,
    pub artists: Vec<Refused>,
}

/// Pochette à remplacer dans une page (voir `check_covers`).
#[derive(Debug, Clone, uniffi::Record)]
pub struct CoverFix {
    pub id: i64,
    pub cover_url: String,
}

/// Une écoute de l'historique officiel de Deezer (celles qui comptent dans les statistiques).
#[derive(Debug, Clone, uniffi::Record)]
pub struct RecentListen {
    pub track_id: i64,
    pub title: String,
    pub artist: String,
    pub cover_url: Option<String>,
    /// Début de l'écoute (secondes Unix).
    pub listened_at: u64,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct StatMonth {
    pub year: u32,
    pub month: u32,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct StatArtist {
    pub id: u64,
    pub name: String,
    pub picture_url: Option<String>,
    pub minutes: u32,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct StatTrack {
    pub id: i64,
    pub title: String,
    pub artist: String,
    pub album_id: u64,
    pub cover_url: Option<String>,
    pub streams: u32,
    pub minutes: u32,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct StatNewArtist {
    pub id: u64,
    pub name: String,
    pub picture_url: Option<String>,
    pub minutes: u32,
    /// Jour de la découverte, « 2026-10-01 ».
    pub date: String,
}

/// Place parmi les fans de l'artiste le plus écouté du mois.
#[derive(Debug, Clone, uniffi::Record)]
pub struct StatFan {
    pub id: u64,
    pub name: String,
    pub picture_url: Option<String>,
    pub rank: u32,
    pub fans: u32,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct StatGenre {
    pub name: String,
    pub minutes: u32,
}

/// Export des données du compte chez Deezer (voir `dz_api::ExportState`).
#[derive(Debug, Clone, uniffi::Record)]
pub struct ExportState {
    pub requested: bool,
    pub available: bool,
}

/// Stats « depuis le début », une année ou toutes (voir `dz_api::HistoryStats`).
#[derive(Debug, Clone, uniffi::Record)]
pub struct HistoryStats {
    /// Dernier import d'un fichier (secondes Unix).
    pub imported: u64,
    /// Place prise sur l'iPhone, en octets.
    pub size: u64,
    pub years: Vec<u32>,
    pub by_year: Vec<u32>,
    pub by_month: Vec<u32>,
    pub by_weekday: Vec<u32>,
    pub by_hour: Vec<u32>,
    /// 0 sans écoute, 1 à 4 du moins au plus écouté, 5 hors du fichier. Vide sans année choisie.
    pub days: Vec<u8>,
    /// Dates : l'heure affichée, comptée comme en UTC.
    pub first: u64,
    pub last: u64,
    pub plays: u32,
    pub minutes: u32,
    pub untimed: u32,
    pub tracks: u32,
    pub artists: u32,
    pub albums: u32,
    pub discovered: u32,
    pub listened_days: u32,
    /// Moyenne par jour de la période, en minutes, jours sans écoute compris.
    pub minutes_per_day: u32,
    pub streak: u32,
    pub best_day: u64,
    pub best_day_value: u32,
    pub top_artists: Vec<HistoryTop>,
    pub top_tracks: Vec<HistoryTop>,
    pub top_albums: Vec<HistoryTop>,
}

/// Heure locale : `offset` secondes de plus que l'heure universelle, à partir de `from` (secondes Unix).
#[derive(Debug, Clone, uniffi::Record)]
pub struct ZoneShift {
    pub from: u64,
    pub offset: i32,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct HistoryTop {
    pub title: String,
    pub artist: String,
    pub isrc: String,
    pub plays: u32,
    pub minutes: u32,
    pub since: u64,
}

/// Image et page d'une ligne (`id` : album, ou artiste).
#[derive(Debug, Clone, uniffi::Record)]
pub struct HistoryLink {
    pub id: u64,
    pub picture_url: Option<String>,
}

impl From<dz_api::HistoryTop> for HistoryTop {
    fn from(t: dz_api::HistoryTop) -> Self {
        Self { title: t.title, artist: t.artist, isrc: t.isrc, plays: t.plays, minutes: t.minutes, since: t.since }
    }
}

impl From<dz_api::HistoryStats> for HistoryStats {
    fn from(s: dz_api::HistoryStats) -> Self {
        let tops = |list: Vec<dz_api::HistoryTop>| list.into_iter().map(HistoryTop::from).collect();
        Self {
            imported: 0, // lus sur le fichier, voir `Core::history_stats`
            size: 0,
            years: s.years,
            by_year: s.by_year,
            by_month: s.by_month,
            by_weekday: s.by_weekday,
            by_hour: s.by_hour,
            days: s.days,
            first: s.first,
            last: s.last,
            plays: s.plays,
            minutes: s.minutes,
            untimed: s.untimed,
            tracks: s.tracks,
            artists: s.artists,
            albums: s.albums,
            discovered: s.discovered,
            listened_days: s.listened_days,
            minutes_per_day: s.minutes_per_day,
            streak: s.streak,
            best_day: s.best_day,
            best_day_value: s.best_day_value,
            top_artists: tops(s.top_artists),
            top_tracks: tops(s.top_tracks),
            top_albums: tops(s.top_albums),
        }
    }
}

/// Offre du compte et famille à laquelle il est rattaché (Réglages › Compte Deezer).
#[derive(Debug, Clone, uniffi::Record)]
pub struct AccountInfo {
    /// « Deezer Famille », « Deezer Premium »… écrit par Deezer.
    pub offer: Option<String>,
    /// Compte personnel rattaché à une famille : prénom du titulaire.
    pub family_owner: Option<String>,
    /// Playlist des titres aimés sur Deezer (0 : inconnue), pour copier son lien.
    pub loved_playlist_id: u64,
}

/// « Mon année » : un chiffre du récap annuel, avec les mots de Deezer.
#[derive(Debug, Clone, uniffi::Record)]
pub struct YearFigure {
    pub label: String,
    pub value: String,
    pub note: Option<String>,
}

/// Une ligne du récap annuel : titre, artiste, album ou moment de l'année.
#[derive(Debug, Clone, uniffi::Record)]
pub struct YearItem {
    pub label: String,
    pub title: String,
    pub subtitle: String,
    pub detail: String,
    pub picture_url: Option<String>,
}

/// Artiste n°1 de l'année, avec son album et son titre les plus écoutés.
#[derive(Debug, Clone, uniffi::Record)]
pub struct YearTopArtist {
    pub artist: YearItem,
    pub album: Option<YearItem>,
    pub track: Option<YearItem>,
}

/// « Mon année » : récap annuel officiel de Deezer (My Deezer Year), textes déjà rédigés par Deezer.
#[derive(Debug, Clone, uniffi::Record)]
pub struct YearStats {
    pub year: u32,
    /// Minutes d'écoute (0 : inconnues), affichées aussi en heures.
    pub minutes: u32,
    pub minutes_note: Option<String>,
    /// « Top 4% des streamers sur Deezer ».
    pub rank: Option<String>,
    pub figures: Vec<YearFigure>,
    pub habits: Vec<YearFigure>,
    /// En-tête du calendrier (jours d'écoute, jour record).
    pub calendar: Option<YearFigure>,
    /// Chaque jour depuis le 1er janvier : 0 sans écoute, 1 avec, 2 jour record, 3 pas encore compté.
    pub days: Vec<u8>,
    pub month_names: Vec<String>,
    pub top_artist: Option<YearTopArtist>,
    pub top_artists: Vec<YearItem>,
    pub top_tracks: Vec<YearItem>,
    pub top_albums: Vec<YearItem>,
    pub moments: Vec<YearItem>,
    pub genres_title: Option<String>,
    pub genres: Vec<String>,
    pub top_genre: Option<String>,
}

impl From<dz_api::YearStats> for YearStats {
    fn from(s: dz_api::YearStats) -> Self {
        let figure = |f: dz_api::YearFigure| YearFigure { label: f.label, value: f.value, note: f.note };
        let figures = |v: Vec<dz_api::YearFigure>| v.into_iter().map(figure).collect();
        let item = |i: dz_api::YearItem| YearItem { label: i.label, title: i.title, subtitle: i.subtitle, detail: i.detail, picture_url: i.picture_url };
        let items = |v: Vec<dz_api::YearItem>| v.into_iter().map(item).collect();
        Self {
            year: s.year,
            minutes: s.minutes,
            minutes_note: s.minutes_note,
            rank: s.rank,
            figures: figures(s.figures),
            habits: figures(s.habits),
            calendar: s.calendar.map(figure),
            days: s.days,
            month_names: s.month_names,
            top_artist: s.top_artist.map(|t| YearTopArtist { artist: item(t.artist), album: t.album.map(item), track: t.track.map(item) }),
            top_artists: items(s.top_artists),
            top_tracks: items(s.top_tracks),
            top_albums: items(s.top_albums),
            moments: items(s.moments),
            genres_title: s.genres_title,
            genres: s.genres,
            top_genre: s.top_genre,
        }
    }
}

impl From<dz_api::MonthStats> for MonthStats {
    fn from(s: dz_api::MonthStats) -> Self {
        Self {
            year: s.year,
            month: s.month,
            minutes: s.minutes,
            average_minutes: s.average_minutes,
            previous_minutes: s.previous_minutes,
            streams: s.streams,
            tracks: s.tracks,
            artists: s.artists,
            discovered: s.discovered,
            top_artists: s.top_artists.into_iter().map(|a| StatArtist { id: a.id, name: a.name, picture_url: a.picture_url, minutes: a.minutes }).collect(),
            top_tracks: s
                .top_tracks
                .into_iter()
                .map(|t| StatTrack { id: t.id, title: t.title, artist: t.artist, album_id: t.album_id, cover_url: t.cover_url, streams: t.streams, minutes: t.minutes })
                .collect(),
            top_genres: s.top_genres.into_iter().map(|g| StatGenre { name: g.name, minutes: g.minutes }).collect(),
            new_artists: s
                .new_artists
                .into_iter()
                .map(|a| StatNewArtist { id: a.id, name: a.name, picture_url: a.picture_url, minutes: a.minutes, date: a.date })
                .collect(),
            fan: s.fan.map(|f| StatFan { id: f.id, name: f.name, picture_url: f.picture_url, rank: f.rank, fans: f.fans }),
            period: s.period,
            months: s.months.into_iter().map(|(year, month)| StatMonth { year, month }).collect(),
        }
    }
}

/// Un artiste crédité sur un titre (principal ou feat).
#[derive(Debug, Clone, uniffi::Record)]
pub struct ArtistRef {
    pub id: u64,
    pub name: String,
}

/// Musique reconnue au micro ; `track` : le titre chez Deezer, s'il y est.
#[derive(Debug, Clone, uniffi::Record)]
pub struct Recognized {
    pub title: String,
    pub artist: String,
    pub track: Option<Track>,
}

/// Ce que l'interface affiche d'un titre. Le reste (jeton, remplacements) reste dans Rust.
#[derive(Debug, Clone, uniffi::Record)]
pub struct Track {
    pub id: i64,
    pub title: String,
    pub artist: String,
    pub album: String,
    pub duration_s: u64,
    pub cover_url: Option<String>,
    pub quality: Option<String>,
    pub artist_id: u64,
    pub album_id: u64,
    /// Ajout aux titres aimés (secondes Unix), pour le tri.
    pub added_at: Option<u64>,
    /// Sortie « AAAA-MM-JJ », pour le tri.
    pub release_date: Option<String>,
    /// Tous les artistes crédités, dans l'ordre de Deezer (pour « Aller à l'artiste » sur un feat).
    pub artists: Vec<ArtistRef>,
    /// Pas lisible sur Deezer : titre pas encore sorti (album en prévente, seuls certains titres sont déjà là) ou retiré,
    /// sans titre de remplacement. L'app le grise et ne le lance pas.
    #[uniffi(default = false)]
    pub unavailable: bool,
    /// Numéro du CD dans son album (0 : inconnu), pour séparer les CD sur la page d'un album.
    #[uniffi(default = 0)]
    pub disk: u32,
    /// Paroles explicites (réglage « Contenu explicite »).
    #[uniffi(default = false)]
    pub explicit: bool,
}

impl From<&TrackInfo> for Track {
    fn from(t: &TrackInfo) -> Self {
        Self {
            id: t.id,
            title: t.title.clone(),
            // Avec les feats quand Deezer les donne, comme sur le bureau.
            artist: if t.artists.len() > 1 { t.artists.iter().map(|a| a.name.as_str()).collect::<Vec<_>>().join(", ") } else { t.artist.clone() },
            album: t.album.clone(),
            duration_s: t.duration_s,
            cover_url: t.cover_url.clone(),
            quality: t.quality.clone(),
            artist_id: t.artist_id,
            album_id: t.album_id,
            added_at: t.added_at,
            release_date: t.release_date.clone(),
            artists: t.artists.iter().filter(|a| a.id != 0).map(|a| ArtistRef { id: a.id, name: a.name.clone() }).collect(),
            unavailable: t.restricted && t.fallback_id.is_none(),
            disk: t.disk,
            explicit: t.explicit,
        }
    }
}

/// Titre gardé par l'app (dernière écoute) : assez pour l'afficher ; de quoi le lire est redemandé à Deezer à son tour.
impl From<Track> for TrackInfo {
    fn from(t: Track) -> Self {
        Self {
            id: t.id,
            title: t.title,
            artist: t.artist,
            album: t.album,
            duration_s: t.duration_s,
            cover_url: t.cover_url,
            track_token: None,
            quality: None,
            added_at: t.added_at,
            release_date: t.release_date,
            fallback_id: None,
            restricted: false,
            artist_id: t.artist_id,
            album_id: t.album_id,
            artists: t.artists.into_iter().map(|a| dz_api::ArtistRef { id: a.id, name: a.name }).collect(),
            full_artists: false,
            disk: t.disk,
            explicit: t.explicit,
        }
    }
}

fn tracks(list: &[TrackInfo]) -> Vec<Track> {
    list.iter().map(Track::from).collect()
}

/// Playlist, album, artiste, mix ou genre.
#[derive(Debug, Clone, Serialize, Deserialize, uniffi::Record)]
pub struct Card {
    /// "playlist" | "album" | "artist" | "mix" | "page" ...
    pub kind: String,
    pub id: u64,
    pub title: String,
    pub subtitle: String,
    pub cover_url: Option<String>,
    /// Playlist créée par l'utilisateur.
    pub owned: bool,
    /// Identifiant texte des éléments sans identifiant numérique (mixes, pages de genre).
    pub key: String,
    /// Paroles explicites : seulement pour la dernière sortie d'un artiste.
    #[serde(default)]
    #[uniffi(default = false)]
    pub explicit: bool,
}

impl From<ApiCard> for Card {
    fn from(c: ApiCard) -> Self {
        Self { kind: c.kind.to_owned(), id: c.id, title: c.title, subtitle: c.subtitle, cover_url: c.cover_url, owned: c.owned, key: c.key, explicit: c.explicit }
    }
}

fn cards(list: Vec<ApiCard>) -> Vec<Card> {
    list.into_iter().map(Card::from).collect()
}

#[derive(Debug, Clone, Serialize, Deserialize, uniffi::Record)]
/// Rangée de l'accueil (« Section » est déjà un type SwiftUI).
pub struct Shelf {
    pub kind: String,
    pub title: String,
    pub items: Vec<Card>,
}

/// Page d'un genre : son titre et ses rangées.
#[derive(Debug, Clone, uniffi::Record)]
pub struct GenreContent {
    pub title: String,
    pub shelves: Vec<Shelf>,
}

#[derive(Debug, Clone, uniffi::Record)]
/// Page d'une playlist, d'un album, d'un artiste ou d'un mix (« Collection » est déjà un type Swift).
pub struct Detail {
    pub kind: String,
    pub id: u64,
    pub owned: bool,
    pub title: String,
    pub subtitle: String,
    pub cover_url: Option<String>,
    pub tracks: Vec<Track>,
    /// Discographie (page artiste).
    pub albums: Vec<Card>,
    pub latest: Option<Card>,
    pub related: Vec<Card>,
    /// Albums d'autres artistes où il est en featuring (page artiste).
    #[uniffi(default = [])]
    pub appears_on: Vec<Card>,
    /// Copie hors ligne (Deezer injoignable) : seuls les titres déjà sur le téléphone. À ne jamais réenregistrer
    /// comme collection téléchargée, sinon les titres manquants en disparaîtraient.
    #[uniffi(default = false)]
    pub offline: bool,
    /// Playlist publique sur Deezer : son lien peut être partagé (les siennes, privées, non).
    #[uniffi(default = false)]
    pub is_public: bool,
    /// Date de sortie « AAAA-MM-JJ » (album), affichée dans l'en-tête ; pas dans la copie hors ligne.
    #[uniffi(default = None)]
    pub release_date: Option<String>,
    /// Artistes principaux (album) : leur nom mène à leur page ; pas dans la copie hors ligne.
    #[uniffi(default = [])]
    pub artists: Vec<Card>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct SearchResults {
    pub tracks: Vec<Track>,
    pub albums: Vec<Card>,
    pub artists: Vec<Card>,
    pub playlists: Vec<Card>,
    /// L'artiste cherché, s'il y en a un (voir `dz_api::SearchResults`).
    pub top_artist: Option<Card>,
    /// Sa dernière sortie, si elle est arrivée avant les résultats ; sinon `artist_latest` la donne dès son arrivée.
    pub latest: Option<Card>,
    /// Podcasts, montrés seulement si l'option Podcasts est allumée.
    #[uniffi(default = [])]
    pub podcasts: Vec<Card>,
}

/// Page d'un podcast : sa carte, sa description, s'il est suivi, et une page de ses épisodes (du plus récent au plus
/// ancien). Un épisode est un `Track` (voir `dz_api::EPISODE_BASE`).
#[derive(Debug, Clone, uniffi::Record)]
pub struct PodcastPage {
    pub card: Card,
    pub description: String,
    pub favorite: bool,
    pub episodes: Vec<Track>,
    /// Nombre total d'épisodes (les suivants se demandent avec `start`).
    pub total: u32,
}

/// Position où reprendre un épisode (numéro décalé, en ms).
#[derive(Debug, Clone, uniffi::Record)]
pub struct EpisodePosition {
    pub id: i64,
    pub ms: u64,
}

/// Où en est un épisode, avec sa date et son envoi à Deezer (voir `dz_api::EpisodeMark`).
#[derive(Debug, Clone, uniffi::Record)]
pub struct EpisodeMark {
    pub id: i64,
    pub ms: i64,
    pub at: u64,
    pub sent: bool,
}

/// Une ligne de paroles ; `ms` = instant d'affichage (0 si les paroles ne sont pas synchronisées).
#[derive(Debug, Clone, uniffi::Record)]
pub struct LyricLine {
    pub ms: u64,
    pub text: String,
}

/// Titre, artiste et album écrits dans un MP3 (pour préremplir l'import).
#[derive(Debug, Clone, uniffi::Record)]
pub struct Mp3Tags {
    pub title: Option<String>,
    pub artist: Option<String>,
    pub album: Option<String>,
    /// Pochette rangée dans le fichier (JPEG ou PNG).
    pub cover: Option<Vec<u8>>,
}

/// Paroles d'un titre, et d'où elles viennent (`source`).
#[derive(Debug, Clone, uniffi::Record)]
pub struct Lyrics {
    pub synced: bool,
    pub lines: Vec<LyricLine>,
    pub copyright: String,
    /// « deezer », « lrclib » ou « genius » (les noms de `Player.LyricsSource`).
    pub source: String,
}

impl From<dz_api::Lyrics> for Lyrics {
    fn from(l: dz_api::Lyrics) -> Self {
        Self {
            synced: l.synced,
            lines: l.lines.into_iter().map(|x| LyricLine { ms: x.ms, text: x.text }).collect(),
            copyright: l.copyright,
            source: l.source.into(),
        }
    }
}

/// Qualité audio demandée (Deezer se rabat sur la meilleure disponible pour le compte).
#[derive(Debug, Clone, Copy, uniffi::Enum)]
pub enum AudioQuality {
    Flac,
    Mp3High,
    Mp3Low,
}

impl From<AudioQuality> for Quality {
    fn from(quality: AudioQuality) -> Self {
        match quality {
            AudioQuality::Flac => Quality::Flac,
            AudioQuality::Mp3High => Quality::Mp3320,
            AudioQuality::Mp3Low => Quality::Mp3128,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DownloadState {
    Queued,
    Downloading,
    Complete,
    Failed,
    Cancelled,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct DownloadUpdate {
    pub id: i64,
    pub state: DownloadState,
    pub progress: f64,
    pub error: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct PreparedDownload {
    pub id: i64,
    pub url: String,
    /// Qualité demandée pour ce téléchargement (« FLAC », « MP3 320 », « MP3 128 ») : celle du moment où il est préparé.
    /// Vide si l'abonnement ne la donne pas.
    pub quality: String,
}

/// Titre téléchargé dans une autre qualité que celle choisie pour les téléchargements, et la place qu'il prend.
#[derive(Debug, Clone, uniffi::Record)]
pub struct QualityChange {
    pub track: Track,
    pub bytes: u64,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct DownloadCollection {
    pub key: String,
    pub kind: String,
    pub id: u64,
    pub owned: bool,
    pub title: String,
    pub subtitle: String,
    pub cover_url: Option<String>,
    pub downloaded: u32,
    pub total: u32,
}

/// Une ligne de crédits : un rôle (composition, production…) et les personnes.
#[derive(Debug, Clone, uniffi::Record)]
pub struct CreditRole {
    pub role: String,
    pub names: Vec<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct Credits {
    pub roles: Vec<CreditRole>,
    /// Label et date de sortie, quand Deezer les donne.
    pub label: Option<String>,
    pub release_date: Option<String>,
}

#[derive(Debug, Clone, Copy, uniffi::Enum)]
pub enum Repeat {
    Off,
    All,
    One,
}

/// MP3 supprimé : playlists d'où il est parti ; `everywhere` faux : il est peut-être encore dans une playlist ou les titres aimés.
#[derive(Debug, Clone, uniffi::Record)]
pub struct Mp3Deleted {
    pub playlists: Vec<u64>,
    pub everywhere: bool,
}

/// État de lecture lu directement dans les atomiques du moteur : aucune allocation.
#[derive(Debug, Clone, Copy, uniffi::Record)]
pub struct Status {
    pub playing: bool,
    pub position_ms: u64,
    pub duration_ms: u64,
}

#[derive(Debug, Clone, uniffi::Enum)]
pub enum Event {
    /// Nouveau titre en cours (envoyé dès que l'adresse du flux est obtenue, puis quand il devient audible).
    Track { track: Track },
    /// Le titre demandé par l'utilisateur est audible : fin du chargement.
    Started,
    /// Lecture/pause, saut dans le titre, changement de titre ou position qui dérive : jamais à chaque seconde.
    State { status: Status },
    Error { message: String },
    /// Deezer a refusé la session pendant la lecture (ARL expiré ou révoqué) : l'app revient à l'écran de connexion,
    /// comme quand une page le découvre. Avant, la lecture seule n'affichait qu'une bulle « arl invalide ou expiré ».
    SessionExpired,
    /// Lecture arrêtée (fin de file).
    Stopped,
    /// Titre fermé, file vidée.
    Closed,
    /// Nouvelle file complète.
    Queue { tracks: Vec<Track>, index: u32 },
    /// Seul le titre en cours a changé dans la file.
    QueueIndex { index: u32 },
    /// Petites modifications : seuls les titres concernés voyagent.
    QueueInsert { at: u32, tracks: Vec<Track>, index: u32 },
    QueueRemove { at: u32, index: u32 },
    QueueMove { from: u32, to: u32, index: u32 },
    /// Un seul titre de la file a changé (artistes complétés, pochette réparée).
    QueueUpdate { track: Track },
    DownloadsChanged,
    /// Deezer a reçu au moins une écoute : « Écouté récemment » et les dernières écoutes ont changé.
    Listened,
    /// Envoi d'un MP3 sur le compte : octets partis, à chaque pour cent (voir `personal_upload`).
    Upload { sent: u64, total: u64 },
}

/// Implémenté en Swift. Appelé depuis un thread Rust : Swift le renvoie lui-même au thread principal.
#[uniffi::export(callback_interface)]
pub trait Listener: Send + Sync {
    fn on_event(&self, event: Event);
}

/// Fiches de titres connues, les plus anciennes oubliées en premier. Avant, tout le cache était vidé d'un coup au-delà
/// de la limite : la page ouverte (titres aimés de plusieurs milliers de titres…) renvoyait alors « titre inconnu ».
#[derive(Default)]
struct TrackCache {
    tracks: HashMap<i64, (TrackInfo, u64)>,
    order: BTreeMap<u64, i64>,
    next: u64,
}

impl TrackCache {
    fn get(&self, id: &i64) -> Option<&TrackInfo> {
        self.tracks.get(id).map(|(info, _)| info)
    }

    #[cfg(test)]
    fn contains_key(&self, id: &i64) -> bool {
        self.tracks.contains_key(id)
    }

    fn insert(&mut self, info: TrackInfo) {
        let stamp = self.next;
        self.next += 1;
        let id = info.id; // sans copier la fiche (des milliers à chaque file reçue)
        if let Some((_, old)) = self.tracks.insert(id, (info, stamp)) {
            self.order.remove(&old);
        }
        self.order.insert(stamp, id);
    }

    fn evict(&mut self, keep: usize) {
        while self.tracks.len() > keep {
            let Some((_, id)) = self.order.pop_first() else { break };
            self.tracks.remove(&id);
        }
    }

    fn clear(&mut self) {
        *self = Self::default();
    }
}

type Known = Arc<Mutex<TrackCache>>;

/// Titre lancé par l'utilisateur, en attente de son : le lecteur l'annonce deux fois (flux obtenu, puis son audible) ;
/// la seconde annonce donne le signal `Started` à l'interface.
#[derive(Default)]
struct PendingStart {
    waiting: bool,
    tracks_seen: u8,
}

type SharedStart = Arc<Mutex<PendingStart>>;

#[derive(uniffi::Object)]
pub struct Core {
    rt: Runtime,
    api: Arc<DeezerClient>,
    player: PlayerHandle,
    known: Known,
    start: SharedStart,
    /// Demande de renvoyer l'état réel à Swift au prochain tour, même s'il n'a pas changé (voir `refresh_state`).
    force_state: Arc<AtomicBool>,
    /// Vitesse de lecture (`f32` en bits), voir `set_rate`.
    rate: Arc<AtomicU32>,
    /// Dossier Caches de l'app : dernière copie de l'accueil et de la bibliothèque, affichée dès le lancement.
    cache_dir: PathBuf,
    /// Écoutes importées (un fichier par profil), à côté des téléchargements.
    history_dir: PathBuf,
    offline: OfflineStore,
    download_quality: Arc<RwLock<Quality>>,
    /// Pour prévenir Swift en dehors des événements du lecteur (pochettes réparées après l'ouverture de la session).
    listener: Arc<dyn Listener>,
    /// Dernier compte ou profil ouvert connu (voir `loved_owner`).
    last_user: AtomicU64,
    /// Numéro de la dernière demande de lecture (voir `new_play` / `still_wanted`).
    play_gen: AtomicU64,
    /// Demande de lecture encore en attente de Deezer pendant laquelle une pause a été demandée (voir `launch`).
    paused_play: AtomicU64,
    /// Dernière sortie de l'artiste cherché, demandée pendant la recherche (voir `search`).
    latest: LatestSlot,
    /// Arrêt demandé de l'envoi d'un MP3 (voir `cancel_personal_upload`).
    stop_upload: Mutex<Arc<tokio::sync::Notify>>,
}

type LatestCell = Arc<tokio::sync::OnceCell<Option<ApiCard>>>;
type LatestSlot = Arc<Mutex<Option<(u64, Instant, LatestCell)>>>;

/// Écoutes importées pour ce profil. Lancée sans réseau, l'app ne connaît pas encore un compte sans profils (0) : son
/// fichier est alors le seul.
fn history_file(dir: &std::path::Path, user: u64) -> Option<PathBuf> {
    if user != 0 {
        return Some(dir.join(format!("{user}.json")));
    }
    let mut files = std::fs::read_dir(dir).ok()?.flatten().map(|f| f.path()).filter(|p| p.extension().is_some_and(|e| e == "json"));
    files.next().filter(|_| files.next().is_none())
}

/// La demande de cet artiste, en route ou arrivée : partagée, donc envoyée une seule fois tant que le même artiste est
/// cherché (10 min au plus). Avant, chaque lettre ajoutée à son nom la refaisait.
fn latest_cell(slot: &LatestSlot, id: u64) -> LatestCell {
    let mut slot = slot.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    if let Some((_, _, cell)) = slot.as_ref().filter(|(artist, at, _)| *artist == id && at.elapsed() < Duration::from_secs(600)) {
        return cell.clone();
    }
    let cell = LatestCell::default();
    *slot = Some((id, Instant::now(), cell.clone()));
    cell
}

/// Sa dernière sortie, si elle est déjà arrivée.
fn latest_ready(slot: &LatestSlot, id: u64) -> Option<ApiCard> {
    let slot = slot.lock().ok()?;
    slot.as_ref().filter(|(artist, ..)| *artist == id)?.2.get()?.clone()
}

#[uniffi::export]
impl Core {
    /// À créer une seule fois, après la configuration de `AVAudioSession`.
    /// `cache_dir` : dossier Caches de l'app (iOS peut le vider : ce n'est qu'une copie pour afficher plus vite).
    /// `download_dir` : stockage persistant des titres et pochettes téléchargés.
    #[uniffi::constructor]
    pub fn new(listener: Box<dyn Listener>, cache_dir: String, download_dir: String) -> Result<Arc<Self>, CoreError> {
        let cache_dir = PathBuf::from(cache_dir);
        let _ = std::fs::create_dir_all(&cache_dir);
        let download_dir = PathBuf::from(download_dir);
        let history_dir = download_dir.with_file_name("history");
        let offline = OfflineStore::open(download_dir).map_err(|e| CoreError::Api(e.to_string()))?;
        // Peu de threads : 2 pour le réseau et le lecteur, 4 au maximum pour les tâches bloquantes (512 par défaut).
        let rt = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .max_blocking_threads(4)
            .thread_keep_alive(Duration::from_secs(10))
            .thread_name("dz-core")
            .enable_all()
            .build()
            .map_err(|e| CoreError::Api(e.to_string()))?;
        let api = Arc::new(DeezerClient::new()?);
        // Pochettes supprimées chez Deezer et déjà remplacées : gardées d'un lancement à l'autre (dans les Caches :
        // si iOS les vide, une pochette est simplement réparée de nouveau à sa prochaine lecture).
        // Ancien fichier oublié : il pouvait donner à tous les titres d'un album retiré la pochette de l'un d'eux.
        let _ = std::fs::remove_file(cache_dir.join("cover-fixes.json"));
        api.use_cover_fixes_file(cache_dir.join("covers.json"));
        let (ev_tx, mut ev_rx) = tokio::sync::mpsc::unbounded_channel();
        let player = {
            let _guard = rt.enter();
            spawn_player(api.clone(), Some(Arc::new(|id| Some(dz_decrypt::decryptor(id)))), Some(offline.clone()), ev_tx)
        };
        // Titres téléchargés : pas recopiés ici au lancement (un contrôle de pochette sur le disque par titre, sur le fil
        // principal) ; les recherches de fiches se rabattent déjà sur le stockage hors ligne (`lookup`, `play_by_id`…).
        let known: Known = Arc::default();
        let start: SharedStart = Arc::default();
        let listener: Arc<dyn Listener> = Arc::from(listener);
        let download_quality = Arc::new(RwLock::new(Quality::Flac));
        let saved_listener = listener.clone();
        offline.on_cover_saved(move || saved_listener.on_event(Event::DownloadsChanged));
        let cover_listener = listener.clone();
        let cover_store = offline.clone();
        let cover_api = api.clone();
        rt.spawn(async move {
            // Seulement si des pochettes ont changé : sinon l'interface relisait toutes les listes pour rien.
            if dz_offline::repair_covers(cover_api, cover_store).await {
                cover_listener.on_event(Event::DownloadsChanged);
            }
        });

        // Événements du lecteur -> Swift.
        let l = listener.clone();
        let k = known.clone();
        let d = start.clone();
        // `changed` est notifié à chaque tour du lecteur (au moins une fois par seconde) : on ne renvoie à Swift
        // que ce qu'il ne peut pas deviner. Écran verrouillé, le thread principal n'est donc pas réveillé chaque seconde.
        let changed = player.changed.clone();
        let shared = player.shared.clone();
        let force_state = Arc::new(AtomicBool::new(false));
        let force = force_state.clone();
        let rate = Arc::new(AtomicU32::new(1f32.to_bits()));
        let speed = rate.clone();
        rt.spawn(async move {
            let mut last: Option<(Status, i64, Instant)> = None;
            let notified = changed.notified();
            tokio::pin!(notified);
            notified.as_mut().enable(); // inscrit avant d'attendre : aucune notification perdue entre deux tours
            loop {
                // Les événements d'abord, puis l'état qui les suit. Avant, deux tâches séparées : l'état du titre suivant (0:00)
                // passait souvent avant l'annonce du changement, et un épisode de podcast fini n'était pas marqué écouté.
                let ev = tokio::select! {
                    biased;
                    ev = ev_rx.recv() => match ev {
                        Some(ev) => ev,
                        None => return,
                    },
                    _ = notified.as_mut() => {
                        notified.set(changed.notified());
                        notified.as_mut().enable();
                        let now = Status {
                            playing: shared.playing.load(Ordering::Relaxed),
                            position_ms: shared.position_now(f32::from_bits(speed.load(Ordering::Relaxed))),
                            duration_ms: shared.duration_ms.load(Ordering::Relaxed),
                        };
                        let id = shared.current_id.load(Ordering::Relaxed);
                        let forced = force.swap(false, Ordering::AcqRel);
                        let send = forced || match last {
                            None => true,
                            Some((s, last_id, at)) => {
                                // À la vitesse de l'épisode. Avant, à la vitesse normale : l'app était réveillée toutes les 2 à 7 s.
                                let elapsed = at.elapsed().as_secs_f32() * 1000.0 * f32::from_bits(speed.load(Ordering::Relaxed));
                                let expected = if s.playing { s.position_ms + elapsed as u64 } else { s.position_ms };
                                s.playing != now.playing
                                    || last_id != id
                                    || s.duration_ms != now.duration_ms
                                    || now.position_ms.abs_diff(expected) > DRIFT_MS
                            }
                        };
                        if send {
                            last = Some((now, id, Instant::now()));
                            l.on_event(Event::State { status: now });
                        }
                        continue;
                    }
                };
                let out = match ev {
                    CoreEvent::Track(t) => {
                        // Le lecteur annonce le titre deux fois : flux obtenu, puis son audible (`TrackStarted`).
                        let mut started = false;
                        if let Ok(mut d) = d.lock() {
                            if d.waiting {
                                d.tracks_seen += 1;
                                if d.tracks_seen >= 2 {
                                    d.waiting = false;
                                    started = true;
                                }
                            }
                        }
                        l.on_event(Event::Track { track: (&t).into() });
                        if started {
                            l.on_event(Event::Started);
                        }
                        continue;
                    }
                    // Fiche complétée ou titre d'avant remis : affichée sans compter comme une annonce (avant, celle du titre
                    // précédent, arrivée juste après un appui, faisait partir `Started` avant que le son soit audible).
                    CoreEvent::TrackUpdated(t) => Event::Track { track: (&t).into() },
                    // Messages techniques traduits ; échec de préparation du titre suivant : rien à dire (réessayé au moment de le jouer).
                    CoreEvent::Error(message) if message == dz_api::DeezerError::InvalidArl.to_string() => Event::SessionExpired,
                    CoreEvent::Error(message) => match friendly_error(&message) {
                        Some(message) => Event::Error { message },
                        None => continue,
                    },
                    CoreEvent::Stopped => Event::Stopped,
                    CoreEvent::Closed => Event::Closed,
                    CoreEvent::Listened => Event::Listened,
                    CoreEvent::Queue { tracks: list, index } => {
                        let out = Event::Queue { tracks: tracks(&list), index: index as u32 };
                        remember(&k, list);
                        out
                    }
                    CoreEvent::QueueIndex(index) => Event::QueueIndex { index: index as u32 },
                    CoreEvent::QueueEdit(QueueEdit::Insert { at, tracks: list, index }) => {
                        let out = Event::QueueInsert { at: at as u32, tracks: tracks(&list), index: index as u32 };
                        remember(&k, list);
                        out
                    }
                    CoreEvent::QueueEdit(QueueEdit::Remove { at, index }) => Event::QueueRemove { at: at as u32, index: index as u32 },
                    CoreEvent::QueueEdit(QueueEdit::Move { from, to, index }) => {
                        Event::QueueMove { from: from as u32, to: to as u32, index: index as u32 }
                    }
                    CoreEvent::QueueEdit(QueueEdit::Update { track, .. }) => {
                        let out = Event::QueueUpdate { track: Track::from(&track) };
                        remember(&k, vec![track]);
                        out
                    }
                };
                l.on_event(out);
            }
        });

        Ok(Arc::new(Self {
            rt, api, player, known, start, force_state, rate, cache_dir, history_dir, offline, download_quality, listener,
            last_user: AtomicU64::new(0),
            play_gen: AtomicU64::new(0),
            paused_play: AtomicU64::new(0),
            latest: LatestSlot::default(),
            stop_upload: Mutex::default(),
        }))
    }

    // --- Compte

    /// Rouvre la session avec l'ARL du trousseau. `false` = afficher l'écran de connexion.
    pub async fn restore_session(&self) -> Result<bool, CoreError> {
        let arl = match keyring::Entry::new(SERVICE, USER).and_then(|e| e.get_password()) {
            Ok(a) => a,
            Err(keyring::Error::NoEntry) => return Ok(false),
            Err(e) => return Err(CoreError::Keychain(e.to_string())),
        };
        self.api.set_arl(&arl)?;
        let api = self.api.clone();
        // ARL refusé = retour à l'écran de connexion ; réseau absent = erreur, l'app reste ouverte sur sa copie locale.
        match self.run(async move { api.init_session().await }).await? {
            Ok(_) => {
                // Session ouverte : les écoutes gardées sans réseau (titres téléchargés) partent maintenant.
                let _ = self.player.send(PlayerCmd::FlushListens { network: false });
                self.repair_lyrics();
                Ok(true)
            }
            Err(dz_api::DeezerError::InvalidArl) => {
                // Session refusée : ces copies ne s'affichent plus au lancement, avant l'écran de connexion.
                self.forget_account_copies();
                Ok(false)
            }
            Err(e) => Err(e.into()),
        }
    }

    /// Efface les copies de l'accueil, de la bibliothèque et des titres aimés (communes à tous les profils) : à la
    /// connexion, au changement de profil et quand la session est refusée, elles appartenaient à un autre compte ou
    /// profil, et s'affichaient au lancement (surtout hors ligne). Rien d'autre n'est touché (écoutes en attente,
    /// téléchargements).
    fn forget_account_copies(&self) {
        // Un chargement encore en route pour le profil (ou compte) d'avant n'écrira plus sa copie (voir `persist`).
        COPIES_GEN.fetch_add(1, Ordering::AcqRel);
        for name in ["home.json", "library-0.json", "library-1.json", "library-2.json", "loved-ids.json", "loved-card.json"] {
            let _ = std::fs::remove_file(self.cache_dir.join(name));
        }
    }

    /// ARL présent dans le trousseau : l'interface peut s'ouvrir tout de suite, sans attendre Deezer.
    pub fn has_saved_login(&self) -> bool {
        keyring::Entry::new(SERVICE, USER).and_then(|e| e.get_password()).is_ok()
    }

    /// Dernier accueil chargé (vide si aucun).
    pub fn cached_home(&self) -> Vec<Shelf> {
        self.restore("home.json").unwrap_or_default()
    }

    /// 0 = playlists, 1 = albums, 2 = artistes.
    pub fn cached_library(&self, tab: u8) -> Vec<Card> {
        self.restore(&format!("library-{tab}.json")).unwrap_or_default()
    }

    pub fn cached_loved_ids(&self) -> Vec<i64> {
        self.restore("loved-ids.json").unwrap_or_default()
    }

    /// Valide l'ARL auprès de Deezer, puis l'enregistre dans le trousseau.
    pub async fn login(&self, arl: String) -> Result<(), CoreError> {
        let arl = arl.trim().to_owned();
        self.api.set_arl(&arl)?;
        let api = self.api.clone();
        self.run(async move { api.init_session().await.map(|_| ()) }).await??;
        keyring::Entry::new(SERVICE, USER)
            .and_then(|e| e.set_password(&arl))
            .map_err(|e| CoreError::Keychain(e.to_string()))?;
        self.forget_account_copies(); // peut-être un autre compte que le précédent
        let _ = self.player.send(PlayerCmd::FlushListens { network: false });
        self.repair_lyrics();
        Ok(())
    }

    /// Toutes les étapes sont faites même si l'une échoue (avant, un échec d'effacement des téléchargements laissait
    /// la session et le trousseau en place) ; la première erreur est renvoyée à la fin.
    pub async fn logout(&self) -> Result<(), CoreError> {
        // Un chargement encore en route (accueil, bibliothèque) n'écrit plus sa copie : la déconnexion attend jusqu'à
        // 7 s (écoutes), il la réécrivait après l'effacement.
        COPIES_GEN.fetch_add(1, Ordering::AcqRel);
        self.new_play(); // un Flow ou un mix encore attendu ne remplit plus la file après la déconnexion
        let mut first_error: Option<CoreError> = None;
        let _ = self.player.send(PlayerCmd::Close);
        // Écoutes du compte : la dernière est terminée (le lecteur a traité l'arrêt), puis tout ce qui attend part à
        // Deezer AVANT l'effacement. Avant, elles étaient effacées sans être envoyées. Quelques secondes au plus : sans
        // réseau, elles sont effacées avec le compte (rien du compte ne reste sur le téléphone).
        let done = Arc::new(tokio::sync::Notify::new());
        if self.player.send(PlayerCmd::Sync(done.clone())).is_ok() {
            let _ = self.run(async move { tokio::time::timeout(std::time::Duration::from_secs(2), done.notified()).await }).await;
        }
        let (api, store) = (self.api.clone(), self.offline.clone());
        let _ = self.run(async move { tokio::time::timeout(std::time::Duration::from_secs(5), dz_core::send_pending_listens(api, store)).await }).await;
        if let Err(e) = self.offline.clear() {
            first_error.get_or_insert(CoreError::Api(e.to_string()));
        }
        // Rien du compte ne reste : fiches de titres en mémoire, copies locales, session, cookies, trousseau.
        if let Ok(mut known) = self.known.lock() {
            known.clear();
        }
        if let Ok(files) = std::fs::read_dir(&self.cache_dir) {
            for path in files.flatten().map(|f| f.path()) {
                if path.extension().is_some_and(|ext| ext == "json" || ext == "tmp") {
                    let _ = std::fs::remove_file(path);
                }
            }
        }
        let _ = std::fs::remove_dir_all(&self.history_dir);
        let api = self.api.clone();
        if let Err(e) = self.run(async move { api.clear_session().await }).await {
            first_error.get_or_insert(e);
        }
        match keyring::Entry::new(SERVICE, USER).and_then(|e| e.delete_credential()) {
            Ok(()) | Err(keyring::Error::NoEntry) => {}
            Err(e) => {
                first_error.get_or_insert(CoreError::Keychain(e.to_string()));
            }
        }
        first_error.map_or(Ok(()), Err)
    }

    // --- Profils (compte Deezer Famille)

    /// Profil à ouvrir à la connexion (celui choisi la dernière fois ; `None` : le titulaire). À appeler avant
    /// `restore_session` / `login`.
    pub fn set_profile(&self, id: Option<u64>) {
        self.api.set_profile(id);
    }

    /// Récap mensuel officiel de Deezer : le mois demandé (`year` et `month`), ou le dernier disponible (0 et 0).
    /// `None` : pas encore de récap.
    pub async fn month_stats(&self, year: u32, month: u32) -> Result<Option<MonthStats>, CoreError> {
        let api = self.api.clone();
        let which = (year > 0 && month > 0).then_some((year, month));
        let s = self.run(async move { api.month_stats(which).await }).await??;
        Ok(s.map(MonthStats::from))
    }

    /// Dernier mois dont le récap mensuel est prêt chez Deezer : une petite requête, sans le récap. `None` : aucun.
    pub async fn latest_month_recap(&self) -> Result<Option<StatMonth>, CoreError> {
        let api = self.api.clone();
        let found = self.run(async move { api.latest_month_recap().await }).await??;
        Ok(found.map(|(year, month)| StatMonth { year, month }))
    }

    /// Récap annuel officiel de Deezer de l'année en cours, rédigé dans la langue `lang` (« fr », « en », « es »).
    /// `None` : pas de récap (Deezer ne le publie qu'en fin d'année ; les années passées ne sont plus servies).
    pub async fn year_stats(&self, lang: String) -> Result<Option<YearStats>, CoreError> {
        let api = self.api.clone();
        let s = self.run(async move { api.year_stats(&lang).await }).await??;
        Ok(s.map(YearStats::from))
    }

    // --- Stats « depuis le début » (export des données du compte)

    pub async fn export_state(&self) -> Result<ExportState, CoreError> {
        let api = self.api.clone();
        let s = self.run(async move { api.export_state().await }).await??;
        Ok(ExportState { requested: s.requested, available: s.available })
    }

    /// Deezer veut un code reçu par mail avant de donner ou de préparer le fichier.
    pub async fn export_needs_code(&self) -> Result<bool, CoreError> {
        let api = self.api.clone();
        Ok(self.run(async move { api.export_needs_code().await }).await??)
    }

    /// Fait envoyer par Deezer, par mail, le code à donner à `verify_export_code`.
    pub async fn send_export_code(&self) -> Result<(), CoreError> {
        let api = self.api.clone();
        Ok(self.run(async move { api.send_export_code().await }).await??)
    }

    pub async fn verify_export_code(&self, code: u32) -> Result<(), CoreError> {
        let api = self.api.clone();
        Ok(self.run(async move { api.verify_export_code(code).await }).await??)
    }

    /// Demande à Deezer de préparer le fichier (plusieurs jours).
    pub async fn request_export(&self) -> Result<(), CoreError> {
        let api = self.api.clone();
        Ok(self.run(async move { api.request_export().await }).await??)
    }

    /// Ajoute les écoutes du fichier à celles déjà gardées, et renvoie le nombre de nouvelles. `path` : fichier choisi à la
    /// main ; `None` : celui que Deezer a préparé, téléchargé ici.
    pub async fn import_history(&self, path: Option<String>) -> Result<u32, CoreError> {
        let copies = COPIES_GEN.load(Ordering::Acquire);
        let (api, dir) = (self.api.clone(), self.history_dir.clone());
        self.run(async move {
            let user = api.ensure_session().await?.user_id;
            let bytes = match path {
                Some(path) => tokio::fs::read(path).await.map_err(|e| CoreError::Api(e.to_string()))?,
                None => api.download_export().await?,
            };
            tokio::task::spawn_blocking(move || {
                let file = dir.join(format!("{user}.json"));
                let mut history = match std::fs::read(&file) {
                    Ok(b) => dz_api::History::from_json(&b).unwrap_or_default(),
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => dz_api::History::default(),
                    // Illisible pour l'instant : rien n'est écrit par-dessus les écoutes déjà gardées.
                    Err(e) => return Err(CoreError::Api(e.to_string())),
                };
                let added = history.import(&bytes)?;
                let json = history.to_json()?;
                // Compte fermé ou profil changé entre-temps : rien n'est écrit.
                if copies != COPIES_GEN.load(Ordering::Acquire) {
                    return Err(CoreError::Api("Profil changé : recommence.".into()));
                }
                let tmp = file.with_extension("tmp");
                std::fs::create_dir_all(&dir)
                    .and_then(|()| std::fs::write(&tmp, json))
                    .and_then(|()| std::fs::rename(&tmp, &file))
                    .map_err(|e| CoreError::Api(e.to_string()))?;
                Ok(added)
            })
            .await
            .map_err(|e| CoreError::Api(e.to_string()))?
        })
        .await?
    }

    /// Stats de l'année `year` (0 : toutes), en minutes ou en écoutes. `None` : aucun fichier importé pour ce profil.
    /// Lu et calculé sur l'iPhone, sans réseau.
    /// `zone` : fuseau de l'iPhone, changements d'heure compris, du plus ancien au plus récent.
    pub async fn history_stats(&self, year: u32, by_time: bool, zone: Vec<ZoneShift>) -> Option<HistoryStats> {
        let (dir, user) = (self.history_dir.clone(), self.loved_owner());
        let zone: Vec<(u64, i32)> = zone.into_iter().map(|z| (z.from, z.offset)).collect();
        let read = self.rt.spawn_blocking(move || {
            let file = history_file(&dir, user)?;
            let stats = dz_api::History::from_json(&std::fs::read(&file).ok()?)?.stats(year, by_time, &zone)?;
            // Réécrit à chaque import, jamais autrement : sa date est celle du dernier.
            let meta = std::fs::metadata(&file).ok()?;
            let imported = meta.modified().ok()?.duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs());
            Some(HistoryStats { imported, size: meta.len(), ..stats.into() })
        });
        read.await.ok().flatten()
    }

    /// Supprime les écoutes importées pour ce profil.
    pub fn delete_history(&self) {
        if let Some(file) = history_file(&self.history_dir, self.loved_owner()) {
            let _ = std::fs::remove_file(file);
        }
    }

    /// Image et page d'une ligne de classement (« artist », « track » ou « album »). `None` : rien de sûr chez Deezer.
    pub async fn history_link(&self, kind: String, title: String, artist: String, isrc: String) -> Result<Option<HistoryLink>, CoreError> {
        let api = self.api.clone();
        let l = self.run(async move { api.history_link(&kind, &title, &artist, &isrc).await }).await??;
        Ok(l.map(|l| HistoryLink { id: l.id, picture_url: l.picture }))
    }

    /// Vérifie les pochettes d'une page, après son affichage : renvoie celles à remplacer.
    pub async fn check_covers(&self, tracks: Vec<Track>) -> Result<Vec<CoverFix>, CoreError> {
        let api = self.api.clone();
        let items: Vec<(i64, String, u64)> = tracks.into_iter().filter_map(|t| Some((t.id, t.cover_url?, t.album_id))).collect();
        let fixes = self.run(async move { api.check_covers(items).await }).await?;
        Ok(fixes.into_iter().map(|(id, cover_url)| CoverFix { id, cover_url }).collect())
    }

    /// Les 5 dernières écoutes de l'historique officiel de Deezer (compte ou profil ouvert).
    pub async fn recent_listens(&self) -> Result<Vec<RecentListen>, CoreError> {
        let api = self.api.clone();
        let list = self.run(async move { api.recent_listens(5).await }).await??;
        Ok(list
            .into_iter()
            .map(|l| RecentListen { track_id: l.track_id, title: l.title, artist: l.artist, cover_url: l.cover_url, listened_at: l.listened_at })
            .collect())
    }

    /// Offre et famille du compte connecté, lues dans la session déjà ouverte (aucune requête). `None` : pas de session.
    pub async fn account_info(&self) -> Option<AccountInfo> {
        let api = self.api.clone();
        let s = self.run(async move { api.session().await }).await.ok()??;
        Some(AccountInfo { offer: s.offer, family_owner: s.family_owner, loved_playlist_id: s.loved_playlist_id })
    }

    /// Profils que l'on peut ouvrir ; compte solo : le compte seul.
    pub async fn profiles(&self) -> Result<Vec<Profile>, CoreError> {
        let api = self.api.clone();
        let list = self.run(async move { api.profiles().await }).await??;
        Ok(list.into_iter().map(Profile::from).collect())
    }

    /// Ouvre le profil `id` (bibliothèque, titres aimés, recommandations deviennent les siens). Refusé : le profil
    /// d'avant reste ouvert et l'erreur l'explique.
    pub async fn switch_profile(&self, id: u64) -> Result<(), CoreError> {
        // Écoutes du profil qui s'en va : l'écoute en cours se termine là (la suite du titre ne compte pour personne) et
        // tout ce qui attend part tant que sa session est ouverte (3 s au plus ; aucune requête s'il n'y a rien). Avant,
        // elles restaient bloquées jusqu'à ce que ce profil soit rouvert, et la déconnexion les effaçait sans les envoyer.
        let ended = Arc::new(tokio::sync::Notify::new());
        if self.player.send(PlayerCmd::EndListen(ended.clone())).is_ok() {
            let _ = self.run(async move { tokio::time::timeout(std::time::Duration::from_secs(1), ended.notified()).await }).await;
        }
        let (api, store) = (self.api.clone(), self.offline.clone());
        let _ = self.run(async move { tokio::time::timeout(std::time::Duration::from_secs(3), dz_core::send_pending_listens(api, store)).await }).await;
        let api = self.api.clone();
        self.run(async move { api.switch_profile(id).await.map(|_| ()) }).await??;
        self.forget_account_copies(); // celles du profil d'avant
        // Écoutes de ce profil gardées sans réseau : elles partent maintenant qu'il est ouvert.
        let _ = self.player.send(PlayerCmd::FlushListens { network: false });
        Ok(())
    }

    // --- Catalogue

    /// `fresh` : relu chez Deezer (actualisation demandée, écoute reçue). Avant, l'accueil gardé 5 min par le cœur revenait
    /// tel quel : tirer pour actualiser ne montrait pas une écoute faite entre-temps.
    pub async fn home(&self, fresh: bool) -> Result<Vec<Shelf>, CoreError> {
        let copies = COPIES_GEN.load(Ordering::Acquire); // voir `forget_account_copies`
        let api = self.api.clone();
        if fresh {
            api.forget_home();
        }
        let (sections, loved) = self.run(async move { (api.home_sections().await, loved_id(&api).await) }).await?;
        let out: Vec<Shelf> = sections?
            .into_iter()
            .map(|s| Shelf { kind: s.kind.to_owned(), title: s.title, items: mark_loved(cards(s.items), loved) })
            .filter(|s| !s.items.is_empty())
            .collect();
        self.persist(copies, "home.json", &out);
        Ok(out)
    }

    /// Page d'un genre (« channels/french-rap ») : ses rangées. Avant, les genres étaient retirés de l'accueil (leur page
    /// n'existait pas dans l'app).
    pub async fn genre_page(&self, path: String) -> Result<GenreContent, CoreError> {
        let api = self.api.clone();
        let page = self.run(async move { api.page_view(&path).await }).await??;
        Ok(GenreContent {
            title: page.title,
            shelves: page
                .sections
                .into_iter()
                .map(|s| Shelf { kind: s.kind.to_owned(), title: s.title, items: cards(s.items) })
                .filter(|s| !s.items.is_empty())
                .collect(),
        })
    }

    pub async fn search(&self, query: String) -> Result<SearchResults, CoreError> {
        let api = self.api.clone();
        let slot = self.latest.clone();
        // Dernière sortie demandée dès que l'artiste est connu, pendant que le reste arrive ; jamais attendue ici. Avant,
        // demandée une fois les résultats affichés : elle arrivait toujours après eux.
        let r = self
            .run(async move {
                let latest_api = api.clone();
                api.search_all(&query, move |id| {
                    let (api, cell) = (latest_api.clone(), latest_cell(&slot, id));
                    tokio::spawn(async move {
                        let _ = cell.get_or_try_init(|| api.artist_latest(id)).await;
                    });
                })
                .await
            })
            .await??;
        let latest = r.top_artist.as_ref().and_then(|a| latest_ready(&self.latest, a.id)).map(Card::from);
        let top_artist = cards(r.top_artist.into_iter().collect()).pop();
        let out = SearchResults {
            tracks: tracks(&r.tracks), albums: cards(r.albums), artists: cards(r.artists), playlists: cards(r.playlists), top_artist,
            latest,
            podcasts: cards(r.podcasts),
        };
        remember(&self.known, r.tracks);
        Ok(out)
    }

    /// Page d'un podcast, avec `nb` épisodes à partir de `start`.
    pub async fn podcast(&self, id: u64, start: u32, nb: u32) -> Result<PodcastPage, CoreError> {
        let api = self.api.clone();
        let p = self.run(async move { api.podcast(id, start, nb).await }).await??;
        let out = PodcastPage { card: p.card.into(), description: p.description, favorite: p.favorite, episodes: tracks(&p.episodes), total: p.total };
        remember(&self.known, p.episodes); // épisodes lançables sans redemander leur fiche
        Ok(out)
    }

    /// Podcasts suivis par le compte.
    pub async fn my_podcasts(&self) -> Result<Vec<Card>, CoreError> {
        let api = self.api.clone();
        Ok(cards(self.run(async move { api.user_podcasts().await }).await??))
    }

    /// Derniers épisodes des podcasts suivis (Bibliothèque › Podcasts).
    pub async fn latest_episodes(&self) -> Result<Vec<Track>, CoreError> {
        let api = self.api.clone();
        let list = self.run(async move { api.latest_episodes().await }).await??;
        let out = tracks(&list);
        remember(&self.known, list);
        Ok(out)
    }

    /// Fiches d'épisodes (Bibliothèque › Podcasts › En cours), dans l'ordre demandé.
    pub async fn episodes(&self, ids: Vec<i64>) -> Result<Vec<Track>, CoreError> {
        // Épisodes déjà connus : pas redemandés (une requête chacun, jusqu'à 20 à chaque visite de la page Podcasts).
        let (known, missing): (Vec<TrackInfo>, Vec<i64>) = {
            let known = self.known.lock().map_err(|_| CoreError::Player)?;
            (ids.iter().filter_map(|id| known.get(id).cloned()).collect(), ids.iter().copied().filter(|id| known.get(id).is_none()).collect())
        };
        // Épisodes téléchargés : leur fiche est sur le téléphone. Avant, « En cours » était vide sans réseau, même pour eux.
        let (saved, missing): (Vec<_>, Vec<_>) = missing.into_iter().map(|id| (id, self.saved(id))).partition(|(_, info)| info.is_some());
        let missing: Vec<i64> = missing.into_iter().map(|(id, _)| id).collect();
        let api = self.api.clone();
        let asked = self.run(async move { api.tracks_info(&missing).await }).await?;
        let kept: Vec<TrackInfo> = known.into_iter().chain(saved.into_iter().filter_map(|(_, info)| info)).collect();
        // Deezer injoignable : ceux qu'on connaît quand même.
        let mut list = match asked {
            Err(e) if kept.is_empty() => return Err(e.into()),
            asked => asked.unwrap_or_default(),
        };
        remember(&self.known, list.clone());
        list.extend(kept);
        let rank: HashMap<i64, usize> = ids.iter().enumerate().map(|(i, id)| (*id, i)).collect();
        list.sort_by_key(|t| rank.get(&t.id).copied());
        Ok(tracks(&list))
    }

    /// Rangée « Écouté récemment » masquée dans Réglages : l'historique des écoutes n'est pas demandé avec l'accueil.
    pub fn set_recent(&self, on: bool) {
        self.api.set_recent(on);
    }

    /// Option Podcasts de l'app : éteinte, aucun podcast n'est demandé à Deezer (accueil, genres, recherche).
    pub fn set_podcasts(&self, on: bool) {
        self.api.set_podcasts(on);
    }

    /// Langue de l'app, pour les textes écrits par Deezer.
    pub fn set_language(&self, lang: String) {
        self.api.set_language(&lang);
    }

    /// Suit (ou ne suit plus) un podcast.
    pub async fn set_podcast_favorite(&self, id: u64, on: bool) -> Result<(), CoreError> {
        let api = self.api.clone();
        Ok(self.run(async move { api.set_podcast_favorite(id, on).await }).await??)
    }

    /// Positions des épisodes partagées par le compte Deezer (voir `DeezerClient::sync_episodes`).
    pub async fn sync_episodes(&self, user: u64, marks: Vec<EpisodeMark>) -> Result<Vec<EpisodeMark>, CoreError> {
        let api = self.api.clone();
        let marks: Vec<_> = marks.into_iter().map(|m| dz_api::EpisodeMark { id: m.id, ms: m.ms, at: m.at, sent: m.sent }).collect();
        let list = self.run(async move { api.sync_episodes(user, &marks).await }).await??;
        Ok(list.into_iter().map(|m| EpisodeMark { id: m.id, ms: m.ms, at: m.at, sent: m.sent }).collect())
    }

    /// Épisodes à reprendre là où ils en étaient, à leur départ (voir `PlayerCmd::ResumeAt`).
    pub fn resume_at(&self, positions: Vec<EpisodePosition>) -> Result<(), CoreError> {
        self.send(PlayerCmd::ResumeAt { positions: positions.into_iter().map(|p| (p.id, p.ms)).collect() })
    }

    pub async fn my_playlists(&self) -> Result<Vec<Card>, CoreError> {
        let copies = COPIES_GEN.load(Ordering::Acquire); // voir `forget_account_copies`
        let api = self.api.clone();
        let (list, loved) = self.run(async move { (api.user_playlists().await, loved_id(&api).await) }).await?;
        // « Coups de cœur » = les titres aimés : en tête de liste, avec l'image choisie sur Deezer ; ouvre la page Titres aimés.
        let mut out = mark_loved(cards(list?), loved);
        if let Some(i) = out.iter().position(|c| c.kind == "loved") {
            let card = out.remove(i);
            out.insert(0, card);
        }
        self.persist(copies, "library-0.json", &out);
        Ok(out)
    }

    /// Fiche de la playlist « Coups de cœur » (avec l'image choisie sur Deezer), demandée directement :
    /// elle ne dépend pas de sa présence dans la liste des playlists. `None` si le compte n'en a pas.
    pub async fn loved_card(&self) -> Result<Option<Card>, CoreError> {
        let copies = COPIES_GEN.load(Ordering::Acquire); // voir `forget_account_copies`
        let api = self.api.clone();
        let card = self
            .run(async move {
                let id = loved_id(&api).await;
                if id == 0 {
                    return Ok(None);
                }
                // Interface du site (playlist privée comprise), puis l'en-tête de la playlist en secours.
                match api.gw::<serde_json::Value>("playlist.getData", &serde_json::json!({ "playlist_id": id.to_string() })).await {
                    Ok(v) => Ok(Some(loved_from_gw(id, &v))),
                    Err(_) => api.card("playlist", id).await.map(|c| Some(Card::from(c))),
                }
            })
            .await??;
        let out = card.map(|mut c| {
            c.kind = "loved".into();
            c
        });
        if let Some(c) = &out {
            self.persist(copies, "loved-card.json", c);
        }
        Ok(out)
    }

    /// Dernière fiche « Coups de cœur » connue (affichée dès le lancement).
    pub fn cached_loved_card(&self) -> Option<Card> {
        self.restore("loved-card.json")
    }

    pub async fn my_albums(&self) -> Result<Vec<Card>, CoreError> {
        let copies = COPIES_GEN.load(Ordering::Acquire); // voir `forget_account_copies`
        let api = self.api.clone();
        let out = cards(self.run(async move { api.user_albums().await }).await??);
        self.persist(copies, "library-1.json", &out);
        Ok(out)
    }

    pub async fn my_artists(&self) -> Result<Vec<Card>, CoreError> {
        let copies = COPIES_GEN.load(Ordering::Acquire); // voir `forget_account_copies`
        let api = self.api.clone();
        let out = cards(self.run(async move { api.user_artists().await }).await??);
        self.persist(copies, "library-2.json", &out);
        Ok(out)
    }

    /// `fresh` : relus chez Deezer (tirer pour actualiser, comme `home`). Avant, la liste gardée 5 min par le cœur revenait.
    pub async fn loved(&self, fresh: bool) -> Result<Vec<Track>, CoreError> {
        let copies = COPIES_GEN.load(Ordering::Acquire); // voir `forget_account_copies`
        let api = self.api.clone();
        if fresh {
            api.forget_loved();
        }
        let mut list = self.run(async move { api.loved_tracks().await }).await??;
        // Du plus récent au plus ancien, comme sur le bureau.
        list.sort_by_key(|t| std::cmp::Reverse(t.added_at.unwrap_or(0)));
        let out = tracks(&list);
        self.persist(copies, "loved-ids.json", &list.iter().map(|t| t.id).collect::<Vec<_>>());
        self.note_explicit(&list);
        remember(&self.known, list);
        Ok(out)
    }

    pub async fn loved_detail(&self, fresh: bool) -> Result<Detail, CoreError> {
        match self.loved_page(fresh).await {
            Ok(page) => Ok(page),
            Err(error) => self.offline_detail("loved".into(), 0).ok_or(error),
        }
    }

    /// Playlist, album ou artiste.
    pub async fn open_detail(&self, kind: String, id: u64) -> Result<Detail, CoreError> {
        let api = self.api.clone();
        let remote_kind = kind.clone();
        match self.run(async move { api.collection(&remote_kind, id).await }).await? {
            Ok(collection) => {
                // MP3 importés renommés ailleurs (ordinateur, site) : les copies téléchargées prennent le nouveau nom.
                if kind == "mp3" {
                    let names: Vec<_> = collection.tracks.iter().map(|t| (t.id, t.title.clone(), t.artist.clone(), t.album.clone())).collect();
                    let _ = self.offline.rename(&names);
                }
                Ok(self.detail(collection))
            }
            Err(error) => self.offline_detail(kind, id).ok_or_else(|| error.into()),
        }
    }

    /// Dernière sortie d'un artiste, sans sa page complète (en tête de la recherche, voir `DeezerClient::artist_latest`).
    pub async fn artist_latest(&self, id: u64) -> Result<Option<Card>, CoreError> {
        // Déjà demandée pendant la recherche : la même est attendue, pas refaite.
        let (api, cell) = (self.api.clone(), latest_cell(&self.latest, id));
        let found = self.run(async move { cell.get_or_try_init(|| api.artist_latest(id)).await.cloned() }).await??;
        Ok(found.map(Card::from))
    }

    /// Clavier de la recherche ouvert (voir `DeezerClient::warm_latest`).
    pub async fn warm_search(&self) {
        let api = self.api.clone();
        let _ = self.run(async move { api.warm_latest().await }).await;
    }

    /// Mix ou page sans identifiant numérique (clé texte d'une carte).
    pub async fn open_mix(&self, key: String) -> Result<Detail, CoreError> {
        let api = self.api.clone();
        let c = self.run(async move { api.mix(&key).await }).await??;
        Ok(self.detail(c))
    }

    /// Ajoute des titres à une playlist de l'utilisateur.
    pub async fn playlist_add(&self, playlist_id: u64, track_ids: Vec<i64>) -> Result<(), CoreError> {
        let api = self.api.clone();
        self.run(async move { api.playlist_add(playlist_id, &track_ids).await }).await??;
        Ok(())
    }

    /// Crée une playlist, publique ou privée, avec ces titres, éventuellement aucun ; renvoie son identifiant.
    pub async fn playlist_create(&self, title: String, is_public: bool, track_ids: Vec<i64>) -> Result<u64, CoreError> {
        let api = self.api.clone();
        Ok(self.run(async move { api.playlist_create(&title, is_public, &track_ids).await }).await??)
    }

    /// Renomme une de ses playlists chez Deezer (description et visibilité gardées).
    pub async fn playlist_rename(&self, playlist_id: u64, title: String) -> Result<(), CoreError> {
        let api = self.api.clone();
        Ok(self.run(async move { api.playlist_rename(playlist_id, &title).await }).await??)
    }

    /// Rend une de ses playlists publique ou privée (titre et description gardés).
    pub async fn playlist_set_public(&self, playlist_id: u64, is_public: bool) -> Result<(), CoreError> {
        let api = self.api.clone();
        Ok(self.run(async move { api.playlist_set_public(playlist_id, is_public).await }).await??)
    }

    /// Remplace la pochette d'une de ses playlists chez Deezer par cette image (JPEG) : elle change partout (app Deezer,
    /// site, autres appareils).
    pub async fn playlist_set_picture(&self, playlist_id: u64, jpeg: Vec<u8>) -> Result<(), CoreError> {
        let api = self.api.clone();
        Ok(self.run(async move { api.playlist_set_picture(playlist_id, jpeg).await }).await??)
    }

    /// Remet la pochette d'origine (faite par Deezer) d'une de ses playlists.
    pub async fn playlist_reset_picture(&self, playlist_id: u64) -> Result<(), CoreError> {
        let api = self.api.clone();
        Ok(self.run(async move { api.playlist_reset_picture(playlist_id).await }).await??)
    }

    /// Supprime définitivement une playlist de l'utilisateur.
    pub async fn playlist_delete(&self, playlist_id: u64) -> Result<(), CoreError> {
        let api = self.api.clone();
        self.run(async move { api.playlist_delete(playlist_id).await }).await??;
        Ok(())
    }

    /// Retire des titres d'une playlist de l'utilisateur.
    pub async fn playlist_remove(&self, playlist_id: u64, track_ids: Vec<i64>) -> Result<(), CoreError> {
        let api = self.api.clone();
        self.run(async move { api.playlist_remove(playlist_id, &track_ids).await }).await??;
        Ok(())
    }

    /// Nouvel ordre des titres d'une playlist de l'utilisateur.
    pub async fn playlist_reorder(&self, playlist_id: u64, track_ids: Vec<i64>) -> Result<(), CoreError> {
        let api = self.api.clone();
        self.run(async move { api.playlist_reorder(playlist_id, &track_ids).await }).await??;
        Ok(())
    }

    /// Fiche légère (titre, pochette) d'une playlist, d'un album ou d'un artiste : pour tenir à jour un épinglé.
    pub async fn light_card(&self, kind: String, id: u64) -> Result<Card, CoreError> {
        let api = self.api.clone();
        Ok(self.run(async move { api.card(&kind, id).await }).await??.into())
    }

    /// Ce que la synchro doit enregistrer pour cette collection téléchargée ; `None` : rien n'a changé chez Deezer, su d'une
    /// petite demande (0,5 Ko, voir `playlist_unchanged` et `album_unchanged`). `known` : titres absents du téléphone pour une
    /// raison connue de l'app (retirés à la main, encore en file). Deezer injoignable : l'erreur, et la synchro s'arrête là.
    /// Avant, la copie hors ligne revenait à la place, et chaque collection suivante attendait à son tour pour rien.
    pub async fn downloaded_changes(&self, kind: String, id: u64, known: Vec<i64>) -> Result<Option<Detail>, CoreError> {
        use dz_api::DeezerError::{Http, Unreachable};
        if kind == "loved" {
            return self.loved_page(false).await.map(Some);
        }
        let (api, store) = (self.api.clone(), self.offline.clone());
        let found = self
            .run(async move {
                if let Some(c) = store.complete_collection(&kind, id, &known) {
                    let cover = c.cover_url.as_deref();
                    let same = match kind.as_str() {
                        "playlist" => api.playlist_unchanged(id, c.owned, &c.title, &c.subtitle, cover, &c.track_ids).await,
                        "album" => api.album_unchanged(id, &c.title, &c.subtitle, cover, c.track_ids.len()).await,
                        _ => Ok(false),
                    };
                    match same {
                        Ok(true) => return Ok(None),
                        Err(e @ (Http(_) | Unreachable)) => return Err(e),
                        // Au moindre doute, relue en entier.
                        _ => {}
                    }
                }
                api.collection(&kind, id).await.map(Some)
            })
            .await??;
        Ok(found.map(|c| self.detail(c)))
    }

    /// Crédits du titre selon Deezer (artistes, composition, paroles, production…). Le label n'est donné qu'avec l'album, demandé en
    /// même temps ; sans lui, les crédits s'affichent quand même. Avant, il n'apparaissait jamais.
    pub async fn credits(&self, id: i64, album_id: u64) -> Result<Credits, CoreError> {
        let api = self.api.clone();
        let (v, a) = self.run(async move {
            let (song, sheet) = (serde_json::json!({ "sng_id": id.to_string() }), serde_json::json!({ "alb_id": album_id.to_string() }));
            tokio::join!(api.gw::<serde_json::Value>("song.getData", &song), api.gw::<serde_json::Value>("album.getData", &sheet))
        }).await?;
        let mut credits = parse_credits(&v?);
        credits.label = credits.label.or_else(|| parse_credits(&a.ok()?).label);
        Ok(credits)
    }

    /// `reload` : recharger tout de suite le titre en cours (choix de l'utilisateur) ; sinon, à partir du titre suivant.
    pub fn set_quality(&self, quality: AudioQuality, reload: bool) -> Result<(), CoreError> {
        self.send(PlayerCmd::Quality { quality: quality.into(), reload })
    }

    pub fn set_download_quality(&self, quality: AudioQuality) {
        if let Ok(mut current) = self.download_quality.write() {
            *current = quality.into();
        }
    }

    /// `replace` : titre déjà téléchargé, retéléchargé dans la qualité choisie (Réglages › Qualité, mise à jour).
    /// `alone` : demandé pour lui-même (« Télécharger » sur le titre), voir `pinned` plus bas.
    pub async fn prepare_download(&self, id: i64, replace: bool, alone: bool) -> Result<PreparedDownload, CoreError> {
        if !replace && self.offline.contains(id) {
            return Err(CoreError::Api("titre déjà téléchargé".into()));
        }
        let mut info = match self.lookup(&[id]) {
            Ok(mut infos) => infos.remove(0),
            Err(CoreError::UnknownTrack) => {
                let api = self.api.clone();
                self.run(async move { api.track_info(id).await }).await??
            }
            Err(error) => return Err(error),
        };
        // Épisode de podcast : le fichier de l'hébergeur, non chiffré, ses pubs retirées à l'enregistrement (voir `cuts`).
        if dz_api::is_episode(id) {
            let api = self.api.clone();
            let (url, cuts) = self.run(async move { api.episode_stream(id).await }).await??;
            // iOS refuse les adresses « http » dans ses téléchargements ; les hébergeurs répondent aussi en « https ».
            let url = url.strip_prefix("http://").map_or_else(|| url.clone(), |rest| format!("https://{rest}"));
            let ext = dz_api::episode_ext(&url).unwrap_or_else(|| "mp3".into());
            let pending = PendingDownload { info, url: url.clone(), stream_id: id, ext, encrypted: false, pinned: true, cuts };
            self.offline.save_pending(pending).map_err(|e| CoreError::Api(e.to_string()))?;
            return Ok(PreparedDownload { id, url, quality: String::new() });
        }
        let selected = self.download_quality.read().map(|q| *q).unwrap_or(Quality::Flac);
        let wanted = quality_label(selected);
        let api = self.api.clone();
        let found = self
            .run(async move {
                if info.track_token.is_none() {
                    info = api.track_info(id).await?;
                }
                api.media_with_recovery(id, Some(info), selected).await
            })
            .await?;
        // Qualité que l'abonnement ne donne pas (terminé, changé) : le titre n'y est pour rien, l'app ne note pas qu'elle lui
        // manque. Avant, il n'était plus jamais proposé, même une fois l'abonnement repris.
        let entitled = self.api.session().await.is_none_or(|s| match selected {
            Quality::Flac => s.lossless,
            Quality::Mp3320 => s.hq,
            Quality::Mp3128 => true,
        });
        let missing = if entitled { wanted } else { "" };
        let resolved = match found {
            // Mise à jour refusée par Deezer (titre retiré, droits) : le fichier du téléphone reste. Avant, un échec revenait à
            // chaque lancement, et le titre était reproposé sans fin.
            Err(dz_api::DeezerError::NoMediaSource | dz_api::DeezerError::MediaRefused(_) | dz_api::DeezerError::EmptyResults)
                if replace && self.offline.contains(id) =>
            {
                return Err(CoreError::NotBetter(missing.into()));
            }
            found => found?,
        };
        let (media, stream_id, mut info) = (resolved.media, resolved.stream_id, resolved.info);
        // Mise à jour de la qualité : rien n'est retéléchargé si Deezer n'a pas mieux. Avant, le fichier l'était pour rien
        // (jusqu'à ~30 Mo), et une mise à jour coupée par une relance finissait en échec.
        if replace {
            let label = dz_api::format_label(&media.format);
            if let Some(stored) = self.offline.entry(id).filter(|stored| dz_offline::quality_kept(stored, wanted, &label)) {
                let missing = if dz_offline::in_quality(&stored, wanted) { "" } else { missing };
                return Err(CoreError::NotBetter(missing.into()));
            }
        }
        let encrypted = match media.cipher {
            dz_api::Cipher::None => false,
            dz_api::Cipher::BlockStripe => true,
            dz_api::Cipher::Other(kind) => return Err(DownloadError::Cipher(kind).into()),
        };
        let ext = if media.format.to_ascii_uppercase().starts_with("FLAC") { "flac" } else { "mp3" }.into();
        info.quality = Some(dz_api::format_label(&media.format));
        info.track_token = None;
        let url = media.url;
        // Demandé pour lui-même, ou hors de toute collection téléchargée : il reste si une collection qui le contient est
        // supprimée plus tard (une collection enregistre sa liste avant de lancer ses titres). Avant, seul ce dernier cas
        // comptait : un titre demandé seul puis compris dans un album téléchargé avant sa préparation (file occupée, Wi-Fi
        // seulement) était supprimé avec l'album.
        let pinned = alone || !self.offline.in_collection(id);
        let pending = PendingDownload { info, url: url.clone(), stream_id, ext, encrypted, pinned, cuts: Vec::new() };
        self.offline.save_pending(pending).map_err(|e| CoreError::Api(e.to_string()))?;
        Ok(PreparedDownload { id, url, quality: missing.into() })
    }

    pub async fn finish_download(&self, id: i64, path: String) -> Result<Track, CoreError> {
        let pending = self.offline.pending(id).ok_or_else(|| CoreError::Api("téléchargement annulé".into()))?;
        let api = self.api.clone();
        let store = self.offline.clone();
        let entry = self.run(async move { dz_offline::import_download(api, store, pending, PathBuf::from(path)).await }).await??;
        remember(&self.known, vec![entry.info.clone()]);
        Ok(Track::from(&entry.info))
    }

    /// Attend les pochettes et paroles des titres qui viennent d'être rangés (voir `OfflineStore::extras_settled`).
    pub async fn extras_settled(&self) {
        let store = self.offline.clone();
        let _ = self.run(async move { store.extras_settled().await }).await;
    }

    /// Redemande les pochettes et paroles perdues à cause d'une coupure ; sans coupure, ne fait rien. Avant, elles
    /// n'arrivaient qu'au lancement suivant de l'app : hors ligne, pochette grise et pas de paroles.
    pub fn repair_lost_extras(&self) {
        if self.offline.take_lost_extras() {
            self.repair_lyrics();
        }
    }

    /// Renvoie les titres retirés du téléphone parce qu'ils ne sont plus dans la collection : leur téléchargement en
    /// attente est annulé par l'app (sinon il finissait en titre téléchargé seul, gardé pour toujours).
    pub async fn download_collection(&self, detail: Detail) -> Result<Vec<i64>, CoreError> {
        // Copie hors ligne : la réenregistrer ferait disparaître de la collection les titres pas encore téléchargés.
        if detail.offline {
            return Ok(Vec::new());
        }
        let id = self.stored_id(&detail.kind, detail.id);
        let grey = detail.tracks.iter().filter(|track| track.unavailable).map(|track| track.id).collect();
        let mut collection = OfflineCollection::new(
            detail.kind,
            id,
            detail.owned,
            detail.title,
            detail.subtitle,
            detail.cover_url,
            detail.tracks.iter().map(|track| track.id).collect(),
        );
        collection.unavailable = grey;
        let api = self.api.clone();
        let store = self.offline.clone();
        let (_, removed) = self.run(async move { dz_offline::store_collection_removing(api, store, collection).await }).await??;
        Ok(removed)
    }

    pub fn download_collections(&self) -> Vec<DownloadCollection> {
        let loved = self.loved_owner();
        self.offline
            .collections()
            .into_iter()
            // Titres aimés d'un autre profil (compte Famille) ou d'un autre compte : pas ceux de ce profil.
            .filter(|(collection, ..)| collection.kind != "loved" || collection.id == loved)
            .map(|(collection, available, total)| DownloadCollection {
                // Titres aimés : toujours l'identifiant 0 côté app (page Titres aimés).
                key: if collection.kind == "loved" { "loved:0".into() } else { collection.key() },
                id: if collection.kind == "loved" { 0 } else { collection.id },
                kind: collection.kind,
                owned: collection.owned,
                title: collection.title,
                subtitle: collection.subtitle,
                cover_url: collection.cover_url,
                downloaded: available as u32,
                total: total as u32,
            })
            .collect()
    }

    pub fn offline_detail(&self, kind: String, id: u64) -> Option<Detail> {
        // Avant, chaque pochette était cherchée sur le disque et chaque fiche copiée deux fois, à l'ouverture de la page.
        let (collection, list) = self.offline.saved_collection(&kind, self.stored_id(&kind, id))?;
        let out = Detail {
            id: if collection.kind == "loved" { 0 } else { collection.id },
            kind: collection.kind,
            owned: collection.owned,
            title: collection.title,
            subtitle: collection.subtitle,
            cover_url: collection.cover_url,
            tracks: tracks(&list),
            albums: Vec::new(),
            latest: None,
            related: Vec::new(),
            appears_on: Vec::new(),
            offline: true,
            is_public: false,
            release_date: None,
            artists: Vec::new(),
        };
        remember(&self.known, list); // voir `saved`
        Some(out)
    }

    /// Ajoute un titre à une collection téléchargée (titre aimé, ajout à une playlist), sans recharger toute la collection.
    /// `false` si la collection n'est pas téléchargée ou contient déjà le titre.
    pub fn add_download_track_to_collection(&self, kind: String, id: u64, track_id: i64) -> Result<bool, CoreError> {
        self.offline.add_collection_track(&kind, self.stored_id(&kind, id), track_id).map_err(|e| CoreError::Api(e.to_string()))
    }

    /// Renvoie les titres retirés du téléphone (voir `download_collection`).
    pub fn remove_download_tracks_from_collection(&self, kind: String, id: u64, track_ids: Vec<i64>) -> Result<Vec<i64>, CoreError> {
        self.offline
            .remove_collection_tracks(&kind, self.stored_id(&kind, id), &track_ids)
            .map(Option::unwrap_or_default)
            .map_err(|e| CoreError::Api(e.to_string()))
    }

    pub fn remove_download_collection(&self, kind: String, id: u64) -> Result<Vec<i64>, CoreError> {
        self.offline.remove_collection(&kind, self.stored_id(&kind, id)).map_err(|e| CoreError::Api(e.to_string()))
    }

    /// Titres téléchargés qui ne sont pas dans la qualité choisie pour les téléchargements (Réglages › Qualité, « Mettre à
    /// jour »). Parcourt toutes les fiches : à appeler hors du fil principal.
    pub fn downloads_in_other_quality(&self) -> Vec<QualityChange> {
        let wanted = quality_label(self.download_quality.read().map(|q| *q).unwrap_or(Quality::Flac));
        self.offline
            .list()
            .into_iter()
            // MP3 importés et épisodes de podcast : un seul fichier, pas de qualité à choisir.
            .filter(|entry| entry.info.id > 0 && !dz_api::is_episode(entry.info.id) && !dz_offline::in_quality(entry, wanted))
            .map(|entry| QualityChange { track: Track::from(&entry.info), bytes: entry.bytes })
            .collect()
    }

    pub fn cancel_download(&self, id: i64) {
        let _ = self.offline.remove_pending(id);
    }

    pub fn cancel_download_list(&self, ids: Vec<i64>) {
        let _ = self.offline.remove_pending_many(&ids);
    }

    pub fn cancel_downloads(&self) {
        let _ = self.offline.clear_pending();
    }

    pub fn remove_download(&self, id: i64) -> Result<(), CoreError> {
        self.offline.remove(id).map_err(|e| CoreError::Api(e.to_string()))
    }

    /// Plusieurs d'un coup : la liste n'est réécrite qu'une fois sur le disque.
    pub fn remove_downloads(&self, ids: Vec<i64>) -> Result<(), CoreError> {
        self.offline.remove_many(&ids).map_err(|e| CoreError::Api(e.to_string()))
    }

    pub fn clear_downloads(&self) -> Result<(), CoreError> {
        self.offline.clear_downloads().map_err(|e| CoreError::Api(e.to_string()))
    }

    /// Numéros des titres téléchargés seulement (l'app n'utilisait que ça de `downloads`, qui convertit toutes les fiches).
    pub fn downloaded_ids(&self) -> Vec<i64> {
        self.offline.ids()
    }

    /// Pochette enregistrée de chaque titre téléchargé (titre → fichier), relue par l'app à chaque changement des
    /// téléchargements (voir `Player.savedCovers`). Un regard sur le disque par image : hors du fil de l'interface.
    pub fn saved_covers(&self) -> HashMap<i64, String> {
        self.offline.saved_covers()
    }

    /// Tous les titres téléchargés, ceux des playlists et albums compris (recherche dans la Bibliothèque). Leur pochette
    /// enregistrée est déjà connue de l'app (`saved_covers`) : aucun accès disque ici.
    pub fn all_downloads(&self) -> Vec<Track> {
        self.offline.list().iter().map(|t| Track::from(&t.info)).collect()
    }

    pub fn standalone_downloads(&self) -> Vec<Track> {
        tracks(&self.offline.standalone_infos())
    }

    /// Garde ces titres si la playlist ou l'album qui les contient est supprimé (voir `OfflineStore::pin`). Écrit sur le disque : à
    /// appeler hors du thread principal.
    pub fn pin_downloads(&self, ids: Vec<i64>) -> Result<bool, CoreError> {
        self.offline.pin(&ids).map_err(|e| CoreError::Api(e.to_string()))
    }

    /// Parcourt tout le dossier des téléchargements : à appeler hors du thread principal.
    pub fn download_bytes(&self) -> u64 {
        self.offline.total_bytes()
    }

    /// Paroles du titre selon Deezer ; `None` si Deezer n'en a pas. Titre téléchargé : lues sur le téléphone (aussi
    /// hors ligne, et sans attendre le réseau) ; Deezer n'est interrogé que si elles n'y sont pas encore.
    /// Titre téléchargé avec des paroles synchronisées : lues sur le téléphone. Sinon (pas de paroles gardées, ou
    /// seulement le texte) : redemandées à Deezer, qui a pu en ajouter depuis, et gardées si elles ont changé ; sans
    /// réseau, ce qui est gardé.
    /// MP3 importés : titre et artiste écrits dans le fichier (son début suffit).
    pub fn mp3_tags(&self, head: Vec<u8>) -> Mp3Tags {
        let (title, artist, album) = dz_api::read_mp3_tags(&head);
        Mp3Tags { title, artist, album, cover: dz_api::read_mp3_cover(&head) }
    }

    /// Envoie un MP3 sur le compte : nom, artiste et pochette (JPEG) écrits dans le fichier avant l'envoi (Deezer les
    /// reprend, ils apparaissent partout). `start_ms` / `end_ms` (0 : jusqu'à la fin) : seule cette partie est gardée,
    /// coupée entre deux trames entières. Renvoie l'identifiant du nouveau titre (négatif), 0 s'il n'est pas connu.
    #[allow(clippy::too_many_arguments)]
    pub async fn personal_upload(
        &self,
        file_name: String,
        mp3: Vec<u8>,
        title: String,
        artist: String,
        album: String,
        cover: Option<Vec<u8>>,
        start_ms: u64,
        end_ms: u64,
    ) -> Result<i64, CoreError> {
        let api = self.api.clone();
        // Un nouveau par envoi : un arrêt touché trop tard, une fois l'envoi d'avant fini, ne coupe pas celui-ci.
        let stop = Arc::new(tokio::sync::Notify::new());
        *self.stop_upload.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = stop.clone();
        // Contenu vérifié : autre chose qu'un MP3, envoyé sous le nom « .mp3 », donnait un titre cassé chez Deezer.
        if !dz_api::is_mp3(&mp3) {
            return Err(CoreError::Api("Ce fichier n'est pas un MP3.".into()));
        }
        // Sans autre choix, la pochette du fichier reste (lue avant la coupe, qui retire l'étiquette). Avant, elle était effacée.
        let cover = cover.or_else(|| dz_api::read_mp3_cover(&mp3));
        // Chaque copie est libérée dès que la suivante est faite : avant, le fichier d'origine, la partie coupée et la
        // version avec les infos restaient tous en mémoire pendant l'envoi (3 à 4 fois un gros MP3 : iOS fermait l'app).
        let audio = if start_ms > 0 || end_ms > 0 {
            let part = dz_api::cut_mp3(&mp3, start_ms, (end_ms > 0).then_some(end_ms))
                .ok_or_else(|| CoreError::Api("Rien à garder dans la partie choisie.".into()))?;
            drop(mp3);
            part
        } else {
            mp3
        };
        // Album facultatif : « MP3 » sinon (Deezer refuse ensuite toute modification sans album).
        let album = if album.trim().is_empty() { "MP3" } else { album.trim() };
        let tagged = dz_api::tag_mp3(&audio, title.trim(), artist.trim(), album, cover.as_deref());
        drop(audio);
        let (listener, percent) = (self.listener.clone(), AtomicU64::new(0));
        let progress = move |sent: u64, total: u64| {
            let now = sent * 100 / total.max(1);
            if percent.swap(now, Ordering::Relaxed) != now {
                listener.on_event(Event::Upload { sent, total });
            }
        };
        let results = self
            .run(async move {
                tokio::select! {
                    // Un arrêt demandé pendant la préparation du fichier est lu en premier : rien ne part.
                    biased;
                    () = stop.notified() => Err(CoreError::Api("Envoi arrêté.".into())),
                    r = api.upload_personal_song(&file_name, tagged, progress) => r.map_err(CoreError::from),
                }
            })
            .await??;
        let id = match &results {
            dz_api::serde_json::Value::String(s) => s.trim().parse::<i64>().ok(),
            dz_api::serde_json::Value::Number(n) => n.as_i64(),
            _ => None,
        };
        Ok(id.map_or(0, |n| -n.abs()))
    }

    /// Arrête l'envoi du MP3 en cours (`personal_upload` échoue alors avec « Envoi arrêté. »).
    pub fn cancel_personal_upload(&self) {
        self.stop_upload.lock().unwrap_or_else(std::sync::PoisonError::into_inner).notify_one();
    }

    /// Change le nom, l'artiste et l'album d'un MP3 importé.
    pub async fn personal_update(&self, id: i64, title: String, artist: String, album: String) -> Result<(), CoreError> {
        let api = self.api.clone();
        let (title, artist, album) = (title.trim().to_owned(), artist.trim().to_owned(), album.trim().to_owned());
        let name = (id, title.clone(), artist.clone(), album.clone());
        self.run(async move { api.update_personal_song(id, &title, &artist, &album).await }).await??;
        // Fiche gardée : lancé depuis une page déjà ouverte, le lecteur affichait encore l'ancien nom.
        if let Ok(mut known) = self.known.lock() {
            if let Some(mut info) = known.get(&id).cloned() {
                (info.title, info.artist, info.album) = (name.1.clone(), name.2.clone(), name.3.clone());
                known.insert(info);
            }
        }
        // Copie téléchargée : nouveau nom tout de suite, même hors de la page MP3.
        let _ = self.offline.rename(&[name]);
        Ok(())
    }

    /// Supprime un MP3 importé du compte, et d'abord des titres aimés et des playlists où il est. Renvoie ces playlists.
    pub async fn personal_delete(&self, id: i64) -> Result<Mp3Deleted, CoreError> {
        let api = self.api.clone();
        let (playlists, everywhere) = self.run(async move { api.delete_personal_song_everywhere(id).await }).await??;
        Ok(Mp3Deleted { playlists, everywhere })
    }

    /// Reconnaît la musique enregistrée au micro : `pcm`, mono 16 bits à 16 kHz. `None` : pas reconnue. `last` : dernier essai
    /// de l'écoute (voir `DeezerClient::recognize`).
    pub async fn recognize(&self, pcm: Vec<u8>, last: bool) -> Result<Option<Recognized>, CoreError> {
        let api = self.api.clone();
        let found = self
            .run(async move {
                let samples: Vec<i16> = pcm.chunks_exact(2).map(|b| i16::from_le_bytes([b[0], b[1]])).collect();
                api.recognize(&samples, last).await
            })
            .await??;
        Ok(found.map(|f| {
            let track = f.track.as_ref().map(Track::from);
            remember(&self.known, f.track.into_iter().collect());
            Recognized { title: f.title, artist: f.artist, track }
        }))
    }

    /// Paroles de secours sur Genius (texte simple), demandées par l'app quand Deezer n'en a pas et si le réglage le permet, ou
    /// quand elles sont choisies. Jamais gardées avec les titres téléchargés : en ligne seulement. Genius injoignable : erreur
    /// (avant, `None` : Genius choisi exprès sans réseau affichait « pas de paroles »).
    pub async fn genius_lyrics(&self, title: String, artist: String) -> Result<Option<Lyrics>, CoreError> {
        let api = self.api.clone();
        let q = dz_api::LyricsQuery { title, artist };
        Ok(self.run(async move { api.lyrics_genius(&q).await }).await??.map(Lyrics::from))
    }

    /// Pareil sur LRCLIB, souvent synchronisées. La durée sert à choisir la bonne version, elle n'est pas envoyée.
    pub async fn lrclib_lyrics(&self, title: String, artist: String, duration_s: u64) -> Result<Option<Lyrics>, CoreError> {
        let api = self.api.clone();
        let q = dz_api::LyricsQuery { title, artist };
        Ok(self.run(async move { api.lyrics_lrclib(&q, duration_s).await }).await??.map(Lyrics::from))
    }

    pub async fn lyrics(&self, id: i64) -> Result<Option<Lyrics>, CoreError> {
        let to_ffi = |l: dz_offline::StoredLyrics| Lyrics {
            synced: l.synced,
            lines: l.lines.into_iter().map(|x| LyricLine { ms: x.ms, text: x.text }).collect(),
            copyright: l.copyright,
            source: "deezer".into(),
        };
        let stored = self.offline.lyrics(id);
        // Sans paroles synchronisées : redemandées une fois par jour au plus. Avant, à la première ouverture des paroles après
        // chaque lancement, même demandées quelques minutes plus tôt au téléchargement.
        if let Some(kept) = &stored {
            if kept.as_ref().is_some_and(|l| l.synced) || self.offline.lyrics_checked_today(id) {
                return Ok(kept.clone().map(to_ffi));
            }
        }
        let api = self.api.clone();
        // Paroles déjà sur le téléphone (sans minutage, ou aucune) : elles s'affichent si Deezer tarde. Avant, sur un réseau
        // figé, elles attendaient 20 à 30 s.
        let patience = Duration::from_secs(if stored.is_some() { 3 } else { 120 });
        let asked = self.run(async move { tokio::time::timeout(patience, api.lyrics(id)).await }).await?;
        match asked.unwrap_or(Err(dz_api::DeezerError::Unreachable)) {
            Ok(found) => {
                let found = found.map(dz_offline::stored_lyrics);
                // Même inchangées : le jour de la demande est noté avec elles. Rien si le titre n'est pas téléchargé.
                let _ = self.offline.save_lyrics(id, found.clone());
                Ok(found.map(to_ffi))
            }
            Err(e) => match stored {
                Some(kept) => Ok(kept.map(to_ffi)),
                None => Err(e.into()),
            },
        }
    }

    /// Album ou artiste ajouté aux favoris (`on`) ou retiré (cœur de leur page).
    pub async fn set_favorite(&self, kind: String, id: u64, on: bool) -> Result<(), CoreError> {
        let api = self.api.clone();
        self.run(async move { api.set_favorite(&kind, id, on).await }).await??;
        Ok(())
    }

    pub async fn set_liked(&self, id: i64, liked: bool) -> Result<(), CoreError> {
        let api = self.api.clone();
        self.run(async move { if liked { api.like_track(id).await } else { api.unlike_track(id).await } }).await??;
        Ok(())
    }

    // --- Lecture

    /// Lance une file à partir d'identifiants déjà reçus (recherche, playlist...).
    pub fn play(&self, ids: Vec<i64>, index: u32, from: Option<PlayFrom>) -> Result<(), CoreError> {
        self.new_play();
        // Fiches en mémoire seulement : s'il en manque, `UnknownTrack`, et l'app passe par `restore_queue` (hors du fil de
        // l'interface), qui lit aussi les titres téléchargés. Avant, chaque titre absent de la mémoire était relu ici sur le
        // disque, sur le fil de l'interface (titres téléchargés seuls : de 15 à 45 ms pour 3 000 titres, à l'appui).
        let tracks = self.lookup_known(&ids)?;
        self.mark_play();
        self.send(PlayerCmd::PlayQueue { tracks, index: index as usize, context: context(from) })
    }

    /// Reprend une file gardée sur le téléphone (app relancée après qu'iOS l'a fermée), ou dont le cœur a oublié des fiches :
    /// lecture du titre `index` à `position_ms`. Rien n'est demandé à Deezer avant de jouer : la fiche complète d'un titre l'est
    /// à son tour, ses artistes en tâche de fond. Avant, toutes l'étaient d'abord : jusqu'à 20 s d'attente sur un réseau figé,
    /// même pour un titre téléchargé, et sans réseau les autres disparaissaient de la file, pour toujours.
    pub async fn restore_queue(&self, tracks: Vec<Track>, index: u32, position_ms: u64, from: Option<PlayFrom>) -> Result<(), CoreError> {
        let play = self.new_play();
        let known: Vec<Option<TrackInfo>> = {
            let known = self.known.lock().map_err(|_| CoreError::Player)?;
            tracks.iter().map(|t| known.get(&t.id).cloned()).collect()
        };
        // Titres hors ligne : lus hors du verrou (accès disque).
        let tracks: Vec<TrackInfo> = tracks.into_iter().zip(known).map(|(t, info)| info.or_else(|| self.saved(t.id)).unwrap_or_else(|| t.into())).collect();
        let start = index as usize;
        if start >= tracks.len() {
            return Err(CoreError::UnknownTrack);
        }
        // Titre gardé à sa toute fin (album écouté jusqu'au bout) : il repart du début. Avant, la reprise y sautait et rien ne
        // jouait : il fallait un 2e appui.
        let length = tracks[start].duration_s * 1000;
        let unfinished = length == 0 || position_ms + 2_000 < length;
        self.launch(play, PlayerCmd::PlayQueue { tracks, index: start, context: context(from) })?;
        // Saut envoyé juste après : le lecteur le traite une fois le titre chargé (les commandes passent dans l'ordre).
        if unfinished && position_ms > 0 {
            self.send(PlayerCmd::Seek { ms: position_ms })?;
        }
        Ok(())
    }

    /// Page d'où vient la file en cours (album, playlist, artiste, Flow, mix), gardée par l'app avec sa dernière écoute :
    /// la file reprise au lancement repart avec (voir `restore_queue`). Avant, sans : ses écoutes ne remontaient pas
    /// l'album ou la playlist dans « Écouté récemment ».
    pub fn play_from(&self) -> Option<PlayFrom> {
        let context = self.player.context()?;
        let (kind, id) = context.page()?;
        Some(PlayFrom { kind: kind.into(), id: id as u64, title: String::new() })
    }

    /// Lance un seul titre à partir de son identifiant, même inconnu de cette session (historique de recherche) :
    /// sa fiche est redemandée à Deezer si besoin.
    pub async fn play_by_id(&self, id: i64) -> Result<(), CoreError> {
        let play = self.new_play();
        let known = self.known.lock().ok().and_then(|k| k.get(&id).cloned()).or_else(|| self.saved(id));
        let info = match known {
            Some(t) => t,
            None => {
                let api = self.api.clone();
                let t = self.run(async move { api.track_info(id).await }).await??;
                remember(&self.known, vec![t.clone()]);
                t
            }
        };
        if !self.still_wanted(play) {
            return Ok(());
        }
        self.launch(play, PlayerCmd::PlayQueue { tracks: vec![info], index: 0, context: None })
    }

    /// Styles de « Personnaliser Flow » : `all` pour tous ceux proposés (« Tout voir »).
    pub async fn flow_styles(&self, all: bool) -> Result<FlowStyles, CoreError> {
        let api = self.api.clone();
        let s = self.run(async move { api.flow_styles(all).await }).await??;
        let to_ffi = |l: Vec<dz_api::FlowStyle>| l.into_iter().map(FlowStyle::from).collect();
        Ok(FlowStyles { included: to_ffi(s.included), others: to_ffi(s.others), more: s.more })
    }

    /// Styles d'un titre reçu du Flow (leurs identifiants) ; vide si Deezer ne les a pas dits.
    pub fn flow_styles_of(&self, id: i64) -> Vec<String> {
        self.api.flow_styles_of(id)
    }

    /// Enregistre les styles du Flow sur le compte Deezer ; `None` : ceux choisis par Deezer reviennent.
    pub async fn set_flow_styles(&self, styles: Option<Vec<FlowStyle>>) -> Result<(), CoreError> {
        let api = self.api.clone();
        self.run(async move {
            match styles {
                Some(list) => api.set_flow_styles(list.into_iter().map(|s| (s.id, s.enabled, s.edited)).collect()).await,
                None => api.reset_flow_styles().await,
            }
        }).await??;
        Ok(())
    }

    /// Suite du Flow redemandée après un changement de styles (le titre en cours continue).
    pub async fn renew_flow(&self) -> Result<(), CoreError> {
        let api = self.api.clone();
        let tracks = self.run(async move { api.flow().await }).await??;
        self.send(PlayerCmd::FlowRenew { tracks })
    }

    /// Filtre de Deezer contre la musique faite par IA, réglé sur le compte ou profil ouvert.
    pub async fn ai_filter(&self) -> Result<bool, CoreError> {
        let api = self.api.clone();
        Ok(self.run(async move { api.ai_filter().await }).await??)
    }

    /// Allume ou coupe ce filtre ; rend l'état donné par Deezer.
    pub async fn set_ai_filter(&self, on: bool) -> Result<bool, CoreError> {
        let api = self.api.clone();
        Ok(self.run(async move { api.set_ai_filter(on).await }).await??)
    }

    /// « Je n'aime pas » : Deezer ne recommande plus ce titre (`banned`), ou de nouveau.
    pub async fn ban_track(&self, id: i64, banned: bool) -> Result<(), CoreError> {
        let api = self.api.clone();
        self.run(async move { api.ban_track(id, banned).await }).await??;
        Ok(())
    }

    /// Pareil pour tous les titres d'un artiste.
    pub async fn ban_artist(&self, id: i64, banned: bool) -> Result<(), CoreError> {
        let api = self.api.clone();
        self.run(async move { api.ban_artist(id, banned).await }).await??;
        Ok(())
    }

    /// Titres et artistes refusés, ici ou dans l'app officielle.
    pub async fn refused(&self) -> Result<RefusedList, CoreError> {
        let api = self.api.clone();
        let l = self.run(async move { api.refused().await }).await??;
        Ok(RefusedList { tracks: l.tracks.into_iter().map(Refused::from).collect(), artists: l.artists.into_iter().map(Refused::from).collect() })
    }


    pub async fn play_flow(&self) -> Result<(), CoreError> {
        let play = self.new_play();
        let api = self.api.clone();
        let tracks = self.run(async move { api.flow().await }).await??;
        if tracks.is_empty() {
            return Err(CoreError::Api("Flow est vide pour le moment, réessaie dans un instant.".into()));
        }
        if !self.still_wanted(play) {
            return Ok(());
        }
        // Le Flow de ce compte (session forcément ouverte : Flow vient d'arriver).
        let api = self.api.clone();
        let user = self.run(async move { api.session().await.map_or(0, |s| s.user_id) }).await?;
        // Seulement une fois Flow reçu : si la requête échoue, aucun `Started` parasite au titre suivant.
        self.launch(play, PlayerCmd::PlayFlow { tracks, context: ListenContext::from_page("flow", user as i64) })
    }

    /// Lance le mix inspiré d'un titre (« Mixes inspirés par » de l'accueil).
    pub async fn play_track_mix(&self, id: i64) -> Result<(), CoreError> {
        let play = self.new_play();
        let api = self.api.clone();
        let list = self.run(async move { api.track_mix(id).await }).await??;
        if list.is_empty() {
            return Err(CoreError::Api("Deezer n'a pas de mix pour ce titre".into()));
        }
        remember(&self.known, list.clone());
        if !self.still_wanted(play) {
            return Ok(());
        }
        self.launch(play, PlayerCmd::PlayQueue { tracks: list, index: 0, context: ListenContext::from_page("trackmix", id) })
    }

    /// Titre lancé seul depuis la recherche (voir `play`) : suivi de son mix, des titres du même style comme dans l'app
    /// Deezer, ajoutés en fin de file dès qu'ils arrivent (le titre part sans les attendre). Autre lecture lancée
    /// entre-temps : rien n'est ajouté.
    pub async fn follow_with_mix(&self, id: i64) -> Result<(), CoreError> {
        let play = self.play_gen.load(Ordering::SeqCst);
        let api = self.api.clone();
        let list = self.run(async move { api.track_mix(id).await }).await??;
        let rest: Vec<TrackInfo> = list.into_iter().filter(|t| t.id != id).collect();
        if rest.is_empty() || !self.still_wanted(play) {
            return Ok(());
        }
        remember(&self.known, rest.clone());
        self.send(PlayerCmd::QueueAdd { tracks: rest, next: false })
    }

    pub async fn queue_add(&self, ids: Vec<i64>, next: bool) -> Result<(), CoreError> {
        // Fiches oubliées par le cache (longue navigation depuis l'affichage du titre) : redemandées à Deezer, comme pour
        // la reprise d'une file. Avant : « Titre inconnu ».
        let tracks = self.lookup_or_ask(&ids).await?;
        self.send(PlayerCmd::QueueAdd { tracks, next })
    }

    /// « Lire à partir de » : le titre en cours continue, puis `ids` dans l'ordre (la suite de la file est remplacée).
    /// Fiches oubliées par le cache : redemandées à Deezer, comme pour `queue_add`.
    pub async fn continue_with(&self, ids: Vec<i64>, from: Option<PlayFrom>) -> Result<(), CoreError> {
        let play = self.play_gen.load(Ordering::SeqCst);
        let tracks = self.lookup_or_ask(&ids).await?;
        // Autre lecture demandée pendant ce temps : avant, cette liste remplaçait sa file.
        if !self.still_wanted(play) {
            return Ok(());
        }
        self.send(PlayerCmd::ContinueWith { tracks, context: context(from) })
    }

    /// `id` : le titre montré à cette place (la file du cœur a pu changer entre-temps). De même pour retirer et déplacer.
    pub fn queue_play(&self, index: u32, id: i64) -> Result<(), CoreError> {
        self.new_play(); // un Flow encore en attente ne remplace pas le titre choisi dans la file
        self.mark_play();
        self.send(PlayerCmd::QueuePlay { index: index as usize, id })
    }

    pub fn queue_remove(&self, index: u32, id: i64) -> Result<(), CoreError> {
        self.send(PlayerCmd::QueueRemove { index: index as usize, id })
    }

    pub fn queue_move(&self, from: u32, to: u32, id: i64) -> Result<(), CoreError> {
        self.send(PlayerCmd::QueueMove { from: from as usize, to: to as usize, id })
    }

    pub fn pause(&self) -> Result<(), CoreError> {
        self.paused_play.store(self.play_gen.load(Ordering::SeqCst), Ordering::SeqCst);
        self.player.pause().map_err(|_| CoreError::Player)
    }

    /// Ferme la file du lecteur (session expirée). Avant, il n'était qu'en pause : un « suivant » (écran verrouillé,
    /// écouteurs) ou une annonce arrivée après coup relançait l'ancienne file derrière l'écran de connexion.
    pub fn close_player(&self) -> Result<(), CoreError> {
        self.new_play(); // pareil que `logout`
        self.player.send(PlayerCmd::Close).map_err(|_| CoreError::Player)
    }

    pub fn resume(&self) -> Result<(), CoreError> {
        self.paused_play.store(0, Ordering::SeqCst);
        self.player.resume().map_err(|_| CoreError::Player)
    }

    pub fn next(&self) -> Result<(), CoreError> {
        self.send(PlayerCmd::Next)
    }

    pub fn previous(&self) -> Result<(), CoreError> {
        self.send(PlayerCmd::Prev)
    }

    pub fn seek(&self, ms: u64) -> Result<(), CoreError> {
        self.send(PlayerCmd::Seek { ms })
    }

    pub fn set_shuffle(&self, on: bool) -> Result<(), CoreError> {
        self.send(PlayerCmd::Shuffle(on))
    }

    pub fn set_repeat(&self, mode: Repeat) -> Result<(), CoreError> {
        self.send(PlayerCmd::Repeat(match mode {
            Repeat::Off => RepeatMode::Off,
            Repeat::All => RepeatMode::All,
            Repeat::One => RepeatMode::One,
        }))
    }

    /// Égaliseur 5 bandes (60 Hz, 230 Hz, 910 Hz, 3,6 kHz, 14 kHz) en dB, de -12 à +12 ; tout à 0 = son d'origine,
    /// sans aucun calcul. Un limiteur doux évite la saturation quand une bande est relevée.
    pub fn set_eq(&self, gains: Vec<f32>) {
        self.player.set_eq_bands(&gains);
    }

    pub fn set_volume(&self, volume: f32) {
        self.player.set_volume(volume);
    }

    /// Vitesse d'un épisode de podcast. Plus vite que la normale : le moteur prépare le son plus souvent (voir
    /// `dz_audio::set_fast`).
    pub fn set_rate(&self, rate: f32) {
        self.rate.store(rate.to_bits(), Ordering::Relaxed);
        dz_audio::set_fast(rate > 1.0);
    }

    /// Fondu enchaîné entre deux titres, en secondes (0 = désactivé, 12 au plus) ; effet dès la prochaine transition.
    pub fn set_crossfade(&self, seconds: u32) {
        self.player.set_crossfade(u64::from(seconds.min(12)) * 1000);
    }

    /// Renvoie tout de suite l'état réel à Swift (événement `State`), même s'il n'a pas changé. Swift l'appelle quand il
    /// a affiché une lecture faite à un instant de transition (chargement d'un titre) : l'état juste suit aussitôt.
    pub fn refresh_state(&self) {
        self.force_state.store(true, Ordering::Release);
        self.player.changed.notify_waiters();
    }

    /// Lecture directe des atomiques (aucune allocation) : pour mettre l'interface à jour juste après une commande.
    pub fn status(&self) -> Status {
        let s = &self.player.shared;
        Status {
            playing: s.playing.load(Ordering::Relaxed),
            position_ms: s.position_now(f32::from_bits(self.rate.load(Ordering::Relaxed))),
            duration_ms: s.duration_ms.load(Ordering::Relaxed),
        }
    }

    // --- Cycle de vie iOS

    /// Le réseau a changé (Wi-Fi <-> 4G/5G, retour du réseau) : les prochaines requêtes partent sur des connexions
    /// neuves au lieu d'attendre qu'une connexion de l'ancien réseau expire.
    pub fn network_changed(&self) {
        self.api.reset_connections();
        // Retour du réseau : les écoutes faites hors ligne partent (rien ne se passe sans session ou sans réseau).
        let _ = self.player.send(PlayerCmd::FlushListens { network: true });
        self.repair_lost_extras();
    }

    /// Coupure du son alors que rien ne jouait : si la musique attendait le réseau, elle ne repartira pas seule.
    pub fn stop_waiting(&self) {
        let _ = self.player.send(PlayerCmd::StopWaiting);
    }

    /// Appel, Siri, alarme : iOS coupe la sortie.
    pub fn audio_interrupted(&self) {
        let _ = self.player.pause();
    }

    /// Fin d'interruption ou redémarrage du service audio (session déjà réactivée par Swift).
    /// La sortie est toujours rouverte : iOS a arrêté l'ancienne sans erreur, une simple reprise resterait muette.
    pub fn audio_resumed(&self, should_resume: bool) {
        let _ = self.player.send(PlayerCmd::ReopenOutput);
        if should_resume {
            let _ = self.resume();
        }
    }
}

impl Core {
    /// Identifiant sous lequel sont gardés les Titres aimés téléchargés du profil ouvert : celui du profil (ou du
    /// compte). La collection « loved » n'avait qu'une place, partagée par tous les profils : passer au profil B
    /// (compte Famille), ou se reconnecter avec un autre compte, montrait comme téléchargés les aimés de A, et la
    /// synchro les remplaçait par ceux de B. Chaque profil a maintenant les siens. Côté app, toujours l'identifiant 0.
    fn loved_owner(&self) -> u64 {
        let me = self
            .api
            .session_user_now()
            .inspect(|&user| self.last_user.store(user, Ordering::Release))
            // Session pas encore ouverte (lancement sans réseau) : le profil choisi, sinon le dernier connu.
            .or_else(|| self.api.wanted_profile())
            .or_else(|| Some(self.last_user.load(Ordering::Acquire)).filter(|&user| user != 0));
        match me {
            Some(me) => {
                // Téléchargés par une version précédente (identifiant 0) : attribués au profil ouvert.
                let _ = self.offline.rekey_collection("loved", 0, me);
                me
            }
            // Profil inconnu (compte sans profils, lancé sans réseau) : les derniers téléchargés.
            None => self.offline.latest_collection_id("loved").unwrap_or(0),
        }
    }

    /// Page des titres aimés, lue chez Deezer.
    async fn loved_page(&self, fresh: bool) -> Result<Detail, CoreError> {
        let list = self.loved(fresh).await?;
        Ok(Detail {
            kind: "loved".into(),
            id: 0,
            owned: false,
            title: "Titres aimés".into(),
            subtitle: format!("{} titres", list.len()),
            cover_url: self.cached_loved_card().and_then(|card| card.cover_url),
            tracks: list,
            albums: Vec::new(),
            latest: None,
            related: Vec::new(),
            appears_on: Vec::new(),
            offline: false,
            is_public: false,
            release_date: None,
            artists: Vec::new(),
        })
    }

    /// Identifiant d'une collection téléchargée tel qu'il est gardé (voir `loved_owner`).
    fn stored_id(&self, kind: &str, id: u64) -> u64 {
        if kind == "loved" { self.loved_owner() } else { id }
    }

    /// Paroles des titres téléchargés qui n'en ont pas encore (téléchargés avant que les paroles soient gardées, ou
    /// sans réseau à ce moment-là) : récupérées en tâche de fond, une fois la session Deezer ouverte.
    fn repair_lyrics(&self) {
        self.rt.spawn(dz_offline::repair_lyrics(self.api.clone(), self.offline.clone()));
        // Pochettes pas encore vérifiées (app démarrée sans réseau : la vérification du démarrage n'a rien pu faire).
        let (api, store, listener) = (self.api.clone(), self.offline.clone(), self.listener.clone());
        self.rt.spawn(async move {
            if dz_offline::repair_covers(api, store).await {
                listener.on_event(Event::DownloadsChanged);
            }
        });
    }

    fn send(&self, cmd: PlayerCmd) -> Result<(), CoreError> {
        self.player.send(cmd).map_err(|_| CoreError::Player)
    }

    /// Exécute un travail réseau sur le runtime du cœur ; Swift l'attend sans bloquer son thread.
    async fn run<T: Send + 'static>(&self, fut: impl std::future::Future<Output = T> + Send + 'static) -> Result<T, CoreError> {
        self.rt.spawn(fut).await.map_err(|e| CoreError::Api(e.to_string()))
    }

    /// Écrit une copie locale en tâche de fond (fichier temporaire puis renommage : jamais de fichier à moitié écrit).
    /// `copies` : relevé au début du chargement ; profil ou compte changé depuis, la copie n'est pas écrite (elle serait
    /// affichée sous le nouveau profil au prochain lancement sans réseau).
    fn persist<T: Serialize>(&self, copies: u64, name: &str, value: &T) {
        if copies != COPIES_GEN.load(Ordering::Acquire) {
            return;
        }
        let Ok(bytes) = serde_json::to_vec(value) else { return };
        let path = self.cache_dir.join(name);
        self.rt.spawn_blocking(move || {
            // Revérifié ici : l'écriture peut attendre son tour quelques secondes (changement de profil entre-temps).
            if copies != COPIES_GEN.load(Ordering::Acquire) {
                return;
            }
            // Nom propre à chaque écriture : deux chargements simultanés (accueil, playlists) écrivaient le même fichier
            // temporaire en même temps, et la copie pouvait se relire vide au lancement suivant.
            static SEQ: AtomicU64 = AtomicU64::new(0);
            let tmp = path.with_extension(format!("{}.tmp", SEQ.fetch_add(1, Ordering::Relaxed)));
            if std::fs::write(&tmp, bytes).is_ok() {
                let _ = std::fs::rename(&tmp, &path);
            } else {
                let _ = std::fs::remove_file(&tmp);
            }
            // Copies effacées pendant l'écriture : celle-ci ne reste pas.
            if copies != COPIES_GEN.load(Ordering::Acquire) {
                let _ = std::fs::remove_file(&path);
            }
        });
    }

    fn restore<T: DeserializeOwned>(&self, name: &str) -> Option<T> {
        let bytes = std::fs::read(self.cache_dir.join(name)).ok()?;
        serde_json::from_slice(&bytes).ok()
    }

    /// Nouvelle demande de lecture : son numéro. Une demande plus ancienne encore en attente de Deezer (Flow, mix,
    /// reprise sur un réseau lent) ne lance plus rien à son arrivée : avant, elle remplaçait la lecture choisie après.
    fn new_play(&self) -> u64 {
        self.play_gen.fetch_add(1, Ordering::SeqCst) + 1
    }

    fn still_wanted(&self, play: u64) -> bool {
        self.play_gen.load(Ordering::SeqCst) == play
    }

    /// Lance la file de la demande `play`, reçue de Deezer ; en pause si l'utilisateur l'a demandée pendant l'attente (bouton,
    /// écouteurs retirés). Avant, la musique partait quand même, sur le haut-parleur.
    fn launch(&self, play: u64, cmd: PlayerCmd) -> Result<(), CoreError> {
        self.mark_play();
        self.send(cmd)?;
        if self.paused_play.load(Ordering::SeqCst) == play {
            return self.pause();
        }
        Ok(())
    }

    fn mark_play(&self) {
        if let Ok(mut d) = self.start.lock() {
            d.waiting = true;
            d.tracks_seen = 0;
        }
    }

    /// Fiche d'un titre téléchargé, avec l'adresse de sa pochette chez Deezer : l'app montre elle-même celle du téléphone
    /// (`saved_covers`). Avant, le chemin de l'image : grise dans la file une fois le téléchargement supprimé.
    fn saved(&self, id: i64) -> Option<TrackInfo> {
        self.offline.saved_info(id).filter(|_| self.offline.contains(id))
    }

    /// Comme `lookup`, sans lire les titres téléchargés sur le disque.
    fn lookup_known(&self, ids: &[i64]) -> Result<Vec<TrackInfo>, CoreError> {
        let known = self.known.lock().map_err(|_| CoreError::Player)?;
        ids.iter().map(|id| known.get(id).cloned()).collect::<Option<Vec<_>>>().ok_or(CoreError::UnknownTrack)
    }

    /// Fiches des titres demandés ; les titres hors ligne sont lus sur le disque hors du verrou du cache.
    fn lookup(&self, ids: &[i64]) -> Result<Vec<TrackInfo>, CoreError> {
        let cached: Vec<Option<TrackInfo>> = {
            let known = self.known.lock().map_err(|_| CoreError::Player)?;
            ids.iter().map(|id| known.get(id).cloned()).collect()
        };
        ids.iter()
            .zip(cached)
            .map(|(id, info)| info.or_else(|| self.saved(*id)))
            .collect::<Option<Vec<_>>>()
            .ok_or(CoreError::UnknownTrack)
    }

    /// Comme `lookup`, en redemandant à Deezer les fiches oubliées. Gardées ici en attendant : avant, sur une liste de plus de
    /// 5 000 titres, le cache les oubliait à mesure et tout échouait après des dizaines de demandes.
    async fn lookup_or_ask(&self, ids: &[i64]) -> Result<Vec<TrackInfo>, CoreError> {
        if let Ok(tracks) = self.lookup(ids) {
            return Ok(tracks);
        }
        let mut found: HashMap<i64, TrackInfo> = HashMap::new();
        let mut missing = Vec::new();
        for &id in ids {
            match self.lookup(&[id]) {
                Ok(info) => found.extend(info.into_iter().map(|t| (id, t))),
                Err(_) => missing.push(id),
            }
        }
        // 4 paquets de 100 en même temps, pas l'un après l'autre.
        for group in missing.chunks(400) {
            let asks: Vec<_> = group
                .chunks(100)
                .map(|chunk| {
                    let (api, chunk) = (self.api.clone(), chunk.to_vec());
                    self.rt.spawn(async move { api.tracks_info(&chunk).await })
                })
                .collect();
            for ask in asks {
                let infos = ask.await.map_err(|_| CoreError::Player)??;
                found.extend(infos.iter().cloned().map(|t| (t.id, t)));
                remember(&self.known, infos);
            }
        }
        ids.iter().map(|id| found.get(id).cloned()).collect::<Option<Vec<_>>>().ok_or(CoreError::UnknownTrack)
    }

    /// Titres téléchargés avant que l'app garde « explicite » : notés dès qu'une liste de Deezer le dit, sans rien lui demander.
    fn note_explicit(&self, list: &[TrackInfo]) {
        let ids: Vec<i64> = list.iter().filter(|t| t.explicit).map(|t| t.id).collect();
        if ids.is_empty() {
            return;
        }
        let (store, listener) = (self.offline.clone(), self.listener.clone());
        self.rt.spawn_blocking(move || {
            if store.mark_explicit(&ids).is_ok_and(|changed| changed > 0) {
                listener.on_event(Event::DownloadsChanged);
            }
        });
    }

    fn detail(&self, c: ApiCollection) -> Detail {
        let out = Detail {
            kind: c.kind,
            id: c.id,
            owned: c.owned,
            title: c.title,
            subtitle: c.subtitle,
            cover_url: c.cover_url,
            tracks: tracks(&c.tracks),
            albums: cards(c.albums),
            latest: c.latest.map(Card::from),
            related: cards(c.related),
            appears_on: cards(c.appears_on),
            offline: false,
            is_public: c.public,
            release_date: c.release_date,
            artists: cards(c.artists),
        };
        self.note_explicit(&c.tracks);
        remember(&self.known, c.tracks);
        out
    }
}

/// Garde les fiches reçues en dernier ; au-delà de la limite, les plus anciennes sont oubliées (jamais celles de `list`).
fn remember(known: &Known, list: Vec<TrackInfo>) {
    if let Ok(mut known) = known.lock() {
        let keep = MAX_TRACKS.max(list.len());
        for info in list {
            known.insert(info);
        }
        known.evict(keep);
    }
}

/// Identifiant de la playlist « Coups de cœur » du compte (0 si inconnu).
async fn loved_id(api: &DeezerClient) -> u64 {
    api.session().await.map_or(0, |s| s.loved_playlist_id)
}

/// La playlist « Coups de cœur » ouvre la page Titres aimés (même contenu, trié par date d'ajout).
fn mark_loved(mut list: Vec<Card>, loved: u64) -> Vec<Card> {
    if loved != 0 {
        for c in list.iter_mut().filter(|c| c.kind == "playlist" && c.id == loved) {
            c.kind = "loved".into();
        }
    }
    list
}

/// Rôles de `SNG_CONTRIBUTORS`, dans l'ordre d'affichage : nom en français, puis les clés de Deezer (sans espace ni « _ », voir
/// `parse_credits`). Relevées sur de vrais titres : avant, « masteringengineer » s'affichait tel quel.
const CREDIT_ROLES: &[(&str, &[&str])] = &[
    ("Artiste", &["mainartist", "artist"]),
    ("Featuring", &["featuring"]),
    ("Composition", &["composer"]),
    ("Paroles", &["author", "lyricist"]),
    ("Production", &["producer", "coproducer", "studioproducer", "additionalproducer", "assistantproducer"]),
    ("Production exécutive", &["executiveproducer"]),
    ("Beatmaker", &["beatmaker"]),
    ("Voix", &["vocalist", "additionalvocalist", "bassvocalist"]),
    ("Chœurs", &["backgroundvocalist"]),
    ("Direction d'orchestre", &["conductor"]),
    ("Orchestre", &["orchestra", "orchestramember"]),
    ("Programmation", &["programmer", "drumprogrammer", "keyboardsprogrammer"]),
    ("Arrangement", &["arranger", "coarranger", "rhythmarranger", "vocalarranger", "workarranger"]),
    ("Mixage", &["mixer", "mixingengineer", "mixingsecondengineer", "additionalmixingengineer"]),
    ("Ingénieur du son", &["engineer", "recordingengineer", "recordingsecondengineer", "assistantengineer", "balanceengineer", "digitaleditingengineer"]),
    ("Mastering", &["masteringengineer"]),
    ("Édition", &["musicpublisher"]),
];

fn parse_credits(v: &serde_json::Value) -> Credits {
    let names = |x: &serde_json::Value| -> Vec<String> {
        x.as_array()
            .map(|a| a.iter().filter_map(|n| n.as_str()).map(str::trim).filter(|n| !n.is_empty()).map(str::to_owned).collect())
            .unwrap_or_default()
    };
    let mut roles: Vec<CreditRole> = Vec::new();
    let mut push = |role: &str, list: Vec<String>| {
        if list.is_empty() {
            return;
        }
        // Deux clés pour le même rôle (author / lyricist) : une seule ligne, sans doublon.
        if let Some(r) = roles.iter_mut().find(|r| r.role == role) {
            for n in list {
                if !r.names.contains(&n) {
                    r.names.push(n);
                }
            }
        } else {
            roles.push(CreditRole { role: role.to_owned(), names: list });
        }
    };
    if let Some(map) = v.get("SNG_CONTRIBUTORS").and_then(|c| c.as_object()) {
        let plain = |key: &str| key.replace(['_', ' '], "");
        for (label, keys) in CREDIT_ROLES {
            for (_, list) in map.iter().filter(|(key, _)| keys.contains(&plain(key).as_str())) {
                push(label, names(list));
            }
        }
        // Rôles que l'on ne connaît pas : affichés tels quels, après les autres.
        for (key, list) in map {
            if !CREDIT_ROLES.iter().any(|(_, keys)| keys.contains(&plain(key).as_str())) {
                let mut label = key.replace('_', " ");
                if let Some(first) = label.get(0..1) {
                    label = first.to_uppercase() + &label[1..];
                }
                push(&label, names(list));
            }
        }
    }
    let text = |k: &str| v.get(k).and_then(|x| x.as_str()).map(str::trim).filter(|x| !x.is_empty()).map(str::to_owned);
    Credits {
        roles,
        label: text("LABEL_NAME"),
        // « 0000-00-00 » : date inconnue, elle s'affichait telle quelle.
        release_date: ["PHYSICAL_RELEASE_DATE", "DIGITAL_RELEASE_DATE"].into_iter().filter_map(text).find(|d| !d.starts_with("0000")),
    }
}

/// Fiche « Coups de cœur » à partir de `playlist.getData` (image choisie sur Deezer comprise).
fn loved_from_gw(id: u64, v: &serde_json::Value) -> Card {
    let text = |k: &str| v.get(k).and_then(|x| x.as_str()).unwrap_or("").trim().to_owned();
    let md5 = text("PLAYLIST_PICTURE");
    let kind = Some(text("PICTURE_TYPE")).filter(|k| !k.is_empty()).unwrap_or_else(|| "playlist".into());
    let count = v.get("NB_SONG").and_then(|n| n.as_u64().or_else(|| n.as_str().and_then(|s| s.parse().ok()))).unwrap_or(0);
    Card {
        kind: "loved".into(),
        id,
        title: Some(text("TITLE")).filter(|t| !t.is_empty()).unwrap_or_else(|| "Coups de cœur".into()),
        subtitle: if count > 0 { format!("{count} titres") } else { String::new() },
        cover_url: (!md5.is_empty()).then(|| format!("https://cdn-images.dzcdn.net/images/{kind}/{md5}/500x500-000000-80-0-0.jpg")),
        owned: true,
        key: String::new(),
        explicit: false,
    }
}

/// Message d'erreur lisible. `None` : rien à afficher.
fn friendly_error(raw: &str) -> Option<String> {
    let lower = raw.to_lowercase();
    // Préparation du titre suivant (en tâche de fond) : elle sera refaite au moment de le jouer.
    if lower.starts_with("préchargement") {
        return None;
    }
    // Un message par cause : avant, tout problème de réseau donnait le même, et la vraie raison restait inconnue. Le début de
    // ceux qui passent tout seuls est connu de l'app, qui garde alors les téléchargements en attente (`networkMessages`).
    let has = |keys: &[&str]| keys.iter().any(|k| lower.contains(k));
    // « HTTP status server error (503 Service Unavailable) » : le numéro est gardé.
    let status = lower.split_once("http status ").and_then(|(_, s)| s.split_once(" error (")).and_then(|(_, s)| s.get(..3)).filter(|c| c.bytes().all(|b| b.is_ascii_digit()));
    match status {
        Some("429") => return Some("Trop de demandes à Deezer d'un coup. Réessaie dans un instant.".into()),
        Some(code) if code.starts_with('5') => return Some(format!("Deezer est en panne pour le moment : HTTP {code}")),
        Some(code @ ("404" | "410")) => return Some(format!("Fichier ou page introuvable sur le serveur : HTTP {code}")),
        Some(code) => return Some(format!("Le serveur a refusé la demande : HTTP {code}")),
        None => {}
    }
    // Formulations précises de reqwest / hyper / rustls / iOS. Plus de « connect », « tls » ou « eof » seuls : ils attrapaient
    // aussi « déconnecté », « session déconnectée »… et les affichaient comme un problème de réseau.
    const CAUSES: &[(&[&str], &str)] = &[
        (&["quota"], "Trop de demandes à Deezer d'un coup. Réessaie dans un instant."),
        (&["timed out", "deadline has elapsed"], "Connexion trop faible : Deezer n'a pas répondu à temps."),
        (&["dns error", "failed to lookup address", "network is unreachable", "network is down"], "Pas de connexion internet : adresse du serveur introuvable."),
        (&["certificate", "tls handshake", "handshake failure"], "Connexion sécurisée impossible (portail Wi-Fi, VPN ou date de l'iPhone ?)."),
        (&["connection refused", "host is unreachable", "no route to host"], "Deezer est injoignable sur ce réseau (VPN, Wi-Fi qui bloque ?)."),
        (
            &["connection reset", "connection closed", "connection aborted", "broken pipe", "reset by peer", "unexpected eof", "connection was not connected", "incompletemessage"],
            "Connexion coupée pendant l'échange avec Deezer. Réessaie.",
        ),
        (&["error decoding response body"], "Réponse illisible de Deezer (portail Wi-Fi à valider, maintenance ?)."),
        (&["error sending request", "error trying to connect", "request or response body error"], "Connexion trop faible pour joindre Deezer. Réessaie quand le réseau sera meilleur."),
        (&["flux interrompu avant la fin"], "Lecture arrêtée : la connexion a coupé avant la fin du titre."),
        // Le numéro reste : l'app y reconnaît le manque de place (`isOutOfSpace`).
        (&["os error 28"], "Stockage de l'iPhone plein (os error 28)."),
        (&["data_error"], "Introuvable chez Deezer (contenu retiré ?)."),
        (&["valid_token_required", "need_user_auth", "invalid csrf", "invalid api token"], "Session Deezer à renouveler. Réessaie ; si ça continue, reconnecte-toi."),
    ];
    if let Some((_, text)) = CAUSES.iter().find(|(keys, _)| has(keys)) {
        return Some((*text).into());
    }
    // Cause inconnue : le détail technique est gardé, précédé de ce qui a échoué.
    const KINDS: &[(&str, &str)] = &[
        ("erreur gateway: ", "Erreur de Deezer : "),
        ("json: ", "Réponse inattendue de Deezer : "),
        ("décodage: ", "Fichier audio abîmé ou illisible : "),
        ("périphérique audio: ", "Sortie audio indisponible : "),
        ("http: ", "Erreur de réseau : "),
    ];
    let renamed = KINDS.iter().find_map(|(from, to)| raw.strip_prefix(from).map(|rest| format!("{to}{rest}")));
    let raw = renamed.as_deref().unwrap_or(raw);
    // Adresse retirée du message (jeton de session, adresse signée du fichier) : « … for url (…) ».
    let mut text = raw.to_owned();
    while let Some(start) = text.find(" for url (") {
        let end = text[start..].find(')').map_or(text.len(), |i| start + i + 1);
        text.replace_range(start..end, "");
    }
    Some(text)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Profil pas encore connu (lancement sans réseau) : le seul fichier, jamais un choix entre deux.
    #[test]
    fn unknown_profile_only_gets_the_single_history() {
        let dir = std::env::temp_dir().join(format!("dz-history-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        assert_eq!(history_file(&dir, 0), None);
        std::fs::write(dir.join("7.json"), "").unwrap();
        std::fs::write(dir.join("7.tmp"), "").unwrap();
        assert_eq!(history_file(&dir, 0), Some(dir.join("7.json")));
        assert_eq!(history_file(&dir, 8), Some(dir.join("8.json")));
        std::fs::write(dir.join("8.json"), "").unwrap();
        assert_eq!(history_file(&dir, 0), None);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// Pause demandée pendant qu'on attend Deezer : la file arrive en pause ; pas celle d'une demande faite après.
    #[test]
    fn a_pause_asked_while_deezer_answers_is_kept() {
        struct Quiet;
        impl Listener for Quiet {
            fn on_event(&self, _: Event) {}
        }
        let dir = std::env::temp_dir().join(format!("dz-pause-{}", std::process::id()));
        let path = |name: &str| dir.join(name).to_string_lossy().into_owned();
        let core = Core::new(Box::new(Quiet), path("cache"), path("downloads")).unwrap();
        // File vide : ignorée par le lecteur, seule la pause compte ici.
        let paused_after = |play| {
            core.player.shared.paused.store(false, Ordering::Relaxed);
            core.launch(play, PlayerCmd::PlayQueue { tracks: vec![], index: 0, context: None }).unwrap();
            core.player.shared.paused.load(Ordering::Relaxed)
        };
        let play = core.new_play();
        core.pause().unwrap();
        assert!(paused_after(play));
        assert!(!paused_after(core.new_play()), "demande plus récente que la pause");
        core.pause().unwrap();
        core.resume().unwrap();
        assert!(!paused_after(core.play_gen.load(Ordering::SeqCst)), "lecture redemandée");
        drop(core);
        let _ = std::fs::remove_dir_all(&dir);
    }

    fn info(id: i64) -> TrackInfo {
        TrackInfo {
            id,
            title: "Titre".into(),
            artist: "Artiste".into(),
            album: "Album".into(),
            duration_s: 100,
            cover_url: None,
            track_token: None,
            quality: None,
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

    #[test]
    fn credits_are_ordered_merged_and_cleaned() {
        let v = serde_json::json!({
            "SNG_CONTRIBUTORS": {
                "producer": ["Prod A"],
                "main_artist": ["Artiste"],
                "author": ["Auteur"],
                "lyricist": ["Auteur", "Autre"],
                "artist": ["Artiste"],
                "mixingengineer": ["Mix A"],
                "mixing_second_engineer": ["Mix B"],
                "vocal_coach": [" Coach "],
                "composer": []
            },
            "LABEL_NAME": "Label",
            "PHYSICAL_RELEASE_DATE": "0000-00-00",
            "DIGITAL_RELEASE_DATE": "2024-01-02"
        });
        let c = parse_credits(&v);
        let roles: Vec<_> = c.roles.iter().map(|r| r.role.as_str()).collect();
        assert_eq!(roles, ["Artiste", "Paroles", "Production", "Mixage", "Vocal coach"]);
        assert_eq!(c.roles[1].names, ["Auteur", "Autre"]);
        assert_eq!((c.roles[0].names.len(), c.roles[3].names.len()), (1, 2));
        assert_eq!(c.roles[4].names, ["Coach"]);
        assert_eq!(c.label.as_deref(), Some("Label"));
        assert_eq!(c.release_date.as_deref(), Some("2024-01-02"));
    }

    #[test]
    fn loved_card_uses_the_picture_chosen_on_deezer() {
        let v = serde_json::json!({ "TITLE": "Coups de cœur", "PLAYLIST_PICTURE": "abc", "PICTURE_TYPE": "playlist", "NB_SONG": "42" });
        let c = loved_from_gw(7, &v);
        assert_eq!(c.kind, "loved");
        assert_eq!(c.subtitle, "42 titres");
        assert_eq!(c.cover_url.as_deref(), Some("https://cdn-images.dzcdn.net/images/playlist/abc/500x500-000000-80-0-0.jpg"));
        assert!(loved_from_gw(7, &serde_json::json!({})).cover_url.is_none());
    }

    #[test]
    fn api_errors_are_readable() {
        let e = CoreError::from(dz_api::DeezerError::InvalidArl);
        assert!(!e.to_string().is_empty());
    }

    #[test]
    fn errors_are_readable_and_prefetch_is_silent() {
        assert_eq!(friendly_error("préchargement: http: error sending request for url (https://media.deezer.com/v1/get_url)"), None);
        // Une cause, un message. Ceux du premier groupe laissent les téléchargements en attente au lieu de les mettre en échec :
        // leur début est dans `networkMessages` (BackgroundDownloadManager.swift).
        for (raw, start) in [
            ("http: error sending request for url (x)", "Connexion trop faible"),
            (dz_api::DeezerError::Unreachable.to_string().as_str(), "Connexion trop faible"),
            ("http: error sending request: operation timed out", "Connexion trop faible : Deezer n'a pas répondu"),
            ("http: error decoding response body: operation timed out", "Connexion trop faible : Deezer n'a pas répondu"),
            ("http: error sending request: client error (Connect): dns error: failed to lookup address information", "Pas de connexion internet"),
            ("http: error sending request: client error (Connect): invalid peer certificate: Expired", "Connexion sécurisée impossible"),
            ("http: error sending request: client error (Connect): tcp connect error: Connection refused (os error 61)", "Deezer est injoignable"),
            ("http: error sending request: connection error: Connection reset by peer (os error 54)", "Connexion coupée"),
            ("http: error decoding response body for url (https://x/?api_token=s)", "Réponse illisible de Deezer"),
            ("http: HTTP status server error (503 Service Unavailable) for url (x)", "Deezer est en panne pour le moment : HTTP 503"),
            ("erreur gateway: {\"QUOTA_ERROR\":\"Quota exceeded\"}", "Trop de demandes à Deezer"),
            ("http: HTTP status client error (429 Too Many Requests) for url (x)", "Trop de demandes à Deezer"),
            // Ceux-ci ne passent pas tout seuls.
            ("http: HTTP status client error (403 Forbidden) for url (https://x/?api_token=secret)", "Le serveur a refusé la demande : HTTP 403"),
            ("http: HTTP status client error (404 Not Found) for url (x)", "Fichier ou page introuvable sur le serveur : HTTP 404"),
            ("erreur gateway: {\"DATA_ERROR\":\"no data\"}", "Introuvable chez Deezer"),
            ("erreur gateway: playlist incomplète (réseau), réessaie", "Erreur de Deezer : playlist incomplète"),
            ("stockage : No space left on device (os error 28)", "Stockage de l'iPhone plein (os error 28)"),
            ("décodage: flux interrompu avant la fin", "Lecture arrêtée"),
            ("décodage: aucune piste audio", "Fichier audio abîmé ou illisible : aucune piste audio"),
        ] {
            let text = friendly_error(raw).unwrap();
            assert!(text.starts_with(start) && !text.contains("url") && !text.contains("secret"), "{raw} → {text}");
        }
        // Une cause inconnue garde son détail, sans l'adresse.
        assert_eq!(friendly_error("http: error following redirect for url (https://x/?api_token=secret)").as_deref(), Some("Erreur de réseau : error following redirect"));
        assert_eq!(friendly_error("Lecture interrompue, nouvelle tentative…").as_deref(), Some("Lecture interrompue, nouvelle tentative…"));
        // Plus confondu avec un problème de réseau.
        assert_eq!(friendly_error("Session déconnectée").as_deref(), Some("Session déconnectée"));
    }

    #[test]
    fn missing_credits_give_empty_roles() {
        let c = parse_credits(&serde_json::json!({}));
        assert!(c.roles.is_empty() && c.label.is_none() && c.release_date.is_none());
    }

    /// Dernière sortie demandée pendant la recherche : jamais attendue par les résultats, jamais donnée à un autre artiste.
    #[tokio::test]
    async fn latest_release_is_asked_once_and_only_for_its_artist() {
        let card = ApiCard { explicit: true, kind: "album", id: 70, title: "Z".into(), subtitle: String::new(), cover_url: None, owned: false, date: String::new(), group: "", key: String::new() };
        let slot = LatestSlot::default();
        let first = latest_cell(&slot, 7);
        assert!(latest_ready(&slot, 7).is_none(), "pas encore arrivée : les résultats ne l'attendent pas");
        assert!(first.get_or_try_init(|| async { Err::<Option<ApiCard>, ()>(()) }).await.is_err());
        first.get_or_try_init(|| async { Ok::<_, ()>(Some(card)) }).await.unwrap();
        assert!(Arc::ptr_eq(&first, &latest_cell(&slot, 7)), "même artiste : pas redemandée");
        assert_eq!(latest_ready(&slot, 7).unwrap().id, 70);
        assert!(latest_ready(&slot, 8).is_none(), "autre artiste");
        assert!(latest_cell(&slot, 8).get().is_none());
    }

    #[test]
    fn track_cache_forgets_oldest_first() {
        let known: Known = Arc::default();
        remember(&known, (0..MAX_TRACKS as i64).map(info).collect());
        remember(&known, vec![info(-1), info(-2)]);
        let known = known.lock().unwrap();
        assert_eq!(known.tracks.len(), MAX_TRACKS);
        assert!(known.contains_key(&-1) && known.contains_key(&-2));
        assert!(!known.contains_key(&0) && !known.contains_key(&1));
        assert!(known.contains_key(&2));
    }

    #[test]
    fn track_cache_keeps_a_whole_large_list() {
        let known: Known = Arc::default();
        remember(&known, vec![info(-1)]);
        remember(&known, (0..(MAX_TRACKS as i64 + 100)).map(info).collect());
        let known = known.lock().unwrap();
        assert_eq!(known.tracks.len(), MAX_TRACKS + 100);
        assert!(!known.contains_key(&-1));
    }
}

// --- Sortie du son sur iPhone : fonctions C brutes appelées par AVAudioEngine (voir `AudioOutput.swift`).
// Hors UniFFI : la première est appelée sur le thread temps réel d'iOS, qui ne doit ni allouer ni attendre.

/// Remplit `frames` trames gauche et droite avec le son du moteur (silence s'il n'y a rien à jouer).
#[cfg(target_os = "ios")]
#[no_mangle]
pub extern "C" fn dz_render(left: *mut f32, right: *mut f32, frames: u32) {
    // SAFETY: AVAudioEngine fournit deux tampons de `frames` échantillons, valides pendant l'appel.
    unsafe { dz_audio::ios_render(left, right, frames) }
}

/// Appelée par Swift juste avant de (re)démarrer AVAudioEngine : le son repart en fondu (pas de clic).
#[cfg(target_os = "ios")]
#[no_mangle]
pub extern "C" fn dz_output_restarting() {
    dz_audio::ios_output_restarting();
}

/// Fonctions Swift qui démarrent et arrêtent AVAudioEngine, appelées par le moteur (lecture, pause, nouveau titre).
#[cfg(target_os = "ios")]
#[no_mangle]
pub extern "C" fn dz_output_set_hooks(start: Option<extern "C" fn()>, stop: Option<extern "C" fn()>) {
    if let (Some(start), Some(stop)) = (start, stop) {
        dz_audio::ios_set_output_hooks(start, stop);
    }
}
