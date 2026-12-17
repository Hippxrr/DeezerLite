//! Historique d'écoute complet : l'export de données personnelles de Deezer (un fichier Excel), demandé, téléchargé et
//! lu par l'app. Les autres méthodes de Deezer ne donnent que les 100 dernières écoutes ou les deux dernières années.
//! Tout est calculé sur l'appareil ; les adresses IP du fichier ne sont jamais gardées.

use std::collections::{HashMap, HashSet};
use std::io::Read;

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::{parse_added, DeezerClient, DeezerError, Result};

/// En dessous, une écoute n'est pas comptée (la règle de Deezer) ; son temps l'est quand même.
const COUNTED_FROM: i32 = 30;
/// Taille maximale d'une feuille dépliée : un fichier piégé ne remplit pas la mémoire.
const MAX_SHEET: u64 = 256 << 20;
/// Lignes d'un classement.
const TOP: usize = 50;
const DAY: u64 = 86_400;

const NOT_AN_EXPORT: DeezerError = DeezerError::Export("Ce fichier n'est pas un export de données Deezer.");

/// Où en est l'export chez Deezer.
#[derive(Debug, Clone, Copy)]
pub struct ExportState {
    pub requested: bool,
    pub available: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
struct Song {
    title: String,
    artist: String,
    album: String,
    isrc: String,
}

/// Écoutes gardées sur l'appareil, de la plus ancienne à la plus récente.
#[derive(Debug, Default, Serialize, Deserialize)]
pub struct History {
    songs: Vec<Song>,
    /// Date, place dans `songs`, secondes écoutées (-1 : pas notées par Deezer).
    // Date en heure universelle, comme dans le fichier (vérifié sur un vrai export : au changement d'heure, tout s'y décale
    // d'une heure) ; l'heure locale est calculée par `stats`.
    plays: Vec<(u64, u32, i32)>,
}

#[derive(Debug, Clone)]
pub struct HistoryTop {
    pub title: String,
    pub artist: String,
    pub isrc: String,
    pub plays: u32,
    pub minutes: u32,
    /// Première écoute, toutes années confondues.
    pub since: u64,
}

/// Chiffres d'une année, ou de toutes. Les valeurs des graphiques sont des écoutes ou des minutes (voir `stats`).
#[derive(Debug, Clone, Default)]
pub struct HistoryStats {
    /// Toutes les années du fichier, de la première à la dernière (même vides entre les deux).
    pub years: Vec<u32>,
    pub by_year: Vec<u32>,
    /// 12 mois, 7 jours (lundi d'abord), 24 heures.
    pub by_month: Vec<u32>,
    pub by_weekday: Vec<u32>,
    pub by_hour: Vec<u32>,
    /// Chaque jour de l'année choisie : 0 sans écoute, 1 à 4 du moins au plus écouté, 5 hors du fichier. Vide sans année.
    pub days: Vec<u8>,
    pub first: u64,
    pub last: u64,
    pub plays: u32,
    pub minutes: u32,
    /// Écoutes dont Deezer n'a pas noté le temps.
    pub untimed: u32,
    pub tracks: u32,
    pub artists: u32,
    pub albums: u32,
    /// Artistes écoutés pour la première fois dans la période.
    pub discovered: u32,
    pub listened_days: u32,
    /// Moyenne par jour, en minutes, jours sans écoute compris : de la première à la dernière date du fichier, dans la période.
    pub minutes_per_day: u32,
    /// Plus longue suite de jours avec au moins une écoute.
    pub streak: u32,
    pub best_day: u64,
    pub best_day_value: u32,
    pub top_artists: Vec<HistoryTop>,
    pub top_tracks: Vec<HistoryTop>,
    pub top_albums: Vec<HistoryTop>,
}

/// Image et page Deezer d'une ligne de classement.
#[derive(Debug, Clone)]
pub struct HistoryLink {
    /// Album (titre ou album) ou artiste.
    pub id: u64,
    pub picture: Option<String>,
}

impl DeezerClient {
    pub async fn export_state(&self) -> Result<ExportState> {
        let me = json!({ "USER_ID": self.ensure_session().await?.user_id.to_string() });
        let status: Value = self.gw("user.getDataExportStatus", &me).await?;
        let on = |k: &str| status.get(k).and_then(Value::as_bool).unwrap_or(false);
        Ok(ExportState { requested: on("requested"), available: on("available") })
    }

    /// Deezer veut d'abord un code, envoyé par mail. À demander seulement quand on s'en sert : avant, la question partait
    /// aussi à chaque ouverture de la page, avec l'état.
    pub async fn export_needs_code(&self) -> Result<bool> {
        let me = json!({ "USER_ID": self.ensure_session().await?.user_id.to_string() });
        let secured: Value = self.gw("user.isSecuredSessionRequired", &me).await?;
        Ok(secured.get("data_request").and_then(Value::as_bool).unwrap_or(false))
    }

    /// Fait envoyer le code par mail. Déjà envoyé : celui d'avant est encore bon.
    pub async fn send_export_code(&self) -> Result<()> {
        match self.export_call("user.requestSecuredSessionCode", json!({})).await {
            Err(DeezerError::Gateway(e)) if e.contains("already sent") => Ok(()),
            other => other.map_err(refused),
        }
    }

    pub async fn verify_export_code(&self, code: u32) -> Result<()> {
        self.export_call("user.verifySecuredSessionCode", json!({ "SECURED_SESSION_CODE": code })).await.map_err(refused)
    }

    pub async fn request_export(&self) -> Result<()> {
        let me = self.ensure_session().await?.user_id.to_string();
        self.export_call("user.requestDataExport", json!({ "USER_ID": me })).await.map_err(refused)
    }

