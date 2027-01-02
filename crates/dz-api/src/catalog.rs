//! Catalogue : bibliothèque de l'utilisateur, playlists, albums, artistes, Flow, favoris.
//!
//! Parsing volontairement tolérant (`serde_json::Value`) : les noms de champs viennent de
//! l'API web non documentée de Deezer et n'ont pas pu être vérifiés ici contre le service réel.

use std::sync::OnceLock;

use futures_util::future::BoxFuture;
use futures_util::FutureExt;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::{DeezerClient, DeezerError, RawTrack, Result, TrackInfo};

/// Titres aimés gardés sur l'appareil : compte, date de lecture, puis chaque fiche avec son jeton de lecture et son titre de
/// remplacement (que `TrackInfo` n'écrit pas toujours).
/// Dernier élément : version du contenu. Fichier sans lui (avant `TrackInfo::explicit`) : illisible, donc tout est relu.
type KeptLoved = (u64, u64, Vec<(TrackInfo, Option<String>, Option<i64>)>, u8);

/// Fiche d'un titre aimé à garder sur l'appareil. Sinon redemandée à chaque fois : titre pas encore lisible (il peut sortir
/// d'une minute à l'autre) et MP3 importé (renommé depuis un autre appareil).
fn keepable(t: &TrackInfo) -> bool {
    t.id > 0 && !t.restricted
}

/// Une ligne de paroles ; `ms` est l'instant d'affichage (0 si non synchronisée).
#[derive(Debug, Clone, Serialize)]
pub struct LyricLine {
    pub ms: u64,
    pub text: String,
}

/// Paroles d'un titre sur le service récent de Deezer : lignes synchronisées, sinon le texte seul.
/// Dernière sortie d'un artiste (en tête de la recherche) : la plus récente où il est artiste principal, singles compris.
const PIPE_ARTIST_LATEST: &str = "query ArtistLatest($artistId: String!) { artist(artistId: $artistId) { albums(first: 1, order: RELEASE_DATE, roles: [MAIN], mode: ALL) { edges { node { id displayTitle isExplicit releaseDate type subtypes { isCompilation } cover { md5 } } } } } }";

/// « Écouté récemment » du site de Deezer : seulement le type et le numéro de chaque élément (voir `add_flow_to_recent`).
const PIPE_RECENT: &str = "query RecentlyPlayed { me { recentlyPlayed(first: 40) { edges { node { __typename ... on Album { id } ... on Artist { id } ... on Playlist { id } ... on Podcast { id } ... on FlowConfig { id } } } } } }";
const PIPE_LYRICS: &str = "query TrackLyrics($trackId: String!) { track(trackId: $trackId) { id lyrics { id text copyright synchronizedLines { line milliseconds duration } } } }";

/// Titres aimés coupés par le réseau en cours de route (message traduit par les apps).
const LOVED_INCOMPLETE: &str = "titres aimés incomplets (réseau), réessaie";

/// Lignes synchronisées (« ligne, durée chantée en ms ») avec une ligne vide à chaque passage sans voix : avant le premier mot
/// (4 s au moins), et quand la ligne suivante part plus de 5 s après la fin de celle-ci. Les lignes vides de Deezer sont gardées.
pub(crate) fn with_breaks(lines: Vec<(LyricLine, u64)>) -> Vec<LyricLine> {
    let blank = |l: &LyricLine| l.text.trim().is_empty();
    let mut out: Vec<LyricLine> = Vec::with_capacity(lines.len() + 4);
    // Fin du chant jusqu'ici, et silence minimal pour montrer une pause. Deux voix à la fois : la fin la plus tardive (un
    // chœur court pendant une longue ligne ne marque pas une pause).
    let mut sung = Some((0, 4000));
    let mut end = 0;
    for (line, duration) in lines {
        if let Some((end, gap)) = sung.filter(|_| !blank(&line)) {
            if line.ms > end + gap {
                out.push(LyricLine { ms: end, text: String::new() });
            }
        }
        // Deux lignes vides de suite : un seul passage.
        if blank(&line) && out.last().is_some_and(blank) {
            continue;
        }
        end = end.max(line.ms + duration);
        sung = (!blank(&line) && duration > 0).then_some((end, 5000));
        out.push(line);
    }
    out
}

/// Réponse finale quand le service récent n'a rien donné (`failed` : son erreur), et l'ancien non plus, qui n'a pas toutes les
/// paroles. Le récent a dit qu'il n'en a pas : c'est sûr. Injoignable ou en panne : on ne sait pas. Avant, une erreur passagère
/// passait pour « pas de paroles », et effaçait celles gardées avec un titre téléchargé.
fn either_lyrics(failed: Option<DeezerError>, old: Option<Lyrics>) -> Result<Option<Lyrics>> {
    let none = |m: &str| ["exist", "found", "no lyrics"].iter().any(|k| m.to_lowercase().contains(k));
    match failed {
        Some(e) if old.is_none() && !matches!(&e, DeezerError::Gateway(m) if none(m)) => Err(e),
        _ => Ok(old),
    }
}

/// Réponse du service récent : `None` s'il n'a pas de paroles pour ce titre.
fn lyrics_from_pipe(data: &Value) -> Option<Lyrics> {
    let l = data.pointer("/track/lyrics").filter(|v| !v.is_null())?;
    let copyright = vs(l, "copyright");
    let synced: Vec<(LyricLine, u64)> = l
        .get("synchronizedLines")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter(|x| x.get("milliseconds").is_some_and(|m| !m.is_null())).map(|x| (LyricLine { ms: vn(x, "milliseconds"), text: vs(x, "line") }, vn(x, "duration"))).collect())
        .unwrap_or_default();
    if synced.iter().any(|(x, _)| !x.text.trim().is_empty()) {
        return Some(Lyrics { synced: true, lines: with_breaks(synced), copyright, source: "deezer" });
    }
    let text = vs(l, "text");
    if text.trim().is_empty() {
        return None;
    }
    let lines = text.lines().map(|t| LyricLine { ms: 0, text: t.to_owned() }).collect();
    Some(Lyrics { synced: false, lines, copyright, source: "deezer" })
}

#[derive(Debug, Clone, Serialize, Default)]
pub struct Lyrics {
    /// Vrai si les lignes portent un horodatage exploitable.
    pub synced: bool,
    pub lines: Vec<LyricLine>,
    pub copyright: String,
    /// Provenance : "deezer", ou une source de secours : "lrclib" (voir `lyrics_lrclib`), "genius" (voir `lyrics_genius`).
    pub source: &'static str,
}

#[derive(Debug, Clone, Serialize)]
pub struct Card {
    /// "playlist" | "album" | "artist"
    pub kind: &'static str,
    pub id: u64,
    pub title: String,
    pub subtitle: String,
    pub cover_url: Option<String>,
    /// Playlist créée par l'utilisateur lui-même (donc supprimable).
    pub owned: bool,
    /// Date de sortie (AAAA-MM-JJ), pour les sorties d'un artiste.
    pub date: String,
    /// "album" | "single" | "compilation" | "" (discographie d'un artiste).
    pub group: &'static str,
    /// Identifiant texte pour les éléments qui n'ont pas d'identifiant numérique (mixes : « new-releases », genres : « channels/french-rap »).
    pub key: String,
    /// Paroles explicites : renseigné pour les sorties d'un artiste (« Dernière sortie » de la recherche).
    pub explicit: bool,
}

#[derive(Debug, Clone, Serialize, Default)]
pub struct SearchResults {
    pub tracks: Vec<TrackInfo>,
    pub albums: Vec<Card>,
    pub artists: Vec<Card>,
    pub playlists: Vec<Card>,
    /// Podcasts (rubrique `SHOW`), montrés seulement si l'option Podcasts est allumée.
    pub podcasts: Vec<Card>,
    /// L'artiste cherché, s'il y en a un (fiche en tête des résultats) ; il est aussi le premier de `artists`.
    pub top_artist: Option<Card>,
}

#[derive(Debug, Clone, Serialize)]
pub struct Collection {
    pub kind: String,
    pub id: u64,
    /// Playlist créée par l'utilisateur lui-même : on peut en retirer des titres.
    pub owned: bool,
    /// Playlist publique (« STATUS » 0) ou collaborative (2) sur Deezer : son lien peut être partagé. Privée (1) ou autre
    /// page : `false`.
    pub public: bool,
    pub title: String,
    pub subtitle: String,
    pub cover_url: Option<String>,
    pub tracks: Vec<TrackInfo>,
    /// Discographie de l'artiste, de la plus récente à la plus ancienne (vide pour les autres types).
    pub albums: Vec<Card>,
    /// Albums d'autres artistes où il est en featuring (« Apparaît dans »), du plus récent au plus ancien.
    pub appears_on: Vec<Card>,
    /// Dernière sortie mise en avant (page artiste).
    pub latest: Option<Card>,
    /// Artistes similaires (page artiste).
    pub related: Vec<Card>,
    /// Date de sortie « AAAA-MM-JJ » (page album), affichée dans l'en-tête.
    pub release_date: Option<String>,
    /// Artistes principaux (page album) : leur nom mène à leur page, au choix s'ils sont plusieurs (album en commun).
    pub artists: Vec<Card>,
}

/// 1234567 -> « 1 234 567 » (espace insécable fine).
fn group_digits(n: u64) -> String {
    let s = n.to_string();
    let mut out = String::new();
    for (i, c) in s.chars().enumerate() {
        if i > 0 && (s.len() - i) % 3 == 0 {
            out.push('\u{202f}');
        }
        out.push(c);
    }
    out
}

/// Une section de la page d'accueil (ou d'une page de genre) de Deezer.
#[derive(Debug, Clone, Serialize)]
pub struct Section {
    /// Catégorie stable (« recent », « mixes », « curated »…) : c'est elle que l'utilisateur active, masque ou réordonne,
    /// car les titres et identifiants de section changent à chaque chargement.
    pub kind: &'static str,
    pub title: String,
    pub items: Vec<Card>,
}

/// Page d'un genre ou d'une catégorie : titre + sections.
#[derive(Debug, Clone, Serialize)]
pub struct PageView {
    pub title: String,
    pub sections: Vec<Section>,
}

/// Catégorie d'une section d'après son identifiant technique (module_type + content_source).
fn section_kind(tech: &str) -> &'static str {
    let field = |name: &str| tech.split(',').find_map(|p| p.strip_prefix(name)).unwrap_or("");
    let (module, source) = (field("module_type="), field("content_source="));
    match (source, module) {
        ("recently-played", _) => "recent",
        ("user-favorites", _) => "followed",
        ("user-suggested", _) => "playlists-for-you",
        ("unmissables-new-releases", _) => "new-releases",
        ("hundred-percent", _) => "on-repeat",
        ("similar-from-user-top", _) => "similar-artists",
        ("recommendation", "smarttracklist") => "mixes",
        ("recommendation", "channel") => "genres",
        ("recommendation", "flow") => "flow",
        (_, "track") => "track-mixes",
        (_, "podcast") => "podcasts",
        _ => "curated",
    }
}

/// Convertit un élément de page Deezer en carte ; `None` pour les types non gérés (Flow à thème…).
fn page_item_card(item: &Value, uid: u64) -> Option<Card> {
    let data = item.get("data").unwrap_or(&Value::Null);
    match vs(item, "type").as_str() {
        "album" => album_cards(std::slice::from_ref(data)).pop(),
        "artist" => artist_cards(std::slice::from_ref(data)).pop(),
        "playlist" => playlist_cards(std::slice::from_ref(data), uid).pop(),
        "smarttracklist" => {
            let key = vs(item, "id");
            if key.is_empty() {
                return None;
            }
            let cover = item.get("cover").unwrap_or(&Value::Null);
            // md5 complet : « a-a-b-c » est une mosaïque que le serveur d'images compose (le premier seul n'est que son fond uni).
            let md5 = vs(cover, "md5");
            let kind = match vs(cover, "type").as_str() { "" => "cover".to_owned(), k => k.to_owned() };
            Some(Card {
                kind: "mix",
                id: 0,
                title: vs(item, "title"),
                subtitle: Some(vs(item, "subtitle")).filter(|s| !s.is_empty()).unwrap_or_else(|| vs(item, "caption")),
                cover_url: image(&kind, &md5, 500),
                owned: false,
                date: String::new(),
                group: "",
                key,
                explicit: false,
            })
        }
        // « Mixes inspirés par » : un titre, dont l'appui lance le mix (voir `track_mix`).
        "track" => {
            let id = vs(item, "id").parse().ok().filter(|&n: &u64| n > 0)?;
            Some(Card {
                kind: "trackmix",
                id,
                title: vs(item, "title"),
                subtitle: vs(item, "subtitle"),
                cover_url: image("cover", &vs(data, "ALB_PICTURE"), 500),
                owned: false,
                date: String::new(),
                group: "",
                key: String::new(),
                explicit: false,
            })
        }
        // Podcast : affiché seulement si l'option Podcasts est allumée (l'app écarte sinon ses cartes).
        "show" => crate::podcast::podcast_card(data).or_else(|| {
            let id = vs(item, "id").parse().ok().filter(|&n: &u64| n > 0)?;
            let picture = item.get("pictures").and_then(|p| p.get(0)).unwrap_or(&Value::Null);
            Some(Card {
                kind: "podcast",
                id,
                title: vs(item, "title"),
                subtitle: "Podcast".into(),
                cover_url: image(&vs(picture, "type"), &vs(picture, "md5"), 500),
                owned: false,
                date: String::new(),
                group: "",
                key: String::new(),
                explicit: false,
            })
        }),
        "channel" => {
            let target = vs(item, "target");
            let path = target.trim_start_matches('/').to_owned();
            if path.is_empty() {
                return None;
            }
            let linked = item.get("image_linked_item").unwrap_or(&Value::Null);
            Some(Card {
                kind: "channel",
                id: 0,
                title: vs(item, "title"),
                subtitle: "Genre".into(),
                cover_url: image(&vs(linked, "type"), &vs(linked, "md5"), 500),
                owned: false,
                date: String::new(),
                group: "",
                key: path,
                explicit: false,
            })
        }
        _ => None,
    }
}

/// « Écouté récemment » : Flow, que la page d'accueil de Deezer n'y met jamais (son site, si), à la même place que sur le
/// site : devant le premier élément qui le suit là-bas et que la rangée contient. Les Flow à thème (Chill…) sont laissés
/// de côté : l'app ne sait pas les lancer.
fn add_flow_to_recent(sections: &mut [Section], recent: &Value) {
    let Some(sec) = sections.iter_mut().find(|s| s.kind == "recent") else { return };
    let nodes: Vec<&Value> = recent
        .pointer("/me/recentlyPlayed/edges")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(|e| e.get("node")).collect())
        .unwrap_or_default();
    let Some(at) = nodes.iter().position(|n| vs(n, "__typename") == "FlowConfig" && vs(n, "id") == "default") else { return };
    if sec.items.iter().any(|c| c.kind == "flow") {
        return;
    }
    let pos = nodes[at + 1..]
        .iter()
        .find_map(|n| {
            let kind = match vs(n, "__typename").as_str() {
                "Album" => "album",
                "Artist" => "artist",
                "Playlist" => "playlist",
                "Podcast" => "podcast",
                _ => return None,
            };
            let id: u64 = vs(n, "id").parse().ok()?;
            sec.items.iter().position(|c| c.kind == kind && c.id == id)
        })
        .unwrap_or(sec.items.len());
    let flow = Card { kind: "flow", id: 0, title: "Flow".into(), subtitle: String::new(), cover_url: None, owned: false, date: String::new(), group: "", key: String::new(), explicit: false };
    sec.items.insert(pos, flow);
}

fn parse_sections(v: &Value, uid: u64) -> Vec<Section> {
    v.get("sections")
        .and_then(Value::as_array)
        .map(|secs| {
            secs.iter()
                .filter_map(|s| {
                    let items: Vec<Card> = s
                        .get("items")
                        .and_then(Value::as_array)
                        .map(|a| a.iter().filter_map(|i| page_item_card(i, uid)).collect())
                        .unwrap_or_default();
                    // Sections sans élément gérable (podcasts, Flow à thème…) : ignorées.
                    if items.is_empty() {
                        return None;
                    }
                    let kind = section_kind(&vs(s, "section_id"));
                    Some(Section { kind, title: vs(s, "title"), items })
                })
                .collect()
        })
        .unwrap_or_default()
}

/// Adresse deezer.com contenue dans ce texte (le partage de l'app Deezer met une phrase devant le lien).
fn deezer_url(text: &str) -> Option<url::Url> {
    text.split_whitespace().filter(|w| w.contains("deezer.com/")).find_map(|w| {
        let path = w.split_once("://").map_or(w, |(_, rest)| rest);
        let url = url::Url::parse(&format!("https://{path}")).ok()?;
        let host = url.host_str()?;
        (host == "deezer.com" || host.ends_with(".deezer.com")).then_some(url)
    })
}

/// Page désignée par une adresse deezer.com : « /fr/album/302127 » donne (« album », 302127).
fn link_target(url: &url::Url) -> Option<(&'static str, u64)> {
    let parts: Vec<&str> = url.path_segments()?.collect();
    parts.windows(2).find_map(|w| {
        let kind = ["track", "album", "playlist", "artist", "show", "episode"].into_iter().find(|k| *k == w[0])?;
        Some((kind, w[1].parse().ok()?))
    })
}

pub(crate) fn vs(v: &Value, k: &str) -> String {
    match v.get(k) {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Number(n)) => n.to_string(),
        _ => String::new(),
    }
}

pub(crate) fn vi(v: &Value, k: &str) -> i64 {
    vs(v, k).parse().unwrap_or(0)
}

fn vn(v: &Value, k: &str) -> u64 {
    vs(v, k).parse().unwrap_or(0)
}

pub(crate) fn image(kind: &str, md5: &str, size: u32) -> Option<String> {
    (!md5.is_empty())
        .then(|| format!("https://cdn-images.dzcdn.net/images/{kind}/{md5}/{size}x{size}-000000-80-0-0.jpg"))
}

/// Comme `data`, mais sort la liste de la réponse au lieu de la recopier (la réponse n'en a plus besoin).
fn take_data(v: &mut Value, key: &str) -> Vec<Value> {
    match v.get_mut(key).and_then(|x| x.get_mut("data")).map(Value::take) {
        Some(Value::Array(list)) => list,
        _ => Vec::new(),
    }
}

fn data<'a>(v: &'a Value, key: &str) -> &'a [Value] {
    v.get(key)
        .and_then(|x| x.get("data"))
        .and_then(Value::as_array)
        .map(Vec::as_slice)
        .unwrap_or(&[])
}

/// Remarques de chargement (par ex. « playlist de 2 480 titres : seulement 2 000 reçus ») : l'application les ajoute à son journal de diagnostic.
static NOTES: std::sync::Mutex<Vec<String>> = std::sync::Mutex::new(Vec::new());

pub(crate) fn note(msg: String) {
    if let Ok(mut n) = NOTES.lock() {
        if n.len() < 20 {
            n.push(msg);
        }
    }
}

/// Récupère (et vide) les remarques de chargement.
pub fn drain_notes() -> Vec<String> {
    NOTES.lock().map(|mut n| std::mem::take(&mut *n)).unwrap_or_default()
}

/// Complète `songs` page après page : `fetch(début)` renvoie la page suivante (`None` = indisponible).
/// Total connu : on va jusqu'à lui. Total inconnu (0) : on continue tant qu'une page n'est pas vide. `max` borne le tout.
/// `false` : une page n'a pas pu être lue (réseau…) ; la liste peut être incomplète.
async fn collect_pages<'a, F>(songs: &mut Vec<Value>, total: usize, max: usize, mut fetch: F) -> bool
where
    F: FnMut(usize) -> BoxFuture<'a, Option<Vec<Value>>>,
{
    let mut last = songs.len();
    while last > 0 && songs.len() < max && (total == 0 || songs.len() < total) {
        let Some(more) = fetch(songs.len()).await else { return false }; // la suite est indisponible : on garde ce qui est déjà là
        last = more.len();
        songs.extend(more);
    }
    true
}

/// Lignes d'une réponse paginée : `{ "data": [...] }` ou directement un tableau.
fn rows(v: &Value) -> Vec<Value> {
    v.get("data").and_then(Value::as_array).or_else(|| v.as_array()).cloned().unwrap_or_default()
}

/// Lu directement depuis le JSON reçu, sans le recopier. Avant, chaque titre était cloné entier avant d'être lu : pour une
/// playlist de 3 000 titres, ~80 ms au lieu de ~15 ms, sur un des deux fils que le lecteur utilise aussi.
fn tracks(items: &[Value]) -> Vec<TrackInfo> {
    items
        .iter()
        .filter_map(|x| RawTrack::deserialize(x).ok())
        .map(Into::into)
        .collect()
}

/// Flow et mixes : Deezer n'y met souvent que l'artiste principal, leurs fiches restent à compléter.
fn main_artist_only(mut list: Vec<TrackInfo>) -> Vec<TrackInfo> {
    list.iter_mut().for_each(|t| t.full_artists = false);
    list
}

/// « STATUS » d'une playlist (0 publique, 1 privée, 2 collaborative), nombre ou texte ; absent : `None` (jamais pris
/// pour « publique »).
fn playlist_status(d: &Value) -> Option<u64> {
    d.get("STATUS").and_then(|s| s.as_u64().or_else(|| s.as_str()?.trim().parse().ok()))
}

/// L'en-tête `d` décrit-il exactement cette copie d'une playlist ? L'empreinte de Deezer (`CHECKSUM`) est le MD5 du numéro
/// de la playlist suivi de ceux de ses titres, dans l'ordre : recalculée ici, elle prouve que rien n'a bougé. Si Deezer la
/// change un jour, elle ne correspond plus et la playlist est simplement relue en entier.
fn same_playlist(d: &Value, id: u64, title: &str, subtitle: &str, cover: Option<&str>, ids: &[i64]) -> bool {
    use md5::{Digest, Md5};
    let mut md5 = Md5::new();
    md5.update(id.to_string());
    for id in ids {
        md5.update(id.to_string());
    }
    let sum: String = md5.finalize().iter().map(|b| format!("{b:02x}")).collect();
    let kind = match vs(d, "PICTURE_TYPE") {
        k if k.is_empty() => "playlist".to_owned(),
        k => k,
    };
    vs(d, "CHECKSUM").eq_ignore_ascii_case(&sum)
        && vs(d, "TITLE") == title
        && format!("Playlist · {}", vs(d, "PARENT_USERNAME")) == subtitle
        && image(&kind, &vs(d, "PLAYLIST_PICTURE"), 1000).as_deref() == cover
}

/// Même nombre de titres, même nom, même artiste, même pochette. La fiche d'un album n'a pas d'empreinte de ses titres.
fn same_album(d: &Value, title: &str, subtitle: &str, cover: Option<&str>, count: usize) -> bool {
    vn(d, "NUMBER_TRACK") == count as u64
        && vs(d, "ALB_TITLE") == title
        && format!("Album · {}", vs(d, "ART_NAME")) == subtitle
        && image("cover", &vs(d, "ALB_PICTURE"), 1000).as_deref() == cover
}

fn playlist_cards(items: &[Value], uid: u64) -> Vec<Card> {
    items
        .iter()
        .map(|p| {
            let kind = match vs(p, "PICTURE_TYPE").as_str() {
                "" => "playlist".to_owned(),
                k => k.to_owned(),
            };
            Card {
                kind: "playlist",
                id: vn(p, "PLAYLIST_ID"),
                title: vs(p, "TITLE"),
                subtitle: match vn(p, "NB_SONG") {
                    0 => "Playlist".into(),
                    n => format!("{n} titres"),
                },
                cover_url: image(&kind, &vs(p, "PLAYLIST_PICTURE"), 500),
                owned: uid != 0 && vn(p, "PARENT_USER_ID") == uid,
                date: String::new(),
                group: "",
                key: String::new(),
                explicit: false,
            }
        })
        .filter(|c| c.id != 0)
        .collect()
}

fn album_cards(items: &[Value]) -> Vec<Card> {
    items
        .iter()
        .map(|a| Card {
            kind: "album",
            id: vn(a, "ALB_ID"),
            title: vs(a, "ALB_TITLE"),
            subtitle: vs(a, "ART_NAME"),
            cover_url: image("cover", &vs(a, "ALB_PICTURE"), 500),
            owned: false,
            date: String::new(),
            group: "",
            key: String::new(),
            explicit: false,
        })
        .filter(|c| c.id != 0)
        .collect()
}

/// Place d'une sortie dans la discographie d'un artiste.
#[derive(PartialEq)]
enum ReleaseRole {
    /// Son album (seul ou en duo).
    Own,
    /// Album d'un autre artiste où il est en featuring : « Apparaît dans ».
    Featured,
    /// Compilation d'autres artistes, sortie non officielle… : pas affichée.
    Other,
}

/// `ROLE_ID` de `album.getDiscography` : 0 = artiste principal, 5 = featuring. Absent (repli sur les albums de la page
/// artiste) : sa sortie.
fn release_role(a: &Value, artist: u64) -> ReleaseRole {
    let compilation = vs(a, "TYPE") == "2" || a.pointer("/SUBTYPES/isCompilation").and_then(Value::as_bool).unwrap_or(false);
    let official = match a.get("ARTISTS_ALBUMS_IS_OFFICIAL") {
        Some(Value::Bool(b)) => *b,
        Some(v) => !matches!(v.as_str(), Some("0") | Some("false")) && v.as_u64() != Some(0),
        None => true,
    };
    let main = vn(a, "ART_ID");
    match vs(a, "ROLE_ID").as_str() {
        _ if main == artist => ReleaseRole::Own,
        "" | "0" if official && !compilation => ReleaseRole::Own,
        "5" if !compilation => ReleaseRole::Featured,
        _ => ReleaseRole::Other,
    }
}

/// Sortie d'un artiste : sous-titre « Album · 2025 », groupe et date pour le tri et le classement.
/// Sortie renvoyée par GraphQL (voir `artist_latest`), présentée comme celles de la discographie (`release_card`).
fn latest_card(n: &Value) -> Option<Card> {
    let id = n.get("id").and_then(Value::as_str).and_then(|s| s.parse().ok()).filter(|&id: &u64| id != 0)?;
    let date = n.get("releaseDate").and_then(Value::as_str).and_then(|d| d.get(..10)).unwrap_or("").to_owned();
    let compilation = n.pointer("/subtypes/isCompilation").and_then(Value::as_bool).unwrap_or(false);
    let (group, label) = match n.get("type").and_then(Value::as_str).unwrap_or("") {
        _ if compilation => ("compilation", "Compilation"),
        "SINGLES" => ("single", "Single"),
        "EP" => ("single", "EP"),
        _ => ("album", "Album"),
    };
    let year = date.get(..4).unwrap_or("");
    Some(Card {
        kind: "album",
        id,
        title: vs(n, "displayTitle"),
        subtitle: if year.is_empty() { label.to_owned() } else { format!("{label} · {year}") },
        cover_url: image("cover", n.pointer("/cover/md5").and_then(Value::as_str).unwrap_or(""), 500),
        owned: false,
        date,
        group,
        key: String::new(),
        explicit: n.get("isExplicit").and_then(Value::as_bool).unwrap_or(false),
    })
}

fn release_card(a: &Value) -> Option<Card> {
    let id = vn(a, "ALB_ID");
    if id == 0 {
        return None;
    }
    let date = crate::pick_release_date([Some(&vs(a, "ORIGINAL_RELEASE_DATE")), Some(&vs(a, "DIGITAL_RELEASE_DATE")), None]).unwrap_or_default();
    let compilation = a.pointer("/SUBTYPES/isCompilation").and_then(Value::as_bool).unwrap_or(false);
    let (group, label) = match vs(a, "TYPE").as_str() {
        _ if compilation => ("compilation", "Compilation"),
        "2" => ("compilation", "Compilation"),
        "0" => ("single", "Single"),
        "3" => ("single", "EP"),
        _ => ("album", "Album"),
    };
    let year = date.get(..4).unwrap_or("");
    Some(Card {
        kind: "album",
        id,
        title: vs(a, "ALB_TITLE"),
        subtitle: if year.is_empty() { label.to_owned() } else { format!("{label} · {year}") },
        cover_url: image("cover", &vs(a, "ALB_PICTURE"), 500),
        owned: false,
        date,
        group,
        key: String::new(),
        explicit: crate::is_explicit(a.get("EXPLICIT_ALBUM_CONTENT")),
    })
}

/// Artistes principaux d'un album (`ROLE_ID` 0, sans les featurings), sinon celui de l'album.
fn album_artists(d: &Value) -> Vec<Card> {
    let all = d.get("ARTISTS").and_then(Value::as_array).map(Vec::as_slice).unwrap_or(&[]);
    let main: Vec<Value> = all.iter().filter(|a| vs(a, "ROLE_ID") == "0").cloned().collect();
    let cards = artist_cards(if main.is_empty() { all } else { &main });
    if cards.is_empty() { artist_cards(std::slice::from_ref(d)) } else { cards }
}