    /// Réponse vide : c'est fait, Deezer n'a rien d'autre à dire.
    async fn export_call(&self, method: &str, body: Value) -> Result<()> {
        match self.gw::<Value>(method, &body).await {
            Ok(_) | Err(DeezerError::EmptyResults) => Ok(()),
            Err(e) => Err(e),
        }
    }

    /// Le fichier prêt, téléchargé directement (sans le lien reçu par mail).
    pub async fn download_export(&self) -> Result<Vec<u8>> {
        let v: Value = self.gw("user.getDataExportLink", &json!({})).await.map_err(refused)?;
        let link = v.get("link").and_then(Value::as_str).filter(|l| l.starts_with("https://"));
        let link = link.ok_or(DeezerError::Export("Deezer n'a pas donné le fichier. Réessaie plus tard."))?;
        // Pas de durée maximale : réseau bloqué, le client abandonne au bout de 20 s sans rien recevoir. Avant, tout était
        // coupé à 2 min, et à refaire depuis le début : un gros fichier n'arrivait jamais sur un réseau lent.
        let resp = self.http().get(link).send().await?.error_for_status()?;
        Ok(resp.bytes().await?.to_vec())
    }

    /// Image et page d'une ligne de classement (API publique), demandées seulement pour les lignes affichées. `None` :
    /// rien de sûr chez Deezer (plutôt que l'album d'un autre).
    pub async fn history_link(&self, kind: &str, title: &str, artist: &str, isrc: &str) -> Result<Option<HistoryLink>> {
        if !isrc.is_empty() && isrc.bytes().all(|b| b.is_ascii_alphanumeric()) {
            let v = self.public(&format!("track/isrc:{isrc}"), &[]).await?;
            if let Some(link) = link_in_track(&v, kind, title) {
                return Ok(Some(link));
            }
        }
        // Titre passé depuis sur un autre album, ou sans code : par les noms.
        let (path, query) = match kind {
            "artist" => ("search/artist", title.to_owned()),
            "album" => ("search/album", format!("{artist} {title}")),
            _ => return Ok(None),
        };
        let v = self.public(path, &[("q", query.as_str()), ("limit", "10")]).await?;
        Ok(link_in_search(&v, kind, title, artist))
    }

    async fn public(&self, path: &str, query: &[(&str, &str)]) -> Result<Value> {
        let url = format!("https://api.deezer.com/{path}");
        let resp = self.http().get(url).query(query).timeout(std::time::Duration::from_secs(8)).send().await?;
        let v: Value = resp.error_for_status()?.json().await?;
        // Trop de demandes à la suite (code 4) : à refaire plus tard, pas « introuvable ».
        match v.pointer("/error/code").and_then(Value::as_i64) {
            Some(4) => Err(DeezerError::Busy),
            _ => Ok(v),
        }
    }
}

/// Refus de Deezer en mots simples.
fn refused(e: DeezerError) -> DeezerError {
    let DeezerError::Gateway(text) = e else { return e };
    DeezerError::Export(if text.contains("Invalid code") {
        "Code incorrect."
    } else if text.contains("Try again later") {
        "Trop d'essais. Réessaie plus tard."
    } else {
        "Deezer a refusé la demande. Réessaie plus tard, ou importe le fichier à la main."
    })
}

fn same(a: &str, b: &str) -> bool {
    a.trim().to_lowercase() == b.trim().to_lowercase()
}

fn link(v: &Value, picture: &str) -> Option<HistoryLink> {
    let id = v.get("id").and_then(Value::as_u64).filter(|id| *id != 0)?;
    Some(HistoryLink { id, picture: v.get(picture).and_then(Value::as_str).filter(|p| !p.is_empty()).map(str::to_owned) })
}

fn text<'a>(v: &'a Value, path: &str) -> &'a str {
    v.pointer(path).and_then(Value::as_str).unwrap_or_default()
}

fn link_in_track(v: &Value, kind: &str, title: &str) -> Option<HistoryLink> {
    match kind {
        "artist" => {
            let all = v.get("contributors").and_then(Value::as_array).into_iter().flatten().chain(v.get("artist"));
            all.into_iter().find(|a| same(text(a, "/name"), title)).and_then(|a| link(a, "picture_medium"))
        }
        "album" => v.get("album").filter(|a| same(text(a, "/title"), title)).and_then(|a| link(a, "cover_medium")),
        _ => v.get("album").and_then(|a| link(a, "cover_medium")),
    }
}

fn link_in_search(v: &Value, kind: &str, title: &str, artist: &str) -> Option<HistoryLink> {
    let found = v.get("data")?.as_array()?.iter().find(|r| {
        if kind == "artist" {
            same(text(r, "/name"), title)
        } else {
            same(text(r, "/title"), title) && same(text(r, "/artist/name"), artist)
        }
    })?;
    link(found, if kind == "artist" { "picture_medium" } else { "cover_medium" })
}