fn artist_cards(items: &[Value]) -> Vec<Card> {
    items
        .iter()
        .map(|a| Card {
            kind: "artist",
            id: vn(a, "ART_ID"),
            title: vs(a, "ART_NAME"),
            subtitle: "Artiste".into(),
            cover_url: image("artist", &vs(a, "ART_PICTURE"), 500),
            owned: false,
            date: String::new(),
            group: "",
            key: String::new(),
            explicit: false,
        })
        .filter(|c| c.id != 0)
        .collect()
}

/// Artistes d'une recherche, avec le nombre de fans en sous-titre (« 9 028 132 fans »), et l'artiste cherché s'il y en a
/// un. Nom comparé sans majuscules, accents, espaces ni ponctuation, une ou deux fautes de frappe tolérées : « booskap »
/// trouve Booska-P. Entre plusieurs noms proches, le plus suivi l'emporte, un nom identique comptant nettement plus : un
/// homonyme exact presque inconnu ne passe pas devant l'artiste visé, mais le nom tapé en entier n'est plus battu par un nom
/// voisin à peine plus suivi (avant, « Zed » et ses 240 000 fans passaient derrière ZEDD, 8 fois plus suivi). Les noms
/// proches d'abord, puis les autres, du plus suivi au moins suivi.
fn search_artists(items: &[Value], query: &str) -> (Vec<Card>, Option<Card>) {
    let q = search_key(query);
    let mut found: Vec<(bool, f64, Card)> = items
        .iter()
        .filter_map(|a| {
            let mut card = artist_cards(std::slice::from_ref(a)).pop()?;
            let fans = vn(a, "NB_FAN");
            if fans > 0 {
                card.subtitle = format!("{} fans", group_digits(fans));
            }
            let close = closeness(&q, &search_key(&card.title));
            // Un nom identique compte comme ~100 fois plus de fans, un début de nom ~3 fois.
            let score = (1.0 + fans as f64).ln() + [0.0, 0.0, 1.0, 4.6][usize::from(close)];
            Some((close > 0, score, card))
        })
        .collect();
    // Tri stable : à égalité, l'ordre de Deezer est gardé.
    found.sort_by(|a, b| b.0.cmp(&a.0).then(b.1.total_cmp(&a.1)));
    let top = found.first().filter(|f| f.0).map(|f| f.2.clone());
    (found.into_iter().map(|(_, _, c)| c).collect(), top)
}

/// L'artiste cherché signe l'un des trois premiers titres trouvés. Sinon, c'est un titre de chanson qu'on cherche : avant, « get
/// lucky » montrait en tête un inconnu de ce nom (4 900 fans), et « thriller » un autre, au-dessus de la chanson.
fn signs_first_tracks(tracks: &[Value], artist: u64) -> bool {
    tracks.iter().take(3).any(|t| {
        let others = t.get("ARTISTS").and_then(Value::as_array).map_or(&[][..], Vec::as_slice);
        vn(t, "ART_ID") == artist || others.iter().any(|a| vn(a, "ART_ID") == artist)
    })
}

/// Nom réduit pour le comparer à une recherche : minuscules, sans accents, sans espaces ni ponctuation (« Booska-P » et
/// « booskap » donnent la même chose).
fn search_key(s: &str) -> String {
    s.chars()
        .flat_map(char::to_lowercase)
        .map(|c| match c {
            'à' | 'á' | 'â' | 'ã' | 'ä' | 'å' => 'a',
            'ç' => 'c',
            'è' | 'é' | 'ê' | 'ë' => 'e',
            'ì' | 'í' | 'î' | 'ï' => 'i',
            'ñ' => 'n',
            'ò' | 'ó' | 'ô' | 'õ' | 'ö' => 'o',
            'ù' | 'ú' | 'û' | 'ü' => 'u',
            'ý' | 'ÿ' => 'y',
            c => c,
        })
        .filter(|c| c.is_alphanumeric())
        .collect()
}

/// 3 : même nom ; 2 : le nom commence par la recherche (3 caractères au moins) ; 1 : une faute de frappe (deux à partir
/// de 8 caractères ; deux lettres inversées comptent pour une) ; 0 : rien à voir.
fn closeness(q: &str, name: &str) -> u8 {
    let n = q.chars().count();
    if n == 0 || name.is_empty() {
        return 0;
    }
    if name == q {
        return 3;
    }
    if n >= 3 && name.starts_with(q) {
        return 2;
    }
    let allowed = match n {
        0..=3 => 0,
        4..=7 => 1,
        _ => 2,
    };
    u8::from(allowed > 0 && within_typos(q, name, allowed))
}

/// Distance d'édition (lettre ajoutée, retirée, changée, ou deux lettres inversées) d'au plus `max`.
fn within_typos(a: &str, b: &str, max: usize) -> bool {
    let (a, b): (Vec<char>, Vec<char>) = (a.chars().collect(), b.chars().collect());
    if a.len().abs_diff(b.len()) > max {
        return false;
    }
    let mut d: Vec<Vec<usize>> = (0..=a.len()).map(|i| (0..=b.len()).map(|j| if i == 0 { j } else if j == 0 { i } else { 0 }).collect()).collect();
    for i in 1..=a.len() {
        for j in 1..=b.len() {
            let cost = usize::from(a[i - 1] != b[j - 1]);
            d[i][j] = (d[i - 1][j] + 1).min(d[i][j - 1] + 1).min(d[i - 1][j - 1] + cost);
            if i > 1 && j > 1 && a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1] {
                d[i][j] = d[i][j].min(d[i - 2][j - 2] + 1);
            }
        }
    }
    d[a.len()][b.len()] <= max
}

impl DeezerClient {
    pub(crate) async fn user_id(&self) -> Result<u64> {
        // Session déjà ouverte, ou ouverte une seule fois même si plusieurs chargements la demandent en même temps.
        Ok(self.ensure_session().await?.user_id)
    }

    /// `on_top_artist` : l'artiste cherché, annoncé dès qu'il est connu, souvent bien avant les autres résultats (sa dernière
    /// sortie est demandée à ce moment-là).
    pub async fn search_all(&self, query: &str, on_top_artist: impl Fn(u64) + Sync) -> Result<SearchResults> {
        if let Some(url) = deezer_url(query) {
            return self.open_link(url).await;
        }
        let r = match self.search_parts(query, &on_top_artist).await {
            Ok(r) => r,
            // Pas de réseau : la seconde façon échouerait aussi, l'erreur s'affiche sans attendre.
            Err(DeezerError::Http(e)) if e.is_connect() || e.is_timeout() => return Err(DeezerError::Http(e)),
            Err(e @ DeezerError::Unreachable) => return Err(e),
            // Autre échec : la page de recherche complète, d'un coup.
            Err(_) => {
                let body = json!({
                    "query": query, "start": 0, "nb": 24,
                    "suggest": false, "artist_suggest": false, "top_tracks": false
                });
                self.gw("deezer.pageSearch", &body).await?
            }
        };
        let uid = self.user_id().await.unwrap_or(0);
        let (artists, top_artist) = search_artists(data(&r, "ARTIST"), query);
        let top_artist = top_artist.filter(|a| signs_first_tracks(data(&r, "TRACK"), a.id));
        Ok(SearchResults {
            tracks: tracks(data(&r, "TRACK")),
            albums: album_cards(data(&r, "ALBUM")),
            artists,
            playlists: playlist_cards(data(&r, "PLAYLIST"), uid),
            podcasts: r.get("SHOW").filter(|_| self.podcasts_on()).map(crate::podcast::podcast_cards).unwrap_or_default(),
            top_artist,
        })
    }

    /// Ce que la recherche affiche, une demande par sorte de résultat, toutes en même temps : mêmes résultats que
    /// `deezer.pageSearch`, rangés pareil, environ 2 fois plus vite et 2 fois moins lourds. Avant, cette page envoyait aussi
    /// épisodes, radios, profils et, option éteinte comprise, podcasts.
    async fn search_parts(&self, query: &str, on_top_artist: &(impl Fn(u64) + Sync)) -> Result<Value> {
        let kinds = [("TRACK", 24), ("ALBUM", 20), ("ARTIST", 20), ("PLAYLIST", 20), ("SHOW", 20)];
        let wanted = kinds.into_iter().filter(|(kind, _)| *kind != "SHOW" || self.podcasts_on());
        // Titres et artistes reçus : le second arrivé des deux annonce l'artiste cherché, sans attendre le reste.
        let (got_tracks, got_artists) = (OnceLock::new(), OnceLock::new());
        let (got_tracks, got_artists) = (&got_tracks, &got_artists);
        let parts = futures_util::future::try_join_all(wanted.map(|(kind, nb)| async move {
            let body = json!({ "query": query, "filter": "ALL", "output": kind, "start": 0, "nb": nb });
            let found = self.gw::<Value>("search.music", &body).await?;
            let items = found.get("data").and_then(Value::as_array).map_or(&[][..], Vec::as_slice);
            match kind {
                "TRACK" => drop(got_tracks.set(items[..items.len().min(3)].to_vec())),
                "ARTIST" => drop(got_artists.set(search_artists(items, query).1.map(|a| a.id))),
                _ => return Ok((kind.to_owned(), found)),
            }
            if let (Some(tracks), Some(Some(artist))) = (got_tracks.get(), got_artists.get()) {
                if signs_first_tracks(tracks, *artist) {
                    on_top_artist(*artist);
                }
            }
            Ok::<_, DeezerError>((kind.to_owned(), found))
        }))
        .await?;
        Ok(Value::Object(parts.into_iter().collect()))
    }

    /// Lien Deezer collé dans la recherche : ce qu'il désigne, seul résultat. Page supprimée ou lien d'un autre genre :
    /// aucun résultat.
    async fn open_link(&self, mut url: url::Url) -> Result<SearchResults> {
        // Lien court de l'app Deezer (« link.deezer.com/s/… ») : l'adresse où il mène.
        if url.host_str() == Some("link.deezer.com") {
            url = self.http().get(url).timeout(std::time::Duration::from_secs(10)).send().await?.url().clone();
        }
        let mut out = SearchResults::default();
        let Some((kind, id)) = link_target(&url) else { return Ok(out) };
        let found = match kind {
            "track" => self.track_info(id as i64).await.map(|t| out.tracks.push(t)),
            "episode" if self.podcasts_on() => self.episode_info(crate::podcast::EPISODE_BASE + id as i64).await.map(|t| out.tracks.push(t)),
            "show" if self.podcasts_on() => self.podcast(id, 0, 1).await.map(|p| out.podcasts.push(p.card)),
            "album" => self.card(kind, id).await.map(|c| out.albums.push(c)),
            "playlist" => self.card(kind, id).await.map(|c| out.playlists.push(c)),
            "artist" => self.card(kind, id).await.map(|c| out.artists.push(c)),
            _ => Ok(()),
        };
        match found {
            Ok(()) | Err(DeezerError::Gateway(_) | DeezerError::EmptyResults | DeezerError::NoMediaSource) => Ok(out),
            Err(e) => Err(e),
        }
    }

    async fn profile_tab(&self, tab: &str) -> Result<Value> {
        const PAGE: usize = 500;
        let uid = self.user_id().await?;
        let page = |start: usize| {
            let body = json!({ "user_id": uid.to_string(), "tab": tab, "nb": PAGE, "start": start });
            async move { self.gw::<Value>("deezer.pageProfile", &body).await }
        };
        let r: Value = page(0).await?;
        let mut t = r.get("TAB").and_then(|t| t.get(tab)).cloned().unwrap_or(Value::Null);
        // Plus de 500 éléments : les pages suivantes (avant, la bibliothèque s'arrêtait à 500 sans prévenir).
        let total = t.get("total").and_then(|v| v.as_u64().or_else(|| v.as_str()?.trim().parse().ok())).unwrap_or(0) as usize;
        if let Some(list) = t.get_mut("data").and_then(Value::as_array_mut) {
            let rows_of = |v: &Value| v.get("TAB").and_then(|t| t.get(tab)).and_then(|t| t.get("data")).and_then(Value::as_array).cloned().unwrap_or_default();
            let limit = total.min(20_000);
            // Pages suivantes demandées 4 à la fois (dans l'ordre), au pas de la première. Avant, une à une : chaque page
            // attendait la précédente. Page en échec : erreur plutôt qu'une liste coupée (une synchro aurait pris les
            // éléments manquants pour des éléments retirés, et supprimé leurs téléchargements).
            let step = list.len();
            let mut done = false;
            if step > 0 && step < limit {
                use futures_util::{stream, StreamExt, TryStreamExt};
                let starts: Vec<usize> = (1..).map(|k| k * step).take_while(|start| *start < limit).collect();
                let pages: Vec<Value> = stream::iter(starts).map(&page).buffered(4).try_collect().await?;
                for more in pages {
                    let rows = rows_of(&more);
                    // Page vide, ou la même que la première (serveur qui ignore `start`) : on garde ce qu'on a.
                    if rows.is_empty() || rows.first() == list.first() {
                        done = true;
                        break;
                    }
                    let short = rows.len() < step;
                    list.extend(rows);
                    // Page plus courte que prévu avant la fin : les suivantes ne tombent plus au bon endroit, la suite est
                    // redemandée une à une, comme avant.
                    if short {
                        break;
                    }
                }
            }
            while !done && list.len() < limit {
                let more = page(list.len()).await?;
                let rows = rows_of(&more);
                if rows.is_empty() || rows.first() == list.first() {
                    break;
                }
                list.extend(rows);
            }
        }
        Ok(t)
    }

    pub async fn user_playlists(&self) -> Result<Vec<Card>> {
        let t = self.profile_tab("playlists").await?;
        let uid = self.user_id().await?;
        Ok(playlist_cards(t.get("data").and_then(Value::as_array).map_or(&[][..], Vec::as_slice), uid))
    }

    pub async fn user_albums(&self) -> Result<Vec<Card>> {
        let t = self.profile_tab("albums").await?;
        Ok(album_cards(t.get("data").and_then(Value::as_array).map_or(&[][..], Vec::as_slice)))
    }

    pub async fn user_artists(&self) -> Result<Vec<Card>> {
        let t = self.profile_tab("artists").await?;
        Ok(artist_cards(t.get("data").and_then(Value::as_array).map_or(&[][..], Vec::as_slice)))
    }