impl History {
    /// Ajoute les écoutes d'un export (.xlsx) et renvoie le nombre de nouvelles : celles déjà là ne comptent pas deux fois,
    /// et celles que Deezer ne donne plus restent.
    pub fn import(&mut self, xlsx: &[u8]) -> Result<u32> {
        let sheet = Sheet::open(xlsx, "listeninghistory").ok_or(NOT_AN_EXPORT)?;
        let mut rows = sheet.rows();
        // Colonnes trouvées par leur nom : leur ordre peut changer.
        let head: Vec<String> = rows.next().ok_or(NOT_AN_EXPORT)?.iter().map(|c| c.trim().to_lowercase()).collect();
        let col = |name: &str| head.iter().position(|h| h == name);
        let (Some(title), Some(artist), Some(date)) = (col("song title"), col("artist"), col("date")) else { return Err(NOT_AN_EXPORT) };
        let (album, isrc, time) = (col("album title"), col("isrc"), col("listening time"));

        let mut songs: HashMap<Song, u32> = self.songs.iter().cloned().zip(0..).collect();
        // Même titre, même seconde, même durée : la même écoute (par son code : les noms changent parfois chez Deezer). Durées
        // différentes : deux écoutes envoyées ensemble, que Deezer compte toutes les deux. Avant, une seule était gardée.
        let key = |at: u64, secs: i32, s: &Song| (at, secs, if s.isrc.is_empty() { s.title.clone() } else { s.isrc.clone() });
        let mut seen: HashSet<(u64, i32, String)> =
            self.plays.iter().map(|&(at, s, secs)| key(at, secs, &self.songs[s as usize])).collect();
        let (mut added, mut read) = (0, 0);
        for row in rows {
            // Valeur absente : « None » dans le fichier.
            let cell = |i: Option<usize>| i.and_then(|i| row.get(i)).map(|c| c.trim()).filter(|c| *c != "None").unwrap_or_default();
            // Après 2100 : pas une date (un nombre lu de travers).
            let Some(at) = parse_added(&json!(cell(Some(date)))).filter(|at| *at < 4_102_444_800) else { continue };
            let song = Song {
                title: cell(Some(title)).to_owned(),
                artist: cell(Some(artist)).to_owned(),
                album: cell(album).to_owned(),
                isrc: cell(isrc).to_owned(),
            };
            if song.title.is_empty() {
                continue;
            }
            read += 1;
            let secs = cell(time).parse::<f64>().ok().filter(|s| *s >= 0.0).map_or(-1, |s| s.min(DAY as f64) as i32);
            if !seen.insert(key(at, secs, &song)) {
                continue;
            }
            let next = self.songs.len() as u32;
            let index = *songs.entry(song).or_insert_with_key(|song| {
                self.songs.push(song.clone());
                next
            });
            self.plays.push((at, index, secs));
            added += 1;
        }
        if read == 0 {
            return Err(DeezerError::Export("Aucune écoute dans ce fichier."));
        }
        self.plays.sort_unstable();
        Ok(added)
    }

    /// Copie relue du disque : `None` si elle est abîmée (une place hors de la liste ferait planter l'app).
    pub fn from_json(bytes: &[u8]) -> Option<Self> {
        let h: Self = serde_json::from_slice(bytes).ok()?;
        h.plays.iter().all(|p| (p.1 as usize) < h.songs.len() && p.0 < 4_102_444_800).then_some(h)
    }

    pub fn to_json(&self) -> Result<Vec<u8>> {
        Ok(serde_json::to_vec(self)?)
    }

    /// Chiffres de l'année `year` (0 : toutes). `by_time` : classements et graphiques en minutes, sinon en écoutes.
    /// `zone` : décalage de l'heure locale en secondes, à partir de chaque instant (heure d'été comprise), du plus ancien au plus
    /// récent. Avant, l'heure universelle du fichier s'affichait telle quelle : 1 ou 2 h de moins en France, et les écoutes
    /// d'après minuit comptées la veille.
    pub fn stats(&self, year: u32, by_time: bool, zone: &[(u64, i32)]) -> Option<HistoryStats> {
        let local = |at: u64| {
            let shift = zone[..zone.partition_point(|z| z.0 <= at)].last().map_or(0, |z| z.1);
            at.saturating_add_signed(shift.into())
        };
        let (first, last) = (local(self.plays.first()?.0), local(self.plays.last()?.0));
        let (first_year, last_year) = (civil(first / DAY).0, civil(last / DAY).0);
        let mut s = HistoryStats { years: (first_year..=last_year).collect(), ..Default::default() };
        let (mut years, mut months, mut weekdays, mut hours) = (vec![0u64; s.years.len()], [0u64; 12], [0u64; 7], [0u64; 24]);
        // Secondes ou écoutes par jour ; seuls les jours avec une écoute comptée y sont.
        let mut days: Vec<(u64, u64)> = Vec::new();
        let names = Names::new(&self.songs);
        let (mut artists, mut tracks, mut albums) = (Ranking::default(), Ranking::default(), Ranking::default());
        // Écoutes de chaque artiste dans un album : le plus écouté lui donne son nom.
        let mut on_album = vec![0u32; names.on_album.len()];
        let mut seconds = 0u64;
        for &(at, song, secs) in &self.plays {
            let at = local(at);
            let (y, m, _) = civil(at / DAY);
            let counted = !(0..COUNTED_FROM).contains(&secs);
            let time = secs.max(0) as u64;
            let value = if by_time { time } else { counted as u64 };
            if let Some(total) = years.get_mut(y.wrapping_sub(first_year) as usize) {
                *total += value;
            }
            let inside = year == 0 || y == year;
            if counted {
                // Hors de la période aussi : la première écoute y est relevée (découvertes, « depuis… »).
                let n = &names.songs[song as usize];
                tracks.add(n.track, song, at, inside, time);
                for &artist in &n.artists {
                    artists.add(artist, song, at, inside, time);
                }
                if let Some(&one) = n.on_album.first() {
                    albums.add(names.on_album[one as usize].0, song, at, inside, time);
                }
                for &i in &n.on_album {
                    on_album[i as usize] += 1;
                }
            }
            if !inside {
                continue;
            }
            if s.last == 0 {
                s.first = at;
            }
            s.last = at;
            seconds += time;
            months[m as usize - 1] += value;
            // Le 1er janvier 1970 était un jeudi.
            weekdays[((at / DAY + 3) % 7) as usize] += value;
            hours[(at % DAY / 3_600) as usize] += value;
            if !counted {
                continue;
            }
            s.plays += 1;
            s.untimed += (secs < 0) as u32;
            match days.last_mut() {
                Some((day, total)) if *day >= at / DAY => *total += value,
                _ => days.push((at / DAY, value)),
            }
        }
        // Année sans rien : les années restent, pour en choisir une autre.
        let minutes = |seconds: u64| u32::try_from((seconds + 30) / 60).unwrap_or(u32::MAX);
        let unit = |v: u64| if by_time { minutes(v) } else { v as u32 };
        s.minutes = minutes(seconds);
        s.by_year = years.into_iter().map(unit).collect();
        s.by_month = months.into_iter().map(unit).collect();
        s.by_weekday = weekdays.into_iter().map(unit).collect();
        s.by_hour = hours.into_iter().map(unit).collect();
        s.listened_days = days.len() as u32;
        let mut run = 0;
        for (i, (day, _)) in days.iter().enumerate() {
            run = if i > 0 && days[i - 1].0 + 1 == *day { run + 1 } else { 1 };
            s.streak = s.streak.max(run);
        }
        if let Some(&(day, value)) = days.iter().max_by_key(|d| d.1) {
            (s.best_day, s.best_day_value) = (day * DAY, unit(value));
        }
        if year != 0 {
            s.days = calendar(year, &days, first / DAY, last / DAY);
        }
        let period = if year == 0 { last / DAY - first / DAY + 1 } else { s.days.iter().filter(|d| **d != 5).count() as u64 };
        s.minutes_per_day = minutes(seconds / period.max(1));
        s.discovered = artists.0.values().filter(|e| e.plays > 0 && e.since >= s.first).count() as u32;
        let main_artist = |album: u32| {
            let on = names.on_album.iter().zip(&on_album).filter(|((a, _), _)| *a == album);
            on.rev().max_by_key(|(_, plays)| **plays).map_or("", |((_, artist), _)| names.artists[*artist as usize])
        };
        (s.top_artists, s.artists) = artists.top(by_time, &self.songs, |id, _| (names.artists[id as usize], ""));
        (s.top_tracks, s.tracks) = tracks.top(by_time, &self.songs, |_, s| (&s.title, &s.artist));
        (s.top_albums, s.albums) = albums.top(by_time, &self.songs, |id, s| (&s.album, main_artist(id)));
        Some(s)
    }
}