    /// Appel générique `page.get` (pages « home », genres…).
    async fn page(&self, name: &str) -> Result<Value> {
        let uid = self.user_id().await?;
        // Mises en page acceptées : Deezer n'envoie que les rangées qui en utilisent une. Avec « long-card-horizontal-grid »
        // et plus de types par grille (comme son site), les rangées qui s'en servent ne sont plus écartées d'office. Les
        // éléments d'un type que l'app ne sait pas ouvrir sont simplement ignorés (voir `page_item_card`).
        // Podcasts (« show ») seulement avec l'option allumée : sinon Deezer en mettait dans l'accueil et les genres, à la
        // place de rangées de musique, pour qu'ils soient retirés ensuite.
        let all = ["album", "artist", "channel", "playlist", "smarttracklist", "show"];
        let cards = &all[..if self.podcasts_on() { all.len() } else { all.len() - 1 }];
        let support = json!({
            "grid": cards,
            "horizontal-grid": cards,
            "long-card-horizontal-grid": cards,
            "slideshow": cards,
            "large-card": ["album", "playlist"],
            "horizontal-list": ["track", "song"],
            "item-highlight": [], "ads": [], "message": [], "list": []
        });
        let body = json!({ "PAGE": name, "VERSION": "2.5", "SUPPORT": support, "LANG": self.lang(), "OPTIONS": { "USER_ID": uid.to_string() } });
        self.gw("page.get", &body).await
    }

    /// Recommandations de la page d'accueil de Deezer, regroupées en sections catégorisées.
    pub async fn home_sections(&self) -> Result<Vec<Section>> {
        const TTL: std::time::Duration = std::time::Duration::from_secs(300);
        let uid = self.user_id().await?;
        if let Ok(g) = self.home_cache.lock() {
            if let Some((u, at, v)) = g.as_ref() {
                if *u == uid && at.elapsed() < TTL {
                    return Ok(v.clone());
                }
            }
        }
        // « Écouté récemment » du site (pour Flow) demandé en même temps que l'accueil, jamais attendu longtemps : au plus
        // 0,3 s de plus que l'accueil ; trop lent ou en échec, l'accueil s'affiche sans Flow dans la rangée.
        let recent = self.pipe("RecentlyPlayed", PIPE_RECENT, json!({}));
        let page = self.page("home");
        tokio::pin!(recent, page);
        // Rangée masquée dans Réglages : pas demandé.
        let mut early = (!self.recent_on.load(std::sync::atomic::Ordering::Relaxed)).then_some(None);
        let v = loop {
            tokio::select! {
                r = &mut recent, if early.is_none() => early = Some(r.ok()),
                v = &mut page => break v?,
            }
        };
        let recent = match early {
            Some(r) => r,
            None => tokio::time::timeout(std::time::Duration::from_millis(300), recent).await.ok().and_then(Result::ok),
        };
        let mut sections = parse_sections(&v, uid);
        if let Some(r) = recent {
            add_flow_to_recent(&mut sections, &r);
        }
        if let Ok(mut g) = self.home_cache.lock() {
            *g = Some((uid, std::time::Instant::now(), sections.clone()));
        }
        Ok(sections)
    }

    /// Rangée « Écouté récemment » affichée ou masquée dans Réglages. Remontrée : l'accueil gardé, lu sans elle, est oublié.
    pub fn set_recent(&self, on: bool) {
        if !self.recent_on.swap(on, std::sync::atomic::Ordering::Relaxed) && on {
            self.forget_home();
        }
    }

    /// Oublie l'accueil gardé : relu chez Deezer à la prochaine demande (écoute reçue, actualisation demandée).
    pub fn forget_home(&self) {
        if let Ok(mut g) = self.home_cache.lock() {
            *g = None;
        }
    }

    /// Page d'un genre (« channels/french-rap »).
    pub async fn page_view(&self, path: &str) -> Result<PageView> {
        // Garde-fou : uniquement des chemins du type « channels/xxx ».
        let ok = !path.is_empty() && path.len() < 120 && path.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '/' | '-' | '_'));
        if !ok {
            return Err(DeezerError::Gateway(format!("page inconnue: {path}")));
        }
        let uid = self.user_id().await?;
        let v = self.page(path).await?;
        // Les mixes de titres ne sont affichés que sur l'accueil.
        let sections = parse_sections(&v, uid).into_iter().filter(|s| s.kind != "track-mixes").collect();
        Ok(PageView { title: vs(&v, "title"), sections })
    }

    /// Dernière sortie d'un artiste, seule : une requête d'environ 0,15 s, contre 0,4 à 0,9 s pour sa page complète
    /// (`collection("artist")`). Avant, la recherche attendait la page entière pour l'afficher. Aussi plus juste : la
    /// « highlight » de la page peut être un vieil album (Damso : Ipséité, 2017).
    pub async fn artist_latest(&self, id: u64) -> Result<Option<Card>> {
        let data = self.pipe("ArtistLatest", PIPE_ARTIST_LATEST, json!({ "artistId": id.to_string() })).await?;
        Ok(data.pointer("/artist/albums/edges/0/node").and_then(latest_card))
    }

    /// Clavier de la recherche ouvert : jeton et connexion prêts pour `artist_latest`. Avant, la première recherche les
    /// attendait (environ 0,3 s de plus avant la dernière sortie).
    pub async fn warm_latest(&self) {
        let _ = self.pipe("Warm", "query Warm { __typename }", json!({})).await;
    }

    /// Mix inspiré d'un titre (« Mixes inspirés par » de l'accueil) : ce titre, puis des titres proches choisis par Deezer.
    pub async fn track_mix(&self, id: i64) -> Result<Vec<TrackInfo>> {
        let v: Value = self.gw("song.getSearchTrackMix", &json!({ "sng_id": id.to_string(), "start_with_input_track": "true" })).await?;
        let mut list = tracks(&rows(&v));
        self.apply_cover_fixes(&mut list);
        Ok(list)
    }

    /// Un mix (« Nouveautés du vendredi », « Découverte »…) : ses titres.
    pub async fn mix(&self, key: &str) -> Result<Collection> {
        let mut c = self.mix_raw(key).await?;
        self.apply_cover_fixes(&mut c.tracks);
        Ok(c)
    }

    async fn mix_raw(&self, key: &str) -> Result<Collection> {
        let ok = !key.is_empty() && key.len() < 80 && key.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_'));
        if !ok {
            return Err(DeezerError::Gateway(format!("mix inconnu: {key}")));
        }
        let r: Value = self.gw("deezer.pageSmartTracklist", &json!({ "smarttracklist_id": key })).await?;
        let d = r.get("DATA").cloned().unwrap_or(Value::Null);
        let md5 = vs(d.get("COVER").unwrap_or(&Value::Null), "MD5");
        let cover_type = vs(d.get("COVER").unwrap_or(&Value::Null), "TYPE");
        Ok(Collection {
            public: false,
            owned: false,
            kind: "mix".into(),
            id: 0,
            title: vs(&d, "TITLE"),
            subtitle: format!("Mix · {}", vs(&d, "DESCRIPTION")).trim_end_matches(" · ").to_owned(),
            cover_url: image(if cover_type.is_empty() { "cover" } else { &cover_type }, &md5, 1000),
            tracks: main_artist_only(tracks(data(&r, "SONGS"))),
            albums: Vec::new(),
            latest: None,
            related: Vec::new(),
            appears_on: Vec::new(),
            release_date: None,
            artists: Vec::new(),
        })
    }

    /// Titres aimés avec leur date d'ajout : `(id, date_add)`, du plus récent au plus ancien (Deezer les renvoie du plus ancien au plus récent).
    ///
    /// Deezer renvoie les favoris par pages (2 000 au plus par demande) : on enchaîne les pages, sans plafond.
    async fn favorite_ids(&self) -> Result<Vec<(i64, u64)>> {
        const PAGE: usize = 2000;
        let first: Value = self.gw("song.getFavoriteIds", &json!({ "nb": PAGE, "start": 0 })).await?;
        let mut items = rows(&first);
        let num = |k: &str| first.get(k).and_then(|x| x.as_u64().or_else(|| x.as_str().and_then(|s| s.trim().parse().ok()))).unwrap_or(0) as usize;
        let total = num("total").max(num("count"));
        // Total connu : on va jusqu'à lui. Page pleine sans total fiable : on essaie la suite (une page vide arrête tout).
        let want = if total > items.len() { total } else if items.len() >= PAGE { usize::MAX } else { items.len() };
        let first_id = items.first().map(|x| vi(x, "SNG_ID"));
        // Page suivante en échec (réseau) : erreur plutôt qu'une liste coupée, qui serait gardée 5 min pour complète.
        let failed = std::sync::atomic::AtomicBool::new(false);
        let failed_ref = &failed;
        collect_pages(&mut items, want, 100_000, |start| {
            let body = json!({ "nb": PAGE, "start": start });
            async move {
                let page = match self.gw::<Value>("song.getFavoriteIds", &body).await {
                    Ok(v) => rows(&v),
                    Err(_) => {
                        failed_ref.store(true, std::sync::atomic::Ordering::Relaxed);
                        return None;
                    }
                };
                // Un serveur qui ignorerait « start » renverrait encore la première page : on s'arrête plutôt que de dupliquer.
                if first_id.is_some() && page.first().map(|x| vi(x, "SNG_ID")) == first_id {
                    return Some(Vec::new());
                }
                Some(page)
            }
            .boxed()
        })
        .await;
        if failed.load(std::sync::atomic::Ordering::Relaxed) {
            return Err(DeezerError::Gateway(LOVED_INCOMPLETE.into()));
        }
        let mut seen = std::collections::HashSet::new();
        let mut v: Vec<(i64, u64)> = items
            .iter()
            .map(|x| (vi(x, "SNG_ID"), vn(x, "DATE_FAVORITE").max(vn(x, "DATE_ADD"))))
            .filter(|p| p.0 != 0 && seen.insert(p.0))
            .collect();
        v.sort_by(|a, b| b.1.cmp(&a.1));
        Ok(v)
    }

    /// Liste des titres aimés relue chez Deezer au prochain appel (tirer pour actualiser).
    pub fn forget_loved(&self) {
        if let Ok(mut g) = self.loved_cache.lock() {
            *g = None;
        }
    }

    /// Titres aimés (= la playlist « Titres aimés »), du plus récemment ajouté au plus ancien.
    ///
    /// Les détails sont demandés par lots de 100, **en parallèle** (785 titres : ~1,3 s en série,
    /// ~0,3 s en parallèle). Le résultat est gardé 5 minutes ; liker/déliker l'invalide.
    pub async fn loved_tracks(&self) -> Result<Vec<TrackInfo>> {
        const TTL: std::time::Duration = std::time::Duration::from_secs(300);
        // Lue avant le profil : un changement de profil dès maintenant se voit à la fin (voir `switch_profile`).
        let gen = self.loved_gen.load(std::sync::atomic::Ordering::Relaxed);
        let uid = self.user_id().await?;
        let cached = || {
            let g = self.loved_cache.lock().ok()?;
            let (u, at, v) = g.as_ref()?;
            (*u == uid && at.elapsed() < TTL).then(|| v.clone())
        };
        if let Some(mut v) = cached() {
            self.apply_cover_fixes(&mut v);
            return Ok(v);
        }
        // Un seul chargement à la fois : deux demandes simultanées (au lancement, la liste et la copie hors ligne des
        // titres aimés) en faisaient deux complets. La seconde attend puis reprend le résultat de la première.
        let _one = self.loved_fetch.lock().await;
        if let Some(mut v) = cached() {
            self.apply_cover_fixes(&mut v);
            return Ok(v);
        }
        let (mut fresh, complete, read_at) = self.fetch_loved(uid).await?;
        if let Some(read_at) = read_at {
            self.keep_loved(uid, read_at, fresh.clone(), gen);
        }
        self.apply_cover_fixes(&mut fresh);
        // Un « j'aime » arrivé pendant le chargement : la liste est déjà dépassée, elle n'est pas gardée (avant, la synchro
        // suivante des titres aimés téléchargés la reprenait et supprimait le titre tout juste aimé).
        // Liste de secours (onglet du profil, peut-être coupée) : pas gardée non plus, la suivante redemande la vraie.
        if complete && gen == self.loved_gen.load(std::sync::atomic::Ordering::Relaxed) {
            if let Ok(mut g) = self.loved_cache.lock() {
                *g = Some((uid, std::time::Instant::now(), fresh.clone()));
            }
        }
        Ok(fresh)
    }

    /// Dates de sortie de titres dont la page (playlist, artiste, album…) ne les fournit pas : `song.getListData` par lots
    /// de 100, en parallèle, avec cache mémoire. Les titres sans date connue sont simplement absents du résultat.
    pub async fn track_dates(&self, ids: &[i64]) -> Result<std::collections::HashMap<i64, String>> {
        let mut out = std::collections::HashMap::new();
        let mut missing: Vec<i64> = Vec::new();
        if let Ok(c) = self.date_cache.lock() {
            for id in ids {
                match c.get(id) {
                    Some(d) => {
                        out.insert(*id, d.clone());
                    }
                    None => missing.push(*id),
                }
            }
        } else {
            missing = ids.to_vec();
        }
        missing.sort_unstable();
        missing.dedup();
        if missing.is_empty() {
            return Ok(out);
        }
        let lots: Vec<Vec<i64>> = missing.chunks(100).map(<[i64]>::to_vec).collect();
        let batches = lots.into_iter().map(|list| async move {
            let r: Value = self.gw("song.getListData", &json!({ "sng_ids": list })).await?;
            Ok::<_, DeezerError>(tracks(r.get("data").and_then(Value::as_array).map_or(&[][..], Vec::as_slice)))
        });
        let mut fresh: Vec<(i64, String)> = Vec::new();
        {
            use futures_util::{stream, StreamExt};
            let mut results = stream::iter(batches).buffer_unordered(8);
            while let Some(res) = results.next().await {
                if let Ok(list) = res {
                    fresh.extend(list.into_iter().filter_map(|t| t.release_date.map(|d| (t.id, d))));
                }
            }
        }
        if let Ok(mut c) = self.date_cache.lock() {
            if c.len() > 20_000 {
                c.clear();
            }
            for (id, d) in &fresh {
                c.insert(*id, d.clone());
            }
        }
        out.extend(fresh);
        Ok(out)
    }

    pub(crate) fn invalidate_loved(&self) {
        self.loved_gen.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        self.forget_loved();
    }

    /// `song.getFavoriteIds` puis détails par lots ; s'ils ne donnent rien, onglet du profil. Le booléen : liste sûrement complète
    /// (faux pour l'onglet du profil, qui peut s'arrêter à sa première page).
    /// Seules les fiches pas encore gardées ici sont demandées ; le nombre : leur date de lecture, si elles ont changé et
    /// sont à réécrire (voir `keep_loved`).
    async fn fetch_loved(&self, uid: u64) -> Result<(Vec<TrackInfo>, bool, Option<u64>)> {
        let (ids, (read_at, mut by_id)) = tokio::join!(self.favorite_ids(), self.kept_loved(uid));
        // Favoris en échec (réseau coupé, délai, erreur HTTP) : l'erreur remonte, l'app montre alors la copie hors ligne.
        // Avant, seule une coupure en cours de route remontait : les autres échecs passaient à l'onglet du profil, qui peut
        // s'arrêter à ses 500 premiers titres, et la synchro des titres aimés téléchargés supprimait tous les autres.
        let ids = ids?;
        {
            let missing: Vec<i64> = ids.iter().map(|p| p.0).filter(|id| !by_id.contains_key(id)).collect();
            let lots: Vec<Vec<i64>> = missing.chunks(100).map(<[i64]>::to_vec).collect();
            let batches = lots.into_iter().map(|list| async move {
                let r: Value = self.gw("song.getListData", &json!({ "sng_ids": list })).await?;
                Ok::<_, DeezerError>(tracks(r.get("data").and_then(Value::as_array).map_or(&[][..], Vec::as_slice)))
            });
            let mut changed = false;
            // Au plus 8 lots en même temps : avec des milliers de favoris, tout lancer d'un coup ferait trop de requêtes.
            let batches_done: Vec<Vec<TrackInfo>> = {
                use futures_util::{stream, StreamExt, TryStreamExt};
                stream::iter(batches).buffer_unordered(8).try_collect().await?
            };
            for batch in batches_done {
                for t in batch {
                    changed |= keepable(&t);
                    by_id.insert(t.id, t);
                }
            }
            let out: Vec<TrackInfo> = ids
                .iter()
                .filter_map(|(id, date)| {
                    by_id.remove(id).map(|mut t| {
                        t.added_at = (*date != 0).then_some(*date);
                        t
                    })
                })
                .collect();
            if !out.is_empty() {
                // Reste dans `by_id` : les titres qui ne sont plus aimés.
                return Ok((out, true, (changed || !by_id.is_empty()).then_some(read_at)));
            }
        }
        match self.profile_tab("loved").await {
            Ok(t) => Ok((tracks(t.get("data").and_then(Value::as_array).map_or(&[][..], Vec::as_slice)), false, None)),
            // Aucun favori : liste vide, sûre. Des favoris dont aucun détail n'est revenu : erreur, pas une liste vide.
            Err(e) => if ids.is_empty() { Ok((Vec::new(), true, None)) } else { Err(e) },
        }
    }

    /// Fichier des fiches des titres aimés, à côté des pochettes réparées.
    pub(crate) fn loved_file(&self) -> Option<std::path::PathBuf> {
        self.cover_fixes_file.lock().ok()?.as_ref().map(|p| p.with_file_name("loved-tracks.json"))
    }

    /// Fiches des titres aimés gardées sur l'appareil, et leur date de lecture (secondes Unix). Avant, les 3 000 fiches
    /// étaient redemandées (30 requêtes, 2 Mo) à chaque lancement et après chaque « j'aime » : seule la liste des numéros
    /// est relue, avec les fiches nouvelles. Tout est relu au bout de 6 h : jetons de lecture (valables 20 h), titres
    /// retirés ou renommés.
    async fn kept_loved(&self, user: u64) -> (u64, std::collections::HashMap<i64, TrackInfo>) {
        const MAX_AGE: u64 = 6 * 3600;
        let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_secs();
        let read = match self.loved_file() {
            Some(path) => tokio::task::spawn_blocking(move || serde_json::from_slice::<KeptLoved>(&std::fs::read(path).ok()?).ok()).await.ok().flatten(),
            None => None,
        };
        match read {
            Some((owner, at, list, _)) if owner == user && now.checked_sub(at).is_some_and(|age| age < MAX_AGE) => {
                let known = list.into_iter().map(|(mut t, token, fallback)| {
                    t.track_token = token;
                    t.fallback_id = fallback;
                    (t.id, t)
                });
                (at, known.collect())
            }
            _ => (now, std::collections::HashMap::new()),
        }
    }

    /// Écrit les fiches des titres aimés, hors des fils partagés avec le lecteur. Rien n'est écrit (ni laissé) si la liste a
    /// changé ou si le compte a été déconnecté depuis `gen`.
    fn keep_loved(&self, user: u64, read_at: u64, list: Vec<TrackInfo>, gen: u64) {
        let Some(path) = self.loved_file() else { return };
        let current = self.loved_gen.clone();
        tokio::task::spawn_blocking(move || {
            let valid = || current.load(std::sync::atomic::Ordering::Relaxed) == gen;
            let list = list.into_iter().filter(keepable).map(|mut t| {
                let (token, fallback) = (t.track_token.take(), t.fallback_id);
                (t, token, fallback)
            });
            let kept: KeptLoved = (user, read_at, list.collect(), 2);
            let Ok(bytes) = serde_json::to_vec(&kept) else { return };
            let tmp = path.with_extension("tmp");
            if valid() && std::fs::write(&tmp, bytes).is_ok() {
                let _ = std::fs::rename(&tmp, &path);
                if !valid() {
                    let _ = std::fs::remove_file(&path);
                }
            }
        });
    }

    /// Le Flow (radio personnalisée de l'utilisateur).
    pub async fn flow(&self) -> Result<Vec<TrackInfo>> {
        let uid = self.user_id().await?;
        let r: Value = self.gw("radio.getUserRadio", &json!({ "user_id": uid.to_string() })).await?;
        let items = r.get("data").and_then(Value::as_array).or_else(|| r.as_array()).map_or(&[][..], Vec::as_slice);
        self.note_flow_genres(items);
        let t = main_artist_only(tracks(items));
        if t.is_empty() {
            return Err(DeezerError::EmptyResults);
        }
        Ok(t)
    }

    /// Playlist, album, artiste ou titres aimés, avec les pochettes déjà réparées (voir `repaired_cover`).
    pub async fn collection(&self, kind: &str, id: u64) -> Result<Collection> {
        let mut c = self.collection_raw(kind, id).await?;
        self.apply_cover_fixes(&mut c.tracks);
        Ok(c)
    }

    async fn collection_raw(&self, kind: &str, id: u64) -> Result<Collection> {
        let sid = id.to_string();
        match kind {
            // MP3 importés sur le compte (Bibliothèque › MP3).
            "mp3" => {
                let t = self.personal_songs().await?;
                Ok(Collection {
                    public: false,
                    owned: false,
                    kind: kind.into(),
                    id: 0,
                    title: "MP3".into(),
                    subtitle: format!("Tes MP3 importés · {} titres", t.len()),
                    cover_url: None,
                    tracks: t,
                    albums: Vec::new(),
                    latest: None,
                    related: Vec::new(),
                    appears_on: Vec::new(),
                    release_date: None,
                    artists: Vec::new(),
                })
            }
            "loved" => {
                let t = self.loved_tracks().await?;
                Ok(Collection {
                    public: false,
                    owned: false,
                    kind: kind.into(),
                    id: 0,
                    title: "Titres aimés".into(),
                    subtitle: format!("Playlist · {} titres", t.len()),
                    cover_url: None,
                    tracks: t,
                    albums: Vec::new(),
                    latest: None,
                    related: Vec::new(),
                    appears_on: Vec::new(),
                    release_date: None,
                    artists: Vec::new(),
                })
            }
            "playlist" => {
                // Les titres arrivent par pages (2 000 au plus par demande) : on enchaîne jusqu'au total annoncé, sans plafond arbitraire.
                const PAGE: usize = 2000;
                const MAX_TRACKS: usize = 50_000;
                use std::sync::atomic::Ordering::Relaxed;
                let page = |start: usize| {
                    let body = json!({ "playlist_id": sid.clone(), "lang": self.lang(), "nb": PAGE, "start": start, "tags": true, "header": true });
                    async move { self.gw::<Value>("deezer.pagePlaylist", &body).await }.boxed()
                };
                let mut r: Value = page(0).await?;
                let mut songs: Vec<Value> = take_data(&mut r, "SONGS");
                let announced = |v: &Value| {
                    let n = |x: Option<&Value>| x.and_then(|x| x.as_u64().or_else(|| x.as_str().and_then(|s| s.trim().parse().ok()))).unwrap_or(0) as usize;
                    n(v.pointer("/SONGS/total")).max(n(v.pointer("/DATA/NB_SONG")))
                };
                // Titres indisponibles comptés dans le total mais pas envoyés : ils occupent une place dans la playlist. Avant,
                // la suite était demandée au rang des titres reçus : une demande pour rien, et le dernier titre arrivait en
                // double (une playlist sur quatre).
                let filtered = |v: &Value| v.pointer("/SONGS/filtered_count").and_then(Value::as_u64).unwrap_or(0) as usize;
                let skipped = std::sync::atomic::AtomicUsize::new(filtered(&r));
                let total = announced(&r).saturating_sub(skipped.load(Relaxed));
                // Une page en échec et des titres manquants à la fin : erreur plutôt qu'une playlist coupée (la synchro
                // d'une playlist téléchargée supprimait les titres manquants). Un total annoncé trop grand (titres
                // indisponibles comptés par Deezer) sans échec de page reste accepté.
                let mut failed = !collect_pages(&mut songs, total, MAX_TRACKS, |start| {
                    let fut = page(start + skipped.load(Relaxed));
                    let skipped = &skipped;
                    async move {
                        let mut v = fut.await.ok()?;
                        skipped.fetch_add(filtered(&v), Relaxed);
                        Some(take_data(&mut v, "SONGS"))
                    }
                    .boxed()
                })
                .await;
                let total = announced(&r).saturating_sub(skipped.load(Relaxed));
                // Deezer plafonne parfois cette méthode (2 000 titres) : la méthode « playlist.getSongs » n'a pas ce plafond.
                // Même si le total annoncé est « 2 000 » : une page pleine peut signifier un plafond, on tente la suite.
                // Total annoncé au-delà de ce plafond : il est fiable. Avant, une playlist de 3 000 titres déjà reçue en entier
                // était redemandée une seconde fois (2,3 Mo et 2,5 s pour rien).
                let capped = songs.len() >= PAGE && announced(&r) <= PAGE;
                if total > songs.len() || capped {
                    note(format!("playlist {id} : {} titres reçus sur {total} annoncés par deezer.pagePlaylist, essai de playlist.getSongs", songs.len()));
                    // 1) tout d'un coup (nb = -1 : « tous »)
                    match self.gw::<Value>("playlist.getSongs", &json!({ "playlist_id": sid, "nb": -1, "start": 0 })).await {
                        Ok(v) => {
                            let all = rows(&v);
                            note(format!("playlist {id} : playlist.getSongs (tout d'un coup) a fourni {} titres", all.len()));
                            if all.len() > songs.len() {
                                songs = all;
                            }
                        }
                        Err(e) => note(format!("playlist {id} : playlist.getSongs (tout d'un coup) a échoué : {e}")),
                    }
                    // 2) sinon, page par page
                    if total > songs.len() || capped {
                        let want = if capped { usize::MAX } else { total };
                        failed |= !collect_pages(&mut songs, want, MAX_TRACKS, |start| {
                            let body = json!({ "playlist_id": sid.clone(), "nb": PAGE, "start": start });
                            async move { self.gw::<Value>("playlist.getSongs", &body).await.ok().map(|v| rows(&v)) }.boxed()
                        })
                        .await;
                        note(format!("playlist {id} : après playlist.getSongs par pages, {} titres sur {total}", songs.len()));
                    }
                }
                if failed && total > songs.len() {
                    return Err(DeezerError::Gateway("playlist incomplète (réseau), réessaie".into()));
                }
                let d = r.get("DATA").cloned().unwrap_or(Value::Null);
                let uid = self.user_id().await.unwrap_or(0);
                let owned = uid != 0 && vn(&d, "PARENT_USER_ID") == uid;
                let ptype = match vs(&d, "PICTURE_TYPE").as_str() {
                    "" => "playlist".to_owned(),
                    k => k.to_owned(),
                };
                Ok(Collection {
                    owned,
                    // Collaborative (2) : visible par les autres aussi, comme une publique.
                    public: matches!(playlist_status(&d), Some(0) | Some(2)),
                    kind: kind.into(),
                    id,
                    title: vs(&d, "TITLE"),
                    subtitle: if total > songs.len() {
                        format!("Playlist · {} · {} titres chargés sur {total}", vs(&d, "PARENT_USERNAME"), songs.len())
                    } else {
                        format!("Playlist · {}", vs(&d, "PARENT_USERNAME"))
                    },
                    cover_url: image(&ptype, &vs(&d, "PLAYLIST_PICTURE"), 1000),
                    tracks: tracks(&songs),
                    albums: Vec::new(),
                    latest: None,
                    related: Vec::new(),
                    appears_on: Vec::new(),
                    release_date: None,
                    artists: Vec::new(),
                })
            }
            "album" => {
                // `nb` 0 : tous les titres de l'album, sans les autres albums de l'artiste ni ses commentaires, que l'app
                // n'affiche pas (8 fois moins de données, 5 fois plus vite).
                let mut body = json!({ "alb_id": sid, "lang": self.lang(), "header": true, "tab": 0, "nb": 0 });
                let mut r: Value = self.gw("deezer.pageAlbum", &body).await?;
                if data(&r, "SONGS").is_empty() {
                    body["nb"] = Value::Null;
                    r = self.gw("deezer.pageAlbum", &body).await?;
                }
                let d = r.get("DATA").cloned().unwrap_or(Value::Null);
                Ok(Collection {
                    public: false,
                    owned: false,
                    kind: kind.into(),
                    id,
                    title: vs(&d, "ALB_TITLE"),
                    subtitle: format!("Album · {}", vs(&d, "ART_NAME")),
                    cover_url: image("cover", &vs(&d, "ALB_PICTURE"), 1000),
                    tracks: tracks(data(&r, "SONGS")),
                    albums: Vec::new(),
                    latest: None,
                    related: Vec::new(),
                    appears_on: Vec::new(),
                    release_date: crate::pick_release_date(
                        ["ORIGINAL_RELEASE_DATE", "DIGITAL_RELEASE_DATE", "PHYSICAL_RELEASE_DATE"].map(|k| d.get(k).and_then(Value::as_str)),
                    ),
                    artists: album_artists(&d),
                })
            }
            "artist" => {
                // Onglet 1 : la même page sans la première liste d'albums (3 fois moins de données), inutile ici.
                let page_body = json!({ "art_id": sid, "lang": self.lang(), "tab": 1 });
                let disco_body = json!({ "art_id": sid, "discography_mode": "all", "nb": 500, "nb_songs": 0, "start": 0 });
                let page = self.gw::<Value>("deezer.pageArtist", &page_body);
                // pageArtist ne renvoie qu'une partie des albums : la discographie complète vient d'une autre méthode.
                let disco = self.gw::<Value>("album.getDiscography", &disco_body);
                let (r, disco) = tokio::join!(page, disco);
                let r = r?;
                let d = r.get("DATA").cloned().unwrap_or(Value::Null);

                let mut raw: Vec<Value> = match &disco {
                    Ok(v) => v.get("data").and_then(Value::as_array).cloned().unwrap_or_default(),
                    // Repli : les albums de la page (onglet 0).
                    Err(_) => {
                        let body = json!({ "art_id": sid, "lang": self.lang(), "tab": 0 });
                        take_data(&mut self.gw::<Value>("deezer.pageArtist", &body).await.unwrap_or_default(), "ALBUMS")
                    }
                };
                // Plus de 500 sorties (compositeurs classiques) : la suite aussi. Avant, elles s'arrêtaient là, sans le dire.
                if raw.len() >= 500 {
                    use futures_util::{stream, StreamExt};
                    // 4 pages à la fois. Avant, l'une après l'autre : la page de l'artiste s'ouvrait bien plus lentement.
                    let total = disco.as_ref().map(|v| vn(v, "total") as usize).ok().filter(|&t| t > 0).unwrap_or(5_000).min(5_000);
                    let pages = stream::iter((raw.len()..total).step_by(500)).map(|start| {
                        let body = json!({ "art_id": sid, "discography_mode": "all", "nb": 500, "nb_songs": 0, "start": start });
                        async move {
                            // Page perdue (réseau) : redemandée une fois. Avant, ses 500 sorties manquaient sans le dire.
                            let page = match self.gw::<Value>("album.getDiscography", &body).await {
                                Err(_) => self.gw::<Value>("album.getDiscography", &body).await,
                                got => got,
                            };
                            page.map(|v| rows(&v)).unwrap_or_default()
                        }
                    });
                    raw.extend(pages.buffered(4).collect::<Vec<_>>().await.into_iter().flatten());
                }
                // Ses sorties d'un côté, les albums d'autres artistes où il est en featuring de l'autre ; les
                // compilations d'autres artistes (« Hits 2024 »…) ne sont plus mélangées à sa discographie.
                let mut releases = Vec::new();
                let mut appears_on = Vec::new();
                let mut seen = std::collections::HashSet::new();
                for a in &raw {
                    if !seen.insert(vn(a, "ALB_ID")) {
                        continue;
                    }
                    match release_role(a, id) {
                        ReleaseRole::Own => releases.extend(release_card(a)),
                        ReleaseRole::Featured => appears_on.extend(release_card(a).map(|mut c| {
                            // Sous-titre : l'artiste de l'album plutôt que son type (« Ninho · 2024 »).
                            let by = vs(a, "ART_NAME");
                            if !by.is_empty() {
                                let year = c.date.get(..4).unwrap_or("").to_owned();
                                c.subtitle = if year.is_empty() { by } else { format!("{by} · {year}") };
                            }
                            c
                        })),
                        ReleaseRole::Other => {}
                    }
                }
                releases.sort_by(|a, b| b.date.cmp(&a.date));
                appears_on.sort_by(|a, b| b.date.cmp(&a.date));

                // Mise en avant : la « highlight » de Deezer si c'est un album, sinon la sortie la plus récente.
                let latest = r
                    .pointer("/HIGHLIGHT/ITEM")
                    .filter(|_| vs(r.get("HIGHLIGHT").unwrap_or(&Value::Null), "TYPE") == "album")
                    .and_then(release_card)
                    .map(|mut c| {
                        // La mise en avant n'a pas l'information « explicite » : celle de la discographie.
                        c.explicit |= releases.iter().any(|r| r.id == c.id && r.explicit);
                        c
                    })
                    .or_else(|| releases.first().cloned());

                Ok(Collection {
                    public: false,
                    owned: false,
                    kind: kind.into(),
                    id,
                    title: vs(&d, "ART_NAME"),
                    subtitle: match vn(&d, "NB_FAN") {
                        0 => "Artiste".into(),
                        n => format!("Artiste · {} fans", group_digits(n)),
                    },
                    cover_url: image("artist", &vs(&d, "ART_PICTURE"), 1000),
                    tracks: tracks(data(&r, "TOP")),
                    albums: releases,
                    appears_on,
                    release_date: None,
                    artists: Vec::new(),
                    latest,
                    related: artist_cards(data(&r, "RELATED_ARTISTS")),
                })
            }
            other => Err(DeezerError::Gateway(format!("type de collection inconnu: {other}"))),
        }
    }

    /// En-tête d'une playlist (`DATA` : titre, pochette, empreinte), sans ses titres : environ 0,5 Ko.
    async fn playlist_head(&self, id: u64) -> Result<Value> {
        let body = json!({ "playlist_id": id.to_string(), "lang": self.lang(), "nb": 0, "start": 0, "tags": true, "header": true });
        let mut r: Value = self.gw("deezer.pagePlaylist", &body).await?;
        Ok(r.get_mut("DATA").map(Value::take).unwrap_or(Value::Null))
    }

    /// Fiche légère (titre, pochette) d'une playlist, d'un album ou d'un artiste, pour tenir à jour un épinglé : environ
    /// 0,5 Ko. Avant, la page entière d'un album (140 Ko) ou d'un artiste (250 Ko) était chargée, et une playlist venait de
    /// l'API publique, avec ses titres (jusqu'à 90 Ko), qui refuse les playlists privées.
    pub async fn card(&self, kind: &str, id: u64) -> Result<Card> {
        let sid = id.to_string();
        let found = match kind {
            "playlist" => playlist_cards(&[self.playlist_head(id).await?], self.user_id().await.unwrap_or(0)),
            "album" => album_cards(&[self.gw("album.getData", &json!({ "alb_id": sid })).await?]),
            "artist" => artist_cards(&[self.gw("artist.getData", &json!({ "art_id": sid })).await?]),
            other => return Err(DeezerError::Gateway(format!("type de collection inconnu: {other}"))),
        };
        found.into_iter().next().ok_or(DeezerError::EmptyResults)
    }

    /// Playlist inchangée chez Deezer depuis sa dernière lecture : mêmes titres dans le même ordre (voir `same_playlist`),
    /// même nom, même pochette. La relire en entier ne donnerait rien de plus.
    pub async fn playlist_unchanged(&self, id: u64, owned: bool, title: &str, subtitle: &str, cover: Option<&str>, ids: &[i64]) -> Result<bool> {
        let d = self.playlist_head(id).await?;
        let uid = self.user_id().await?;
        Ok((uid != 0 && vn(&d, "PARENT_USER_ID") == uid) == owned && same_playlist(&d, id, title, subtitle, cover, ids))
    }

    /// Album inchangé chez Deezer depuis sa dernière lecture (voir `same_album`) : sa fiche (0,4 Ko) au lieu de tous ses titres
    /// (8 à 13 Ko).
    pub async fn album_unchanged(&self, id: u64, title: &str, subtitle: &str, cover: Option<&str>, count: usize) -> Result<bool> {
        let d: Value = self.gw("album.getData", &json!({ "alb_id": id.to_string() })).await?;
        Ok(same_album(&d, title, subtitle, cover, count))
    }

    /// Paroles d'un titre. `None` : pas de paroles pour ce titre (cas courant, ce n'est pas une erreur).
    /// Paroles d'un titre. Service récent de Deezer (pipe) d'abord : les paroles ajoutées ces dernières années ne sont
    /// que là (l'ancienne méthode répondait « pas de paroles », par exemple pour « Cinéma » de No Limit, Leto et Timar).
    /// L'ancienne méthode reste en secours : service récent injoignable, ou rien chez lui.
    pub async fn lyrics(&self, id: i64) -> Result<Option<Lyrics>> {
        // MP3 importé (numéro négatif) ou épisode de podcast : Deezer n'a jamais leurs paroles. Avant, deux demandes partaient.
        if id <= 0 || crate::is_episode(id) {
            return Ok(None);
        }
        let recent = self.pipe("TrackLyrics", PIPE_LYRICS, json!({ "trackId": id.to_string() })).await;
        if let Some(found) = recent.as_ref().ok().and_then(lyrics_from_pipe) {
            return Ok(Some(found));
        }
        either_lyrics(recent.err(), self.lyrics_gw(id).await?)
    }

    async fn lyrics_gw(&self, id: i64) -> Result<Option<Lyrics>> {
        let r: Value = match self.gw("song.getLyrics", &json!({ "sng_id": id.to_string() })).await {
            Ok(r) => r,
            Err(DeezerError::Gateway(m)) if m.contains("No lyrics") || m.contains("DATA_ERROR") => return Ok(None),
            Err(e) => return Err(e),
        };
        let copyright = vs(&r, "LYRICS_COPYRIGHTS");
        let synced: Vec<(LyricLine, u64)> = r
            .get("LYRICS_SYNC_JSON")
            .and_then(Value::as_array)
            .map(|a| {
                a.iter()
                    .filter(|l| l.get("milliseconds").is_some())
                    .map(|l| (LyricLine { ms: vn(l, "milliseconds"), text: vs(l, "line") }, vn(l, "duration")))
                    .collect()
            })
            .unwrap_or_default();
        // Une ligne vide en tête ou en fin ne sert à rien ; les lignes vides au milieu marquent un silence.
        if synced.iter().any(|(l, _)| !l.text.trim().is_empty()) {
            return Ok(Some(Lyrics { synced: true, lines: with_breaks(synced), copyright, source: "deezer" }));
        }
        let text = vs(&r, "LYRICS_TEXT");
        if text.trim().is_empty() {
            return Ok(None);
        }
        let lines = text.lines().map(|t| LyricLine { ms: 0, text: t.to_owned() }).collect();
        Ok(Some(Lyrics { synced: false, lines, copyright, source: "deezer" }))
    }

    /// Rend une de ses playlists publique ou privée.
    pub async fn playlist_set_public(&self, playlist_id: u64, public: bool) -> Result<()> {
        self.playlist_update(playlist_id, None, Some(if public { 0 } else { 1 })).await
    }

    /// Renomme une de ses playlists chez Deezer.
    pub async fn playlist_rename(&self, playlist_id: u64, title: &str) -> Result<()> {
        self.playlist_update(playlist_id, Some(title), None).await?;
        self.forget_home(); // « Écouté récemment » gardé 5 min : l'ancien nom y restait
        Ok(())
    }

    /// Change le nom ou le statut d'une de ses playlists. Deezer efface la description si elle n'est pas renvoyée
    /// (vérifié) : ce qui ne change pas est relu puis renvoyé tel quel.
    async fn playlist_update(&self, playlist_id: u64, title: Option<&str>, status: Option<u64>) -> Result<()> {
        let d = self.playlist_head(playlist_id).await?;
        let title = title.map_or_else(|| vs(&d, "TITLE"), str::to_owned);
        // Statut illisible : rien n'est envoyé, une playlist privée pourrait devenir publique.
        let status = status.or_else(|| playlist_status(&d)).ok_or(DeezerError::EmptyResults)?;
        if title.is_empty() || vs(&d, "TITLE").is_empty() {
            return Err(DeezerError::EmptyResults);
        }
        let body = json!({ "playlist_id": playlist_id.to_string(), "title": title, "description": vs(&d, "DESCRIPTION"), "status": status });
        let _: Value = self.gw("playlist.update", &body).await?;
        Ok(())
    }

    /// Supprime définitivement une playlist de l'utilisateur.
    pub async fn playlist_delete(&self, playlist_id: u64) -> Result<()> {
        let _: Value = self.gw("playlist.delete", &json!({ "playlist_id": playlist_id.to_string() })).await?;
        self.forget_home(); // sa carte restait dans « Écouté récemment »
        Ok(())
    }

    /// Ajoute des titres à la fin d'une playlist de l'utilisateur, dans l'ordre donné. Plusieurs titres refusés parce que
    /// certains y sont déjà : seuls ceux qui manquent sont envoyés. Tous y sont : dit simplement (avant, la réponse brute de Deezer).
    pub async fn playlist_add(&self, playlist_id: u64, track_ids: &[i64]) -> Result<()> {
        let add = |ids: Vec<i64>| async move {
            let body = json!({ "playlist_id": playlist_id.to_string(), "songs": playlist_songs(&ids), "offset": -1 });
            self.gw::<Value>("playlist.addSongs", &body).await.map(|_| ())
        };
        match add(track_ids.to_vec()).await {
            Err(DeezerError::Gateway(g)) => {
                let Ok(list) = self.collection("playlist", playlist_id).await else { return Err(DeezerError::Gateway(g)) };
                let there: std::collections::HashSet<i64> = list.tracks.iter().map(|t| t.id).collect();
                let missing: Vec<i64> = track_ids.iter().copied().filter(|id| !there.contains(id)).collect();
                match missing.len() {
                    0 => Err(DeezerError::AlreadyThere),
                    n if n == track_ids.len() => Err(DeezerError::Gateway(g)), // aucun n'y est : le refus vient d'ailleurs
                    _ => add(missing).await,
                }
            }
            done => done,
        }
    }

    /// Retire des titres d'une playlist de l'utilisateur.
    pub async fn playlist_remove(&self, playlist_id: u64, track_ids: &[i64]) -> Result<()> {
        let _: Value = self
            .gw("playlist.deleteSongs", &json!({ "playlist_id": playlist_id.to_string(), "songs": playlist_songs(track_ids) }))
            .await?;
        Ok(())
    }

    /// Range une de ses playlists dans cet ordre. Relue juste avant : un titre retiré entre-temps depuis un autre appareil
    /// n'est pas renvoyé à Deezer. Un titre ajouté entre-temps reste (vérifié : Deezer garde ceux absents de la liste).
    pub async fn playlist_reorder(&self, playlist_id: u64, track_ids: &[i64]) -> Result<()> {
        let there: std::collections::HashSet<i64> = self.collection("playlist", playlist_id).await?.tracks.iter().map(|t| t.id).collect();
        let order: Vec<String> = track_ids.iter().filter(|id| there.contains(id)).map(i64::to_string).collect();
        let done: Value = self.gw("playlist.updateOrder", &json!({ "playlist_id": playlist_id.to_string(), "position": 0, "order": order })).await?;
        // Deezer répond « true » : autre chose, l'ordre n'a pas changé, la page doit remettre l'ancien.
        if done == Value::Bool(true) { Ok(()) } else { Err(DeezerError::EmptyResults) }
    }

    /// Crée une playlist, publique ou privée, contenant éventuellement des titres ; renvoie son identifiant.
    pub async fn playlist_create(&self, title: &str, public: bool, track_ids: &[i64]) -> Result<u64> {
        let status = if public { 0 } else { 1 };
        let r: Value = self
            .gw("playlist.create", &json!({ "title": title, "description": "", "status": status, "songs": playlist_songs(track_ids) }))
            .await?;
        let id = match &r {
            Value::Number(n) => n.as_u64().unwrap_or(0),
            Value::String(s) => s.parse().unwrap_or(0),
            other => vn(other, "PLAYLIST_ID"),
        };
        if id == 0 {
            return Err(DeezerError::EmptyResults);
        }
        Ok(id)
    }

    pub async fn like_track(&self, id: i64) -> Result<()> {
        let sent = self.gw::<Value>("favorite_song.add", &json!({ "SNG_ID": id.to_string() })).await;
        self.invalidate_loved(); // même en échec : Deezer a pu l'enregistrer sans que sa réponse arrive
        sent.map(|_| ())
    }

    pub async fn unlike_track(&self, id: i64) -> Result<()> {
        let sent = self.gw::<Value>("favorite_song.remove", &json!({ "SNG_ID": id.to_string() })).await;
        self.invalidate_loved();
        sent.map(|_| ())
    }

    /// Ajoute (`on`) ou retire un album ou un artiste des favoris (albums et artistes de la Bibliothèque).
    pub async fn set_favorite(&self, kind: &str, id: u64, on: bool) -> Result<()> {
        let (method, key) = match (kind, on) {
            ("album", true) => ("album.addFavorite", "ALB_ID"),
            ("album", false) => ("album.deleteFavorite", "ALB_ID"),
            ("artist", true) => ("artist.addFavorite", "ART_ID"),
            ("artist", false) => ("artist.deleteFavorite", "ART_ID"),
            _ => return Err(DeezerError::Gateway(format!("favori impossible pour « {kind} »"))),
        };
        let mut body = serde_json::Map::new();
        body.insert(key.into(), Value::String(id.to_string()));
        let _: Value = self.gw(method, &Value::Object(body)).await?;
        Ok(())
    }
}