/// Artistes dont le nom contient une virgule : pas un duo.
// shortcut: les plus connus seulement ; un autre serait coupé en deux, à ajouter ici.
const WITH_COMMA: [&str; 7] = [
    "Tyler, The Creator", "Earth, Wind & Fire", "Emerson, Lake & Palmer", "Crosby, Stills, Nash & Young", "Crosby, Stills & Nash",
    "Blood, Sweat & Tears", "Peter, Paul & Mary",
];

/// Chaque artiste de « Ana, Bo » (Deezer écrit tous ceux du titre dans la même case).
fn artists_of(mut all: &str) -> Vec<&str> {
    let mut out = Vec::new();
    while !all.is_empty() {
        let whole = WITH_COMMA.iter().map(|n| n.len()).zip(WITH_COMMA).find(|(len, name)| {
            all.get(..*len).is_some_and(|a| a.eq_ignore_ascii_case(name)) && (all.len() == *len || all[*len..].starts_with(", "))
        });
        let end = whole.map(|w| w.0).or_else(|| all.find(", ")).unwrap_or(all.len());
        let name = all[..end].trim();
        if !name.is_empty() {
            out.push(name);
        }
        all = all[end..].trim_start_matches([',', ' ']);
    }
    out
}

/// Ce à quoi compte chaque entrée de `History::songs`, en numéros : les noms sont comparés une seule fois, pas à chaque écoute.
#[derive(Default)]
struct Names<'a> {
    songs: Vec<SongNames>,
    /// Nom de chaque artiste, écrit comme la dernière fois.
    artists: Vec<&'a str>,
    /// Pour chaque artiste de chaque album : l'album, l'artiste.
    on_album: Vec<(u32, u32)>,
}

struct SongNames {
    track: u32,
    artists: Vec<u32>,
    /// Places dans `Names::on_album` (vide : pas d'album).
    on_album: Vec<u32>,
}

impl<'a> Names<'a> {
    fn new(songs: &'a [Song]) -> Self {
        fn id<K: std::hash::Hash + Eq>(ids: &mut HashMap<K, u32>, key: K) -> u32 {
            let next = ids.len() as u32;
            *ids.entry(key).or_insert(next)
        }
        // Même code, noms changés depuis par Deezer (« Ana », puis « Ana, Bo ») : le même titre, sous son dernier nom.
        let newest: HashMap<&str, &Song> = songs.iter().filter(|s| !s.isrc.is_empty()).map(|s| (s.isrc.as_str(), s)).collect();
        let (mut artist_ids, mut track_ids, mut on_album_ids) = (HashMap::new(), HashMap::new(), HashMap::new());
        let mut out = Self::default();
        for song in songs {
            let named = newest.get(song.isrc.as_str()).copied().unwrap_or(song);
            let mut artists = Vec::new();
            for name in artists_of(&named.artist) {
                let artist = id(&mut artist_ids, name.to_lowercase());
                match out.artists.get_mut(artist as usize) {
                    Some(known) => *known = name,
                    None => out.artists.push(name),
                }
                if !artists.contains(&artist) {
                    artists.push(artist);
                }
            }
            let mut any_order = artists.clone(); // « Ana, Bo » ou « Bo, Ana », selon le fichier
            any_order.sort_unstable();
            let title = named.title.to_lowercase();
            // « Intro » de deux albums : deux titres. Les autres, sous deux codes (single puis album), sont le même.
            let code = matches!(title.as_str(), "intro" | "outro" | "interlude" | "skit").then_some(named.isrc.as_str());
            let track = id(&mut track_ids, (title, any_order, code));
            // Un album garde tous ses titres, avec ou sans invités : ceux du même nom qui ont un artiste en commun vont ensemble
            // (deux « Best of » d'artistes différents restent séparés). Avant, chaque duo faisait un album à part.
            let mut on_album = Vec::new();
            let album = song.album.to_lowercase();
            for &artist in artists.iter().filter(|_| !album.is_empty()) {
                let i = id(&mut on_album_ids, (album.clone(), artist));
                if i as usize == out.on_album.len() {
                    out.on_album.push((i, artist));
                }
                on_album.push(i);
            }
            let group = |out: &Self, i: u32| out.on_album[i as usize].0;
            if let Some(to) = on_album.iter().map(|&i| group(&out, i)).min() {
                for &i in &on_album {
                    let from = group(&out, i);
                    if from != to {
                        out.on_album.iter_mut().filter(|a| a.0 == from).for_each(|a| a.0 = to);
                    }
                }
            }
            out.songs.push(SongNames { track, artists, on_album });
        }
        out
    }
}

#[derive(Default)]
struct Entry {
    plays: u32,
    seconds: u64,
    since: u64,
    /// Dernier titre écouté de ce groupe : son nom tel qu'il est écrit, et son code.
    song: u32,
}

#[derive(Default)]
struct Ranking(HashMap<u32, Entry>);

impl Ranking {
    fn add(&mut self, key: u32, song: u32, at: u64, inside: bool, time: u64) {
        let e = self.0.entry(key).or_insert_with(|| Entry { since: at, ..Default::default() });
        if inside {
            e.plays += 1;
            e.seconds += time;
            e.song = song;
        }
    }

    /// Les premiers, et leur nombre total dans la période.
    fn top<'s>(self, by_time: bool, songs: &'s [Song], name: impl Fn(u32, &'s Song) -> (&'s str, &'s str)) -> (Vec<HistoryTop>, u32) {
        let mut list: Vec<(u32, Entry)> = self.0.into_iter().filter(|(_, e)| e.plays > 0).collect();
        let total = list.len() as u32;
        // À égalité, le plus ancien d'abord, puis sa place : l'ordre ne change pas d'un affichage à l'autre.
        list.sort_unstable_by_key(|(id, e)| {
            let by = if by_time { (e.seconds, e.plays as u64) } else { (e.plays as u64, e.seconds) };
            (std::cmp::Reverse(by), e.since, *id)
        });
        list.truncate(TOP);
        let rows = list.into_iter().map(|(id, e)| {
            let song = &songs[e.song as usize];
            let (title, artist) = name(id, song);
            HistoryTop {
                title: title.to_owned(),
                artist: artist.to_owned(),
                isrc: song.isrc.clone(),
                plays: e.plays,
                minutes: ((e.seconds + 30) / 60) as u32,
                since: e.since,
            }
        });
        (rows.collect(), total)
    }
}

/// Chaque jour de l'année, en 4 forces de même taille (un jour record n'écrase pas les autres).
fn calendar(year: u32, days: &[(u64, u64)], first: u64, last: u64) -> Vec<u8> {
    let new_year = |y: u32| parse_added(&json!(format!("{y}-01-01 00:00:00"))).map(|s| s / DAY);
    let (Some(start), Some(end)) = (new_year(year), new_year(year + 1)) else { return Vec::new() };
    let mut out: Vec<u8> = (start..end).map(|d| if (first..=last).contains(&d) { 0 } else { 5 }).collect();
    let mut sorted: Vec<u64> = days.iter().map(|d| d.1).collect();
    sorted.sort_unstable();
    for (day, value) in days {
        let rank = sorted.partition_point(|v| v <= value);
        if let Some(cell) = day.checked_sub(start).and_then(|i| out.get_mut(i as usize)) {
            *cell = (rank * 4).div_ceil(sorted.len()) as u8;
        }
    }
    out
}

/// Année, mois, jour d'un nombre de jours depuis 1970 (algorithme de Howard Hinnant, l'inverse de `parse_added`).
fn civil(days: u64) -> (u32, u32, u32) {
    let z = days + 719_468;
    let doe = z % 146_097;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    ((yoe + z / 146_097 * 400 + (m <= 2) as u64) as u32, m as u32, (doy - (153 * mp + 2) / 5 + 1) as u32)
}

// --- Lecture du fichier Excel (un ZIP de fichiers XML) : une seule feuille de texte à lire, sans bibliothèque de plus.

struct Sheet {
    xml: String,
    shared: Vec<String>,
}

impl Sheet {
    /// La feuille dont le nom contient `name` (en minuscules).
    fn open(zip: &[u8], name: &str) -> Option<Self> {
        let book = unzip(zip, "xl/workbook.xml")?;
        let sheet = tags(&book, "sheet").find(|t| attr(t, "name").is_some_and(|n| n.to_lowercase().contains(name)))?;
        let id = attr(sheet, "r:id")?;
        let rels = unzip(zip, "xl/_rels/workbook.xml.rels")?;
        let target = tags(&rels, "Relationship").find(|t| attr(t, "Id") == Some(id)).and_then(|t| attr(t, "Target"))?;
        let path = target.strip_prefix('/').map_or_else(|| format!("xl/{target}"), str::to_owned);
        let shared = unzip(zip, "xl/sharedStrings.xml").unwrap_or_default();
        Some(Self { xml: unzip(zip, &path)?, shared: shared.split("<si>").skip(1).map(texts).collect() })
    }