/// Titres dans la forme attendue par Deezer (`playlist.create`, `addSongs`, `deleteSongs`).
fn playlist_songs(ids: &[i64]) -> Vec<Value> {
    ids.iter().map(|id| json!([id.to_string(), 0])).collect()
}

#[cfg(test)]
mod status_tests {
    use super::playlist_status;
    use serde_json::json;

    #[test]
    fn playlist_status_is_read_as_number_or_text() {
        assert_eq!(playlist_status(&json!({ "STATUS": 0 })), Some(0));
        assert_eq!(playlist_status(&json!({ "STATUS": "1" })), Some(1));
        // Absent ou illisible : inconnu, pas « publique ».
        assert_eq!(playlist_status(&json!({})), None);
        assert_eq!(playlist_status(&json!({ "STATUS": null })), None);
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn a_network_cut_is_not_a_missing_lyrics_answer() {
        let cut = || crate::DeezerError::Http(reqwest::Client::new().get("pas une adresse").build().unwrap_err());
        assert!(super::either_lyrics(Some(cut()), None).is_err());
        assert!(matches!(super::either_lyrics(Some(cut()), Some(super::Lyrics::default())), Ok(Some(_))));
        // Deezer a répondu (« ce titre n'a pas de paroles ») : réponse sûre.
        assert!(matches!(super::either_lyrics(Some(crate::DeezerError::Gateway("Lyrics does not exists".into())), None), Ok(None)));
        assert!(matches!(super::either_lyrics(None, None), Ok(None)));
        // Service en panne : on ne sait pas.
        assert!(super::either_lyrics(Some(crate::DeezerError::Gateway("Internal server error".into())), None).is_err());
    }

    use super::lyrics_from_pipe;
    use serde_json::json;

    #[tokio::test]
    async fn loved_details_are_kept_for_their_account_only() {
        let dir = std::env::temp_dir().join(format!("dz-loved-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let api = crate::DeezerClient::new().unwrap();
        api.use_cover_fixes_file(dir.join("covers.json"));
        let track = |id: i64, rights: bool| {
            let rights = if rights { json!({ "STREAM_SUB_AVAILABLE": true }) } else { json!({}) };
            super::tracks(&[json!({ "SNG_ID": id, "SNG_TITLE": "T", "TRACK_TOKEN": "jeton", "RIGHTS": rights, "FALLBACK": { "SNG_ID": 9 } })]).remove(0)
        };
        let (now, none) = api.kept_loved(7).await;
        assert!(none.is_empty());
        let file = api.loved_file().unwrap();
        let written = || async {
            for _ in 0..200 {
                if file.is_file() { break; }
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
        };
        // Pas encore lisible, ou MP3 importé : pas gardés.
        api.keep_loved(7, now, vec![track(1, true), track(2, false), track(-3, true)], 0);
        written().await;
        let (at, kept) = api.kept_loved(7).await;
        assert_eq!((at, kept.len()), (now, 1));
        assert_eq!((kept[&1].track_token.as_deref(), kept[&1].fallback_id), (Some("jeton"), Some(9)));
        assert!(api.kept_loved(8).await.1.is_empty(), "autre profil");
        // Déconnexion : effacées, et une écriture partie avant n'y remet rien.
        api.clear_session().await;
        assert!(!file.is_file());
        api.keep_loved(7, now, vec![track(1, true)], 0);
        tokio::time::sleep(std::time::Duration::from_millis(200)).await;
        assert!(!file.is_file());
        // Plus de 6 h : tout est relu.
        api.keep_loved(7, now - 7 * 3600, vec![track(1, true)], 1);
        written().await;
        assert!(file.is_file() && api.kept_loved(7).await.1.is_empty());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_pasted_deezer_link_is_recognised() {
        let open = |t: &str| super::deezer_url(t).and_then(|u| super::link_target(&u));
        assert_eq!(open("https://www.deezer.com/fr/album/302127?utm_source=deezer"), Some(("album", 302127)));
        assert_eq!(open("deezer.com/track/3135556"), Some(("track", 3135556)));
        assert_eq!(open("Regarde https://www.deezer.com/us/show/42 !"), Some(("show", 42)));
        assert_eq!(super::deezer_url("https://link.deezer.com/s/30abc").unwrap().host_str(), Some("link.deezer.com"));
        assert_eq!(open("https://www.deezer.com/fr/album/abc"), None);
        for other in ["daft punk", "https://faux-deezer.com/track/1", "https://exemple.com/deezer.com/track/1"] {
            assert!(super::deezer_url(other).is_none(), "{other}");
        }
    }

    /// Empreinte relevée chez Deezer sur une vraie playlist publique de deux titres.
    #[test]
    fn an_unchanged_playlist_is_recognised() {
        let d = json!({ "CHECKSUM": "df873b1dddd484f6cf43eaa4b9c02c52", "TITLE": "summer", "PARENT_USERNAME": "anonymous",
                        "PLAYLIST_PICTURE": "36a9530d99f31b1b1232106f619a0133", "PICTURE_TYPE": "playlist" });
        let cover = super::image("playlist", "36a9530d99f31b1b1232106f619a0133", 1000);
        let same = |title: &str, cover: Option<&str>, ids: &[i64]| super::same_playlist(&d, 15989630023, title, "Playlist · anonymous", cover, ids);
        const IDS: [i64; 2] = [2927577241, 2638201552];
        assert!(same("summer", cover.as_deref(), &IDS));
        assert!(!same("summer", cover.as_deref(), &[IDS[1], IDS[0]]), "ordre changé");
        assert!(!same("summer", cover.as_deref(), &IDS[..1]), "titre ajouté");
        assert!(!same("été", cover.as_deref(), &IDS), "renommée");
        assert!(!same("summer", None, &IDS), "pochette changée");
    }

    /// Client sans compte : la moindre demande à Deezer donnerait une erreur, pas « pas de paroles ».
    #[tokio::test]
    async fn no_lyrics_request_for_an_imported_mp3_or_an_episode() {
        let c = DeezerClient::new().unwrap();
        for id in [0, -12, crate::podcast::EPISODE_BASE + 7] {
            assert!(matches!(c.lyrics(id).await, Ok(None)));
        }
    }

    /// Fiche relevée chez Deezer (album public).
    #[test]
    fn an_unchanged_album_is_recognised() {
        let d = json!({ "ALB_TITLE": "Discovery", "ART_NAME": "Daft Punk", "ALB_PICTURE": "5718f7c81c27e0b2417e2a4c45224f8a", "NUMBER_TRACK": "14" });
        let cover = super::image("cover", "5718f7c81c27e0b2417e2a4c45224f8a", 1000);
        let same = |title: &str, cover: Option<&str>, count: usize| super::same_album(&d, title, "Album · Daft Punk", cover, count);
        assert!(same("Discovery", cover.as_deref(), 14));
        assert!(!same("Discovery", cover.as_deref(), 13), "titre ajouté");
        assert!(!same("Homework", cover.as_deref(), 14), "renommé");
        assert!(!same("Discovery", None, 14), "pochette changée");
        assert!(!super::same_album(&json!({}), "", "Album · ", None, 14), "réponse vide");
    }

    #[test]
    fn lyrics_from_the_recent_service() {
        let synced = json!({ "track": { "lyrics": { "text": "a\r\nb", "copyright": "C", "synchronizedLines": [
            { "line": "un", "milliseconds": 1370 }, { "line": "", "milliseconds": 4000 }, { "line": "deux", "milliseconds": 5200 }
        ] } } });
        let l = lyrics_from_pipe(&synced).unwrap();
        assert!(l.synced && l.lines.len() == 3 && l.lines[2].ms == 5200 && l.copyright == "C");
        let plain = json!({ "track": { "lyrics": { "text": "a\r\nb", "copyright": null, "synchronizedLines": [] } } });
        let l = lyrics_from_pipe(&plain).unwrap();
        assert!(!l.synced && l.lines.iter().map(|x| x.text.as_str()).eq(["a", "b"]));
        assert!(lyrics_from_pipe(&json!({ "track": { "lyrics": null } })).is_none());
        assert!(lyrics_from_pipe(&json!({ "track": null })).is_none());
    }

    #[test]
    fn lyrics_breaks_get_an_empty_line() {
        let line = |ms: u64, d: u64, t: &str| json!({ "line": t, "milliseconds": ms, "duration": d });
        let shown = |lines: Vec<Value>| -> Vec<(u64, String)> {
            let l = lyrics_from_pipe(&json!({ "track": { "lyrics": { "synchronizedLines": lines } } })).unwrap();
            l.lines.into_iter().map(|x| (x.ms, x.text)).collect()
        };
        let s = |ms: u64, t: &str| (ms, t.to_owned());
        // Intro de 9 s, puis 8 s sans voix après « un » ; 3 s seulement après « deux ».
        assert_eq!(shown(vec![line(9000, 2000, "un"), line(19000, 2000, "deux"), line(24000, 2000, "trois")]),
                   [s(0, ""), s(9000, "un"), s(11000, ""), s(19000, "deux"), s(24000, "trois")]);
        // Lignes vides de Deezer : gardées, sans doublon. Durée inconnue ou paroles dès le début : rien d'ajouté.
        assert_eq!(shown(vec![line(1000, 2000, "un"), line(3000, 0, ""), line(6000, 0, ""), line(20000, 0, "deux"), line(60000, 0, "trois")]),
                   [s(1000, "un"), s(3000, ""), s(20000, "deux"), s(60000, "trois")]);
        // Chœur court pendant une longue ligne : la pause part de la fin de la longue, ou n'existe pas.
        assert_eq!(shown(vec![line(1000, 19000, "un"), line(2000, 1000, "oh"), line(22000, 1000, "deux")]),
                   [s(1000, "un"), s(2000, "oh"), s(22000, "deux")]);
        assert_eq!(shown(vec![line(1000, 9000, "un"), line(2000, 1000, "oh"), line(22000, 1000, "deux")]),
                   [s(1000, "un"), s(2000, "oh"), s(10000, ""), s(22000, "deux")]);
        // Lignes qui se chevauchent : pas d'erreur.
        assert_eq!(shown(vec![line(1000, 9000, "un"), line(2000, 1000, "deux")]), [s(1000, "un"), s(2000, "deux")]);
    }

    #[test]
    fn search_artists_most_followed_first() {
        let items = vec![
            serde_json::json!({ "ART_ID": "1", "ART_NAME": "Ninho Junior", "NB_FAN": "120" }),
            serde_json::json!({ "ART_ID": "2", "ART_NAME": "Ninho", "NB_FAN": "9028132" }),
            serde_json::json!({ "ART_ID": "0", "ART_NAME": "Sans id" }),
        ];
        let (found, top) = search_artists(&items, "");
        assert_eq!(found.iter().map(|c| c.id).collect::<Vec<_>>(), vec![2, 1]);
        assert_eq!(found[0].subtitle, "9\u{202f}028\u{202f}132 fans");
        assert!(top.is_none(), "rien de tapé : pas d'artiste en tête");
        assert_eq!(search_artists(&items, "ninho").1.map(|c| c.id), Some(2));
    }

    #[test]
    fn top_artist_must_sign_one_of_the_first_tracks() {
        // Chanson cherchée : l'artiste du même nom n'a rien à voir avec elle.
        let song = [json!({ "ART_ID": "27" }), json!({ "ART_ID": "28" }), json!({ "ART_ID": "29" }), json!({ "ART_ID": "5" })];
        assert!(!signs_first_tracks(&song, 5));
        // Artiste cherché : premier titre à lui, ou en duo.
        assert!(signs_first_tracks(&song, 28));
        assert!(signs_first_tracks(&[json!({ "ART_ID": "1", "ARTISTS": [{ "ART_ID": "1" }, { "ART_ID": "5" }] })], 5));
        assert!(!signs_first_tracks(&[], 5));
    }

    /// Ce que Deezer renvoie pour « booskap » (extrait) : Booska-P en tête, pas l'homonyme exact moins suivi ni l'artiste
    /// le plus suivi au nom différent.
    #[test]
    fn search_artist_ignores_punctuation_and_small_typos() {
        let items = vec![
            serde_json::json!({ "ART_ID": "1", "ART_NAME": "Booska-P", "NB_FAN": "52089" }),
            serde_json::json!({ "ART_ID": "2", "ART_NAME": "Booska-p", "NB_FAN": "51" }),
            serde_json::json!({ "ART_ID": "3", "ART_NAME": "Boomkat", "NB_FAN": "640" }),
            serde_json::json!({ "ART_ID": "4", "ART_NAME": "BooskaP", "NB_FAN": "4520" }),
            serde_json::json!({ "ART_ID": "5", "ART_NAME": "Booka Shade", "NB_FAN": "74814" }),
        ];
        let (found, top) = search_artists(&items, "booskap");
        assert_eq!(top.map(|c| c.id), Some(1));
        assert_eq!(found.iter().map(|c| c.id).collect::<Vec<_>>(), vec![1, 4, 2, 5, 3], "noms proches d'abord");
        // Lettres inversées, accents, espaces.
        let items = vec![serde_json::json!({ "ART_ID": "7", "ART_NAME": "Angèle", "NB_FAN": "2000000" })];
        assert_eq!(search_artists(&items, "angle").1.map(|c| c.id), Some(7));
        assert_eq!(search_artists(&items, "a n g e l e").1.map(|c| c.id), Some(7));
        assert!(search_artists(&items, "pousse toi").1.is_none());
        // Nom tapé en entier : l'artiste qui porte ce nom, même si un nom voisin (ici, qui commence pareil) est 8 fois plus
        // suivi. Mais pas un homonyme exact presque inconnu devant l'artiste visé par une recherche incomplète.
        let items = vec![
            serde_json::json!({ "ART_ID": "8", "ART_NAME": "ZEDD", "NB_FAN": "1985106" }),
            serde_json::json!({ "ART_ID": "9", "ART_NAME": "Zed", "NB_FAN": "238683" }),
        ];
        assert_eq!(search_artists(&items, "Zed").1.map(|c| c.id), Some(9));
        assert_eq!(search_artists(&items, "zedd").1.map(|c| c.id), Some(8));
        let items = vec![
            serde_json::json!({ "ART_ID": "7", "ART_NAME": "Angèle", "NB_FAN": "2000000" }),
            serde_json::json!({ "ART_ID": "10", "ART_NAME": "Angel", "NB_FAN": "300" }),
        ];
        assert_eq!(search_artists(&items, "angel").1.map(|c| c.id), Some(7));
    }
    use super::*;

    #[test]
    fn latest_release_from_graphql() {
        let n = json!({ "id": "1158800421", "displayTitle": "NO LOVE", "releaseDate": "2026-12-04T00:00:00.000Z", "type": "SINGLES",
                        "subtypes": { "isCompilation": false }, "cover": { "md5": "313822fbc85916e7c815262b98acada6" } });
        let c = latest_card(&n).unwrap();
        assert_eq!((c.id, c.title.as_str(), c.subtitle.as_str(), c.date.as_str(), c.group), (1158800421, "NO LOVE", "Single · 2026", "2026-12-04", "single"));
        assert!(c.cover_url.unwrap().contains("313822fbc85916e7c815262b98acada6"));
        assert!(latest_card(&json!({ "id": "0" })).is_none());
    }

    #[test]
    fn album_artists_are_the_main_ones() {
        use serde_json::json;
        let d = json!({ "ART_ID": "1", "ART_NAME": "A", "ARTISTS": [
            { "ART_ID": "1", "ART_NAME": "A", "ROLE_ID": "0" },
            { "ART_ID": "2", "ART_NAME": "B", "ROLE_ID": "0" },
            { "ART_ID": "3", "ART_NAME": "C", "ROLE_ID": "5" },
        ] });
        assert_eq!(album_artists(&d).iter().map(|c| c.id).collect::<Vec<_>>(), [1, 2], "featuring laissé de côté");
        let alone = album_artists(&json!({ "ART_ID": "7", "ART_NAME": "X" }));
        assert_eq!((alone.len(), alone[0].id, alone[0].kind), (1, 7, "artist"), "sans liste : l'artiste de l'album");
    }

    #[tokio::test]
    async fn playlists_beyond_one_page_are_fully_loaded() {
        use serde_json::json;
        // Playlist de 4 300 titres servie par pages de 2 000 : rien ne doit être perdu ni plafonné à 2 000.
        let all: Vec<Value> = (0..4300).map(|i| json!({ "SNG_ID": i })).collect();
        let source = all.clone();
        let mut songs: Vec<Value> = all[..2000].to_vec();
        collect_pages(&mut songs, 4300, 50_000, |start| {
            let page = source.get(start..(start + 2000).min(source.len())).map(<[Value]>::to_vec);
            async move { page }.boxed()
        })
        .await;
        assert_eq!(songs.len(), 4300);
        assert_eq!(songs[4299]["SNG_ID"], 4299);
        // Serveur qui renvoie des pages plus petites que demandé (500) : on continue quand même jusqu'au total.
        let mut songs: Vec<Value> = all[..500].to_vec();
        collect_pages(&mut songs, 4300, 50_000, |start| {
            let page = source.get(start..(start + 500).min(source.len())).map(<[Value]>::to_vec);
            async move { page }.boxed()
        })
        .await;
        assert_eq!(songs.len(), 4300);
        // Total inconnu : on s'arrête à la première page vide.
        let mut songs: Vec<Value> = all[..1000].to_vec();
        collect_pages(&mut songs, 0, 50_000, |start| {
            let page = source.get(start..(start + 1000).min(source.len())).map(<[Value]>::to_vec).unwrap_or_default();
            async move { Some(page) }.boxed()
        })
        .await;
        assert_eq!(songs.len(), 4300);
        // Une page qui échoue en route : on garde ce qui est déjà chargé.
        let mut songs: Vec<Value> = all[..2000].to_vec();
        collect_pages(&mut songs, 4300, 50_000, |_| async { None }.boxed()).await;
        assert_eq!(songs.len(), 2000);
        // La limite de sécurité est respectée.
        let mut songs: Vec<Value> = all[..2000].to_vec();
        collect_pages(&mut songs, 4300, 3000, |start| {
            let page = source.get(start..(start + 2000).min(source.len())).map(<[Value]>::to_vec);
            async move { page }.boxed()
        })
        .await;
        assert!(songs.len() >= 3000 && songs.len() < 4300);
    }

    #[test]
    fn parses_cards() {
        let a = json!([{ "ALB_ID": "12", "ALB_TITLE": "Discovery", "ART_NAME": "Daft Punk", "ALB_PICTURE": "abc" }]);
        let c = album_cards(a.as_array().unwrap());
        assert_eq!((c[0].id, c[0].subtitle.as_str()), (12, "Daft Punk"));
        assert!(c[0].cover_url.as_ref().unwrap().contains("/cover/abc/"));

        let p = json!([{ "PLAYLIST_ID": 7, "TITLE": "Mix", "NB_SONG": "30", "PLAYLIST_PICTURE": "zz", "PICTURE_TYPE": "playlist" }]);
        let c = playlist_cards(p.as_array().unwrap(), 0);
        assert_eq!((c[0].id, c[0].subtitle.as_str()), (7, "30 titres"));
    }

    #[test]
    fn skips_entries_without_id() {
        let a = json!([{ "ART_NAME": "x" }]);
        assert!(artist_cards(a.as_array().unwrap()).is_empty());
    }
}

#[cfg(test)]
mod favorites_tests {
    use super::*;

    #[test]
    fn reads_date_favorite() {
        let x = json!({ "DATE_FAVORITE": 1600000000u64, "SNG_ID": "3135556" });
        assert_eq!(vn(&x, "DATE_FAVORITE"), 1600000000);
    }
}

#[cfg(test)]
mod artist_tests {
    use super::*;

    #[test]
    fn release_types_and_dates() {
        let album = json!({ "ALB_ID": "1", "ALB_TITLE": "Sémantique", "TYPE": "1", "ORIGINAL_RELEASE_DATE": "2025-05-16", "SUBTYPES": { "isCompilation": false } });
        let single = json!({ "ALB_ID": "2", "ALB_TITLE": "Visage", "TYPE": "0", "ORIGINAL_RELEASE_DATE": "2026-10-09" });
        let compil = json!({ "ALB_ID": "3", "ALB_TITLE": "Best of", "TYPE": "1", "SUBTYPES": { "isCompilation": true }, "DIGITAL_RELEASE_DATE": "2020-01-01" });
        let a = release_card(&album).unwrap();
        assert_eq!((a.group, a.subtitle.as_str()), ("album", "Album · 2025"));
        let s = release_card(&single).unwrap();
        assert_eq!((s.group, s.subtitle.as_str()), ("single", "Single · 2026"));
        let c = release_card(&compil).unwrap();
        assert_eq!((c.group, c.date.as_str()), ("compilation", "2020-01-01"));
        assert!(release_card(&json!({ "ALB_TITLE": "sans id" })).is_none());
    }

    #[test]
    fn groups_digits() {
        assert_eq!(group_digits(490630), "490\u{202f}630");
        assert_eq!(group_digits(999), "999");
        assert_eq!(group_digits(1234567), "1\u{202f}234\u{202f}567");
    }
}

#[cfg(test)]
mod reco_tests {
    use super::*;

    #[test]
    fn flow_goes_where_deezer_puts_it() {
        let card = |kind: &'static str, id: u64| Card { kind, id, title: String::new(), subtitle: String::new(), cover_url: None, owned: false, date: String::new(), group: "", key: String::new(), explicit: false };
        let mut secs = vec![Section { kind: "recent", title: "Écouté récemment".into(), items: vec![card("playlist", 1), card("artist", 2), card("album", 3)] }];
        // Ordre réel du site : playlist, podcast (absent de la rangée), artiste, Flow, album.
        let r = json!({ "me": { "recentlyPlayed": { "edges": [
            { "node": { "__typename": "Playlist", "id": "1" } }, { "node": { "__typename": "Podcast", "id": "9" } },
            { "node": { "__typename": "Artist", "id": "2" } }, { "node": { "__typename": "FlowConfig", "id": "default" } },
            { "node": { "__typename": "Album", "id": "3" } } ] } } });
        add_flow_to_recent(&mut secs, &r);
        assert_eq!(secs[0].items.iter().map(|c| c.kind).collect::<Vec<_>>(), ["playlist", "artist", "flow", "album"]);
        add_flow_to_recent(&mut secs, &r); // une seule fois
        assert_eq!(secs[0].items.len(), 4);
        // Flow à thème seulement, ou rien du site : la rangée ne change pas.
        let mut other = vec![Section { kind: "recent", title: String::new(), items: vec![card("album", 3)] }];
        add_flow_to_recent(&mut other, &json!({ "me": { "recentlyPlayed": { "edges": [ { "node": { "__typename": "FlowConfig", "id": "mood-chill" } } ] } } }));
        add_flow_to_recent(&mut other, &Value::Null);
        assert_eq!(other[0].items.len(), 1);
    }

    #[test]
    fn categorises_sections() {
        let t = |m: &str, c: &str| format!("page_id=home,section_id=horizontal-grid,module_type={m},layout=x,content_source={c},content_source_count=3");
        assert_eq!(section_kind(&t("artist", "recently-played")), "recent");
        assert_eq!(section_kind(&t("track", "user-tops")), "track-mixes");
        assert_eq!(section_kind(&t("playlists", "user-favorites")), "followed");
        assert_eq!(section_kind(&t("playlists", "user-suggested")), "playlists-for-you");
        assert_eq!(section_kind(&t("album", "unmissables-new-releases")), "new-releases");
        assert_eq!(section_kind(&t("smarttracklist", "recommendation")), "mixes");
        assert_eq!(section_kind(&t("channel", "recommendation")), "genres");
        assert_eq!(section_kind(&t("album", "none")), "curated");
        assert_eq!(section_kind(&t("podcast", "none")), "podcasts");
    }

    #[test]
    fn converts_page_items_and_drops_unsupported() {
        let album = json!({ "type": "album", "data": { "ALB_ID": "7", "ALB_TITLE": "X", "ART_NAME": "Y", "ALB_PICTURE": "abc" } });
        let mix = json!({ "type": "smarttracklist", "id": "new-releases", "title": "Nouveautés", "caption": "CHAQUE VENDREDI",
            "cover": { "md5": "aaa-bbb-ccc", "type": "artist" } });
        let genre = json!({ "type": "channel", "target": "/channels/french-rap", "title": "Rap français", "image_linked_item": { "md5": "z", "type": "playlist" } });
        let show = json!({ "type": "show", "data": {} });
        assert_eq!(page_item_card(&album, 0).unwrap().id, 7);
        let m = page_item_card(&mix, 0).unwrap();
        assert_eq!((m.kind, m.key.as_str(), m.subtitle.as_str()), ("mix", "new-releases", "CHAQUE VENDREDI"));
        // Mosaïque : le md5 complet, c'est le serveur d'images qui la compose.
        assert!(m.cover_url.unwrap().contains("/artist/aaa-bbb-ccc/"));
        let song = json!({ "type": "track", "id": "42", "title": "Titre", "subtitle": "Artiste", "data": { "ALB_PICTURE": "pic" } });
        let c = page_item_card(&song, 0).unwrap();
        assert_eq!((c.kind, c.id, c.subtitle.as_str()), ("trackmix", 42, "Artiste"));
        assert!(c.cover_url.unwrap().contains("/cover/pic/"));
        let g = page_item_card(&genre, 0).unwrap();
        assert_eq!((g.kind, g.key.as_str()), ("channel", "channels/french-rap"));
        assert!(page_item_card(&show, 0).is_none());
        let podcast = json!({ "type": "show", "id": "48593", "data": { "SHOW_ID": "48593", "SHOW_NAME": "Affaires sensibles", "SHOW_ART_MD5": "abc" } });
        let p = page_item_card(&podcast, 0).unwrap();
        assert_eq!((p.kind, p.id, p.title.as_str()), ("podcast", 48593, "Affaires sensibles"));
        // une section qui ne contient que des éléments non gérés disparaît
        let v = json!({ "sections": [ { "title": "Podcasts", "section_id": "module_type=podcast,content_source=none", "items": [show] } ] });
        assert!(parse_sections(&v, 0).is_empty());
    }
}