    fn rows(&self) -> impl Iterator<Item = Vec<String>> + '_ {
        self.xml.split("<row").skip(1).map(|row| {
            let mut out: Vec<String> = Vec::new();
            for cell in row.split("<c").skip(1).filter(|c| c.starts_with([' ', '>'])) {
                let Some((head, body)) = cell.split_once('>') else { continue };
                // Cellule vide non écrite : la place vient de son nom (« C12 »).
                let at = attr(head, "r").map_or(out.len(), |r| {
                    let letters = r.bytes().take_while(u8::is_ascii_uppercase);
                    letters.fold(0usize, |n, b| n.saturating_mul(26).saturating_add((b - b'A') as usize + 1)).saturating_sub(1)
                });
                if at >= 100 {
                    continue;
                }
                out.resize(out.len().max(at + 1), String::new());
                if head.ends_with('/') {
                    continue;
                }
                let value = || body.split_once("<v>").and_then(|(_, v)| v.split_once("</v>")).map_or("", |(v, _)| v);
                out[at] = match attr(head, "t") {
                    Some("inlineStr") => texts(body),
                    Some("s") => value().parse::<usize>().ok().and_then(|i| self.shared.get(i).cloned()).unwrap_or_default(),
                    _ => unescape(value()),
                };
            }
            out
        })
    }
}

/// Balises `<nom …>` : ce qu'il y a entre le nom et « > ».
fn tags<'a>(xml: &'a str, name: &'a str) -> impl Iterator<Item = &'a str> {
    xml.split('<').filter_map(move |t| t.strip_prefix(name).filter(|t| t.starts_with(' '))?.split('>').next())
}

fn attr<'a>(tag: &'a str, name: &str) -> Option<&'a str> {
    let starts = |i: usize| tag[..i].ends_with(char::is_whitespace) && tag[i + name.len()..].starts_with("=\"");
    let at = tag.match_indices(name).map(|(i, _)| i).find(|i| starts(*i))?;
    tag[at + name.len() + 2..].split('"').next()
}

/// Morceaux `<t>` mis bout à bout.
fn texts(xml: &str) -> String {
    let parts = xml.split("<t").skip(1).filter(|p| p.starts_with(['>', ' '])).filter_map(|p| p.split_once('>'));
    parts.map(|(_, p)| unescape(p.split('<').next().unwrap_or_default())).collect()
}

fn unescape(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut rest = s;
    while let Some(i) = rest.find('&') {
        out.push_str(&rest[..i]);
        rest = &rest[i + 1..];
        let found = rest.split_once(';').and_then(|(code, after)| {
            let c = match code {
                "amp" => '&',
                "lt" => '<',
                "gt" => '>',
                "quot" => '"',
                "apos" => '\'',
                _ => {
                    let n = code.strip_prefix('#')?;
                    char::from_u32(n.strip_prefix('x').map_or_else(|| n.parse(), |h| u32::from_str_radix(h, 16)).ok()?)?
                }
            };
            Some((c, after))
        });
        let (c, after) = found.unwrap_or(('&', rest));
        out.push(c);
        rest = after;
    }
    out.push_str(rest);
    out
}

/// Un fichier du ZIP, déplié. `None` : absent ou abîmé.
fn unzip(zip: &[u8], name: &str) -> Option<String> {
    let int = |at: usize, len: usize| Some(zip.get(at..at.checked_add(len)?)?.iter().rev().fold(0usize, |n, b| n << 8 | *b as usize));
    // Sommaire à la fin du fichier, après un commentaire de 64 Ko au plus.
    let tail = zip.len().saturating_sub(65_557);
    let end = tail + zip[tail..].windows(4).rposition(|w| w == b"PK\x05\x06")?;
    let mut at = int(end + 16, 4)?;
    for _ in 0..int(end + 10, 2)? {
        if zip.get(at..at + 4)? != b"PK\x01\x02" {
            return None;
        }
        let (name_len, extra, comment) = (int(at + 28, 2)?, int(at + 30, 2)?, int(at + 32, 2)?);
        if zip.get(at + 46..at + 46 + name_len)? != name.as_bytes() {
            at += 46 + name_len + extra + comment;
            continue;
        }
        let local = int(at + 42, 4)?;
        let start = local + 30 + int(local + 26, 2)? + int(local + 28, 2)?;
        let data = zip.get(start..start + int(at + 20, 4)?)?;
        let mut out = Vec::new();
        match int(at + 10, 2)? {
            0 => out.extend_from_slice(data),
            8 => {
                flate2::read::DeflateDecoder::new(data).take(MAX_SHEET).read_to_end(&mut out).ok()?;
            }
            _ => return None,
        }
        return Some(String::from_utf8(out).unwrap_or_else(|e| String::from_utf8_lossy(e.as_bytes()).into_owned()));
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    /// ZIP minimal : un fichier sur deux compressé.
    fn zip(files: &[(&str, String)]) -> Vec<u8> {
        let (mut out, mut dir) = (Vec::new(), Vec::new());
        for (i, (name, text)) in files.iter().enumerate() {
            let data = if i % 2 == 0 {
                text.clone().into_bytes()
            } else {
                let mut z = flate2::write::DeflateEncoder::new(Vec::new(), flate2::Compression::default());
                z.write_all(text.as_bytes()).unwrap();
                z.finish().unwrap()
            };
            let at = out.len() as u32;
            let mut common = Vec::new();
            for v in [20u16, 0, if i % 2 == 0 { 0 } else { 8 }, 0, 0] {
                common.extend(v.to_le_bytes());
            }
            for v in [0u32, data.len() as u32, text.len() as u32, name.len() as u32] {
                common.extend(v.to_le_bytes());
            }
            out.extend(b"PK\x03\x04");
            out.extend(&common);
            out.extend(name.as_bytes());
            out.extend(&data);
            dir.extend(b"PK\x01\x02\x14\0");
            dir.extend(&common);
            dir.extend([0u8; 10]);
            dir.extend(at.to_le_bytes());
            dir.extend(name.as_bytes());
        }
        let at = out.len() as u32;
        out.extend(&dir);
        out.extend(b"PK\x05\x06\0\0\0\0");
        out.extend((files.len() as u16).to_le_bytes());
        out.extend((files.len() as u16).to_le_bytes());
        out.extend((dir.len() as u32).to_le_bytes());
        out.extend(at.to_le_bytes());
        out.extend([0, 0]);
        out
    }

    const HEAD: [&str; 9] =
        ["Song Title", "Artist", "ISRC", "Album Title", "IP Address", "Listening Time", "Platform Name", "Platform Model", "Date"];

    /// Export comme celui de Deezer (noms inventés) : titre, artiste, code, album, secondes, date.
    fn export(rows: &[[&str; 6]]) -> Vec<u8> {
        let line = |cells: &[&str]| {
            let cell = |(i, c): (usize, &&str)| format!(r#"<c r="{}1" t="inlineStr"><is><t>{c}</t></is></c>"#, (b'A' + i as u8) as char);
            format!("<row r=\"1\">{}</row>", cells.iter().enumerate().map(cell).collect::<String>())
        };
        let body: String = rows.iter().map(|r| line(&[r[0], r[1], r[2], r[3], "203.0.113.7", r[4], "ios", "None", r[5]])).collect();
        let book = r#"<workbook><sheets><sheet name="1_user" sheetId="1" r:id="rId1"/><sheet name="10_listeningHistory" sheetId="2" r:id="rId2"/></sheets></workbook>"#;
        let rels = r#"<Relationships><Relationship Id="rId1" Target="worksheets/sheet1.xml"/><Relationship Target="/xl/worksheets/sheet2.xml" Id="rId2"/></Relationships>"#;
        zip(&[
            ("xl/workbook.xml", book.into()),
            ("xl/_rels/workbook.xml.rels", rels.into()),
            ("xl/worksheets/sheet1.xml", "<worksheet/>".into()),
            ("xl/worksheets/sheet2.xml", format!("<worksheet><cols><col min=\"1\"/></cols><sheetData>{}{body}</sheetData></worksheet>", line(&HEAD))),
        ])
    }

    fn sample() -> Vec<u8> {
        export(&[
            ["Rouge &amp; Bleu", "Ana", "AA1", "Couleurs", "180", "2023-12-31 23:59:00"],
            ["Rouge &amp; Bleu", "Ana", "AA1", "Couleurs", "200", "2024-01-01 08:00:00"],
            ["Vert", "ANA", "AA2", "Couleurs", "-1", "2024-01-02 08:10:00"],
            ["Passé", "Bo", "BB1", "None", "12", "2024-01-02 09:00:00"],
            ["Long", "Bo", "BB2", "Nuit", "3600", "2024-03-04 22:00:00"],
            ["Sans date", "Bo", "BB3", "Nuit", "90", "None"],
        ])
    }

    #[test]
    fn history_is_read_and_counted() {
        let mut h = History::default();
        assert_eq!(h.import(&sample()).unwrap(), 5);
        // Adresse IP jamais gardée.
        assert!(!String::from_utf8(h.to_json().unwrap()).unwrap().contains("203.0"));
        let h = History::from_json(&h.to_json().unwrap()).unwrap();

        let all = h.stats(0, false, &[]).unwrap();
        assert_eq!((&all.years[..], &all.by_year[..]), (&[2023, 2024][..], &[1, 3][..]));
        // Moins de 30 s : pas une écoute, mais son temps compte (180 + 200 + 12 + 3600 s).
        assert_eq!((all.plays, all.minutes, all.untimed), (4, 67, 1));
        assert_eq!((all.artists, all.tracks, all.albums, all.discovered), (2, 3, 2, 2));
        assert_eq!((all.listened_days, all.streak), (4, 3));
        assert_eq!(all.minutes_per_day, 1); // 67 min du 31 décembre au 4 mars : 65 jours
        assert!(all.days.is_empty());
        let top = &all.top_tracks[0];
        assert_eq!((top.title.as_str(), top.artist.as_str(), top.plays), ("Rouge & Bleu", "Ana", 2));
        assert_eq!((all.top_artists[0].plays, all.top_artists.len()), (3, 2)); // « Ana » et « ANA » : le même

        let y = h.stats(2024, true, &[]).unwrap();
        assert_eq!(y.top_artists[0].title, "Bo");
        assert_eq!((y.plays, y.discovered), (3, 1)); // Ana déjà écoutée en 2023
        assert_eq!(h.stats(2023, true, &[]).unwrap().minutes_per_day, 3); // 2023 : un seul jour dans le fichier, 180 s
        assert_eq!((y.by_month[0], y.by_month[2], y.by_hour[22]), (4, 60, 60));
        assert_eq!((y.by_weekday[0], y.best_day_value), (63, 60)); // 1er janvier et 4 mars 2024 : des lundis
        assert_eq!((y.days.len(), y.days[0], y.days[2], y.days[63], y.days[64]), (366, 3, 0, 4, 5));
        // Année sans écoute : vide, mais les autres restent proposées.
        let none = h.stats(2019, false, &[]).unwrap();
        assert_eq!((none.plays, none.years.len()), (0, 2));
    }

    #[test]
    fn history_second_export_adds_only_new_plays() {
        let mut h = History::default();
        h.import(&sample()).unwrap();
        assert_eq!(h.import(&sample()).unwrap(), 0);
        let more = export(&[
            ["Vert", "Ana", "AA2", "Couleurs (Deluxe)", "-1", "2024-01-02 08:10:00"],
            ["Neuf", "Cy", "CC1", "Un", "100", "2022-05-05 10:00:00"],
        ]);
        assert_eq!(h.import(&more).unwrap(), 1);
        assert_eq!(h.stats(0, false, &[]).unwrap().years, [2022, 2023, 2024]);
    }

    /// Vu dans un vrai export : dates en heure universelle, invités dans la même case que l'artiste, noms changés depuis.
    #[test]
    fn history_counts_like_the_real_file() {
        let mut h = History::default();
        h.import(&export(&[
            ["Un", "Ana", "AA1", "Couleurs", "100", "2024-03-30 22:30:00"],
            ["Deux", "Ana, Bo", "AA2", "Couleurs", "100", "2024-03-31 22:30:00"],
            ["Un", "Ana, Cy", "AA1", "Couleurs", "100", "2024-04-01 10:00:00"], // renommé depuis
            ["Trois", "Dee", "DD1", "Couleurs", "100", "2024-04-01 11:00:00"],  // autre album du même nom
            ["Trois", "Dee", "DD1", "Couleurs", "40", "2024-04-01 11:00:00"],   // deux écoutes envoyées ensemble
            ["Trois", "Dee", "DD1", "Couleurs", "40", "2024-04-01 11:00:00"],   // ligne en double
            ["Ville", "Tyler, The Creator, Bo", "TT1", "Igor", "100", "2024-04-01 12:00:00"],
            ["Intro", "Eve", "EE1", "Premier", "100", "2024-04-02 12:00:00"],
            ["Intro", "Eve", "EE2", "Second", "100", "2024-04-02 13:00:00"],
        ]))
        .unwrap();
        // Paris : + 1 h, puis + 2 h à partir du 31 mars 2024 à 1 h (heure universelle).
        let s = h.stats(0, false, &[(0, 3_600), (1_711_846_800, 7_200)]).unwrap();
        assert_eq!((s.plays, s.by_hour[23], s.by_hour[0], s.by_hour[12], s.listened_days), (8, 1, 1, 1, 3));
        let list = |tops: &[HistoryTop]| tops.iter().map(|t| format!("{} {} {}", t.title, t.artist, t.plays)).collect::<Vec<_>>();
        assert_eq!(list(&s.top_artists), ["Ana  3", "Cy  2", "Bo  2", "Eve  2", "Dee  2", "Tyler, The Creator  1"]);
        assert_eq!(list(&s.top_tracks), ["Un Ana, Cy 2", "Trois Dee 2", "Deux Ana, Bo 1", "Ville Tyler, The Creator, Bo 1", "Intro Eve 1", "Intro Eve 1"]);
        assert_eq!(list(&s.top_albums), ["Couleurs Ana 3", "Couleurs Dee 2", "Igor Tyler, The Creator 1", "Premier Eve 1", "Second Eve 1"]);
    }

    #[test]
    fn history_bad_files_are_refused() {
        let mut h = History::default();
        let good = sample();
        assert!(h.import(b"").is_err() && h.import(b"pas un zip").is_err());
        assert!(h.import(&export(&[])).is_err());
        assert!(h.plays.is_empty());
        assert!(h.stats(0, false, &[]).is_none());
        // Coupé ou abîmé n'importe où : jamais de plantage.
        for at in 0..good.len() {
            let _ = History::default().import(&good[..at]);
            let mut bad = good.clone();
            bad[at] ^= 0xFF;
            let mut h = History::default();
            if h.import(&bad).is_ok() {
                h.stats(0, true, &[]);
            }
        }
        assert!(History::from_json(br#"{"songs":[],"plays":[[1,0,5]]}"#).is_none());
    }

    #[test]
    fn history_dates_come_back_the_same() {
        for (day, date) in [(0, (1970, 1, 1)), (19_782, (2024, 2, 29)), (19_783, (2024, 3, 1)), (20_453, (2025, 12, 31))] {
            assert_eq!(civil(day), date);
            assert_eq!(parse_added(&json!(format!("{}-{:02}-{:02} 00:00:01", date.0, date.1, date.2))), Some(day * DAY + 1));
        }
    }

    #[test]
    fn history_links_only_for_the_right_name() {
        let t = json!({ "artist": { "id": 1, "name": "Ana" }, "contributors": [{ "id": 2, "name": "Bo", "picture_medium": "p" }],
            "album": { "id": 3, "title": "Compilation", "cover_medium": "c" } });
        assert_eq!(link_in_track(&t, "artist", "bo").unwrap().id, 2);
        assert_eq!(link_in_track(&t, "track", "x").unwrap().id, 3);
        assert!(link_in_track(&t, "album", "Couleurs").is_none() && link_in_track(&t, "artist", "Cy").is_none());
        let s = json!({ "data": [{ "id": 4, "title": "Couleurs", "artist": { "name": "Cy" } }, { "id": 5, "title": "Couleurs", "artist": { "name": "Ana" } }] });
        assert_eq!(link_in_search(&s, "album", "couleurs", "ANA").unwrap().id, 5);
    }
}
