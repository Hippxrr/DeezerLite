//! Podcasts : recherche, page d'un podcast (ses épisodes), podcasts suivis, adresse du fichier d'un épisode.
//!
//! Un épisode voyage dans l'app comme un titre (`TrackInfo`) : son numéro Deezer décalé de `EPISODE_BASE` (il ne croise
//! jamais celui d'un titre), le podcast à la place de l'album (« Aller à l'album » ouvre le podcast). Son fichier est un
//! simple MP3 chez l'hébergeur du podcast (`EPISODE_DIRECT_STREAM_URL`), non chiffré. Les podcasts hébergés par Deezer
//! lui-même (sans adresse directe) ne sont pas encore lisibles : grisés (`restricted`).

use crate::catalog::{image, vs};
use crate::{parse_added, Card, DeezerClient, DeezerError, Result, TrackInfo};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::time::{SystemTime, UNIX_EPOCH};

/// Décalage des numéros d'épisode dans la file : 2^52, au-dessus de tout numéro de titre, et encore exact en JavaScript.
pub const EPISODE_BASE: i64 = 1 << 52;

pub fn is_episode(id: i64) -> bool {
    id >= EPISODE_BASE
}

/// Page d'un podcast : sa carte, sa description, s'il est suivi, et une page de ses épisodes (du plus récent au plus ancien).
#[derive(Debug, Clone, Serialize)]
pub struct Podcast {
    pub card: Card,
    pub description: String,
    pub favorite: bool,
    pub episodes: Vec<TrackInfo>,
    /// Nombre total d'épisodes (les suivants se demandent avec `start`).
    pub total: u32,
}

/// Où en est un épisode, sur cet appareil ou sur le compte Deezer.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct EpisodeMark {
    /// Numéro décalé (voir `EPISODE_BASE`).
    pub id: i64,
    /// Position en ms ; -1 : écouté jusqu'au bout ; 0 : plus rien (remis à « non écouté »).
    pub ms: i64,
    /// Quand, en secondes depuis 1970 (0 : inconnu, position d'avant cette synchronisation).
    pub at: u64,
    /// Deezer a cette position ; sinon, elle reste à envoyer.
    pub sent: bool,
}

const MARKS: &str = "query EpisodeMarks { me { rawPodcastEpisodeBookmarks(lastDays: 3650) { episodeId position isPlayed bookmarkedAt } } }";
const MARK: &str = "mutation EpisodeMark($id: String!, $at: Int!) { out: bookmarkPodcastEpisode(episodeId: $id, offset: $at) { status bookmark { bookmarkedAt } } }";
const MARK_PLAYED: &str = "mutation EpisodePlayed($id: String!) { out: markAsPlayedPodcastEpisode(episodeId: $id) { status bookmark { bookmarkedAt } } }";
const UNMARK: &str = "mutation EpisodeUnmark($id: String!) { out: unbookmarkPodcastEpisode(episodeId: $id) { status } }";

/// Positions du compte (Deezer les donne en secondes).
fn account_marks(list: &[Value]) -> Vec<EpisodeMark> {
    list.iter()
        .filter_map(|v| {
            let id: i64 = vs(v, "episodeId").parse().ok().filter(|n| (1..EPISODE_BASE).contains(n))?;
            let played = v.get("isPlayed").and_then(Value::as_bool).unwrap_or(false);
            let ms = if played { -1 } else { v.get("position").and_then(Value::as_i64).unwrap_or(0).max(0) * 1000 };
            Some(EpisodeMark { id: EPISODE_BASE + id, ms, at: parse_added(v.get("bookmarkedAt")?)?, sent: true })
        })
        .collect()
}

/// Ce qui change ici (`.0`), et ce qui reste à envoyer (`.1`, avec « Deezer a déjà une position pour cet épisode »). La plus
/// récente gagne.
// shortcut: l'heure de l'appareil est comparée à celle de Deezer ; très fausse, la position d'un autre appareil peut gagner à tort.
fn plan_marks(local: &[EpisodeMark], account: &[EpisodeMark], now: u64) -> (Vec<EpisodeMark>, Vec<(EpisodeMark, bool)>) {
    let known: HashMap<i64, EpisodeMark> = account.iter().map(|m| (m.id, *m)).collect();
    let secs = |ms: i64| if ms < 0 { i64::MAX } else { ms / 1000 }; // écouté : plus loin que toute position
    let oldest = account.iter().map(|m| m.at).min().unwrap_or(0);
    let (mut here, mut there) = (Vec::new(), Vec::new());
    for m in local {
        match known.get(&m.id) {
            Some(a) if secs(a.ms) == secs(m.ms) => {
                if !m.sent || a.at != m.at {
                    here.push(EpisodeMark { ms: m.ms, ..*a });
                }
            }
            // Position d'avant cette synchronisation, sans date : la plus avancée des deux est gardée.
            Some(a) if !m.sent && (if m.at == 0 { secs(m.ms) > secs(a.ms) } else { m.at >= a.at }) => there.push((*m, true)),
            Some(a) => here.push(*a),
            None if !m.sent && m.ms != 0 => there.push((*m, false)),
            None if !m.sent => here.push(EpisodeMark { sent: true, ..*m }),
            // Effacée sur un autre appareil. Vieille de plus de 30 jours, ou plus que tout ce que Deezer a rendu : peut-être
            // seulement oubliée par Deezer, elle reste ici.
            None if m.at >= oldest && m.at + 30 * 86_400 > now => here.push(EpisodeMark { ms: 0, ..*m }),
            None => {}
        }
    }
    here.extend(account.iter().filter(|a| a.ms != 0 && !local.iter().any(|m| m.id == a.id)));
    (here, there)
}

/// Carte d'un podcast (`SHOW_*`) ; `None` sans numéro.
pub(crate) fn podcast_card(v: &Value) -> Option<Card> {
    let id: u64 = vs(v, "SHOW_ID").parse().ok().filter(|&n| n > 0)?;
    let label = vs(v, "LABEL_NAME");
    Some(Card {
        kind: "podcast",
        id,
        title: vs(v, "SHOW_NAME"),
        subtitle: if label.is_empty() { "Podcast".into() } else { label },
        cover_url: image("talk", &vs(v, "SHOW_ART_MD5"), 500),
        owned: false,
        date: String::new(),
        group: "",
        key: String::new(),
        explicit: false,
    })
}

/// Épisode (`EPISODE_*`) en titre de la file ; `None` sans numéro.
pub(crate) fn episode(v: &Value) -> Option<TrackInfo> {
    let id: i64 = vs(v, "EPISODE_ID").parse().ok().filter(|&n| n > 0)?;
    let show = vs(v, "SHOW_NAME");
    let md5 = Some(vs(v, "EPISODE_IMAGE_MD5")).filter(|m| !m.is_empty()).unwrap_or_else(|| vs(v, "SHOW_ART_MD5"));
    let direct = vs(v, "SHOW_IS_DIRECT_STREAM") != "0";
    let available = v.get("AVAILABLE").and_then(Value::as_bool).unwrap_or(true);
    let published = vs(v, "EPISODE_PUBLISHED_TIMESTAMP");
    Some(TrackInfo {
        id: EPISODE_BASE + id,
        title: vs(v, "EPISODE_TITLE"),
        artist: show.clone(),
        album: show,
        duration_s: vs(v, "DURATION").parse().unwrap_or(0),
        cover_url: image("talk", &md5, 500),
        track_token: None,
        quality: None,
        added_at: None,
        release_date: published.get(..10).map(str::to_owned),
        fallback_id: None,
        restricted: !(direct && available),
        artist_id: 0,
        album_id: vs(v, "SHOW_ID").parse().unwrap_or(0),
        artists: Vec::new(),
        full_artists: true,
        disk: 0,
        explicit: false,
    })
}

/// Pubs insérées par Megaphone, d'après son en-tête `x-megaphone-payload-2` : des emplacements
/// « campagne#fin#pre|mid|post#rang#début#… » (octets, fin comprise) séparés par des virgules, puis « @… ».
pub(crate) fn megaphone_cuts(header: &str) -> Vec<(u64, u64)> {
    let slots = header.rsplit_once('@').map_or(header, |(s, _)| s);
    slots
        .split(',')
        .filter_map(|s| {
            let f: Vec<&str> = s.split('#').collect();
            matches!(f.get(2), Some(&("pre" | "mid" | "post"))).then_some(())?;
            Some((f.get(4)?.parse().ok()?, f.get(1)?.parse::<u64>().ok()? + 1))
        })
        .collect()
}

/// Pubs insérées par Audiomeans (RTL, Konbini…), d'après le paramètre `ap` de l'adresse finale (« début-fin,… »).
/// Ses repères sont décalés et imprécis de quelques octets (mesuré sur une vingtaine de podcasts) : des pubs
/// collées l'une à l'autre sont réunies, la coupe commence au plus tôt au début du son (`audio`, après l'étiquette
/// ID3) et finit juste avant la trame qui reprend l'épisode. Au pire une trame (26 ms) abîmée à la jonction, que le
/// décodeur saute.
pub(crate) fn audiomeans_cuts(ap: &str, audio: u64) -> Vec<(u64, u64)> {
    let mut cuts: Vec<(u64, u64)> = Vec::new();
    for (a, b) in ap.split(',').filter_map(|s| {
        let (a, b) = s.split_once('-')?;
        Some((a.parse::<u64>().ok()?, b.parse::<u64>().ok()?))
    }) {
        match cuts.last_mut() {
            // Collée à la précédente (début = fin précédente + 1) : une seule coupe.
            Some(last) if last.1 == a + 3 => last.1 = b + 4,
            _ => cuts.push(((a + 5).max(audio), b + 4)),
        }
    }
    cuts
}

/// Épisode Simplecast (RMC, Mel Robbins, Serial…) : son numéro, dans « …simplecastaudio.com/<podcast>/episodes/<numéro>/… »
/// (aussi derrière des adresses de comptage comme podtrac, qui la gardent entière).
pub(crate) fn simplecast_episode(url: &str) -> Option<&str> {
    let id = url.split_once("simplecastaudio.com/")?.1.split_once("/episodes/")?.1.get(..36)?;
    id.bytes().all(|c| c.is_ascii_hexdigit() || c == b'-').then_some(id)
}

/// Longueur de la trame MP3 (MPEG-1 couche III) au début de `head`, si c'est un en-tête Xing/Info : il donne la durée
/// du fichier entier, pubs comprises, et doit partir avec elles.
/// shortcut: MPEG-1 couche III seulement (tous les fichiers Audiomeans vus), à étendre si un autre format apparaît.
pub(crate) fn info_frame_len(head: &[u8]) -> Option<u64> {
    let h = head.get(..4)?;
    if h[0] != 0xFF || h[1] & 0xFE != 0xFA {
        return None;
    }
    const KBPS: [u64; 15] = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320];
    let kbps = KBPS.get(usize::from(h[2] >> 4)).copied().filter(|&k| k > 0)?;
    let rate = [44_100u64, 48_000, 32_000].get(usize::from((h[2] >> 2) & 3)).copied()?;
    let len = 144_000 * kbps / rate + u64::from((h[2] >> 1) & 1);
    head.windows(4).any(|w| w == b"Info" || w == b"Xing").then_some(len)
}

/// Fin de l'en-tête Xing/Info au début du son gardé, après les quelques octets que la coupe d'une pub peut laisser.
pub(crate) fn info_frame_end(head: &[u8]) -> Option<u64> {
    (0..=16).find_map(|i| Some(i as u64 + info_frame_len(head.get(i..(i + 64).min(head.len()))?)?))
}

/// Format du fichier d'un épisode d'après son adresse (« mp3 », « m4a »…).
pub fn episode_ext(url: &str) -> Option<String> {
    let path = url.split(['?', '#']).next()?.split_once("://")?.1.split_once('/')?.1;
    let ext = path.rsplit('/').next()?.rsplit_once('.')?.1.to_lowercase();
    ((2..=4).contains(&ext.len()) && ext.chars().all(|c| c.is_ascii_alphanumeric())).then_some(ext)
}

/// Épisodes d'une réponse (`data` d'une liste, ou la liste elle-même).
pub(crate) fn episodes(v: &Value) -> Vec<TrackInfo> {
    let list = v.get("data").unwrap_or(v);
    list.as_array().map(|a| a.iter().filter_map(episode).collect()).unwrap_or_default()
}

/// Podcasts d'une réponse (`data` d'une liste, ou la liste elle-même).
pub(crate) fn podcast_cards(v: &Value) -> Vec<Card> {
    let list = v.get("data").unwrap_or(v);
    list.as_array().map(|a| a.iter().filter_map(podcast_card).collect()).unwrap_or_default()
}

impl DeezerClient {
    /// Option Podcasts de l'app. Changée : l'accueil gardé est oublié (relu avec ou sans podcasts).
    pub fn set_podcasts(&self, on: bool) {
        if self.podcasts.swap(on, std::sync::atomic::Ordering::Relaxed) != on {
            self.forget_home();
        }
    }

    pub(crate) fn podcasts_on(&self) -> bool {
        self.podcasts.load(std::sync::atomic::Ordering::Relaxed)
    }

    /// Page d'un podcast, avec `nb` épisodes à partir de `start`.
    pub async fn podcast(&self, id: u64, start: u32, nb: u32) -> Result<Podcast> {
        let uid = self.user_id().await.unwrap_or(0);
        let body = json!({ "SHOW_ID": id.to_string(), "NB": nb, "START": start, "LANG": self.lang(), "USER_ID": uid.to_string() });
        let r: Value = self.gw("deezer.pageShow", &body).await?;
        let data = r.get("DATA").unwrap_or(&Value::Null);
        let card = podcast_card(data).ok_or(DeezerError::NoMediaSource)?;
        let list = r.get("EPISODES").unwrap_or(&Value::Null);
        let episodes = list.get("data").and_then(Value::as_array).map(|a| a.iter().filter_map(episode).collect()).unwrap_or_default();
        let total = vs(list, "total").parse().unwrap_or(0);
        let favorite = match r.get("FAVORITE_STATUS") {
            Some(Value::Bool(b)) => *b,
            Some(v) => vs(&json!({ "v": v }), "v") == "1",
            None => false,
        };
        Ok(Podcast { card, description: vs(data, "SHOW_DESCRIPTION"), favorite, episodes, total })
    }

    /// Fiche d'un épisode (`id` : numéro Deezer, sans décalage).
    async fn episode_data(&self, id: i64) -> Result<Value> {
        self.gw("episode.getData", &json!({ "EPISODE_ID": id.to_string() })).await
    }

    /// Épisode en titre de la file (`id` : numéro décalé, voir `EPISODE_BASE`).
    pub async fn episode_info(&self, id: i64) -> Result<TrackInfo> {
        episode(&self.episode_data(id - EPISODE_BASE).await?).ok_or(DeezerError::NoMediaSource)
    }

    /// Adresse du fichier d'un épisode (`id` : numéro décalé). Redemandée à chaque lecture : l'hébergeur peut la changer.
    pub async fn episode_url(&self, id: i64) -> Result<String> {
        let v = self.episode_data(id - EPISODE_BASE).await?;
        Some(vs(&v, "EPISODE_DIRECT_STREAM_URL")).filter(|u| u.starts_with("http")).ok_or(DeezerError::NoMediaSource)
    }

    /// Adresse du fichier d'un épisode et plages d'octets des pubs que son hébergeur y a insérées (vide si inconnues).
    /// Megaphone et Audiomeans les indiquent : une demande d'un octet donne l'adresse finale (même assemblage de pubs
    /// pour la lecture) et leur emplacement. En cas d'échec, l'adresse de Deezer, sans rien retirer.
    pub async fn episode_stream(&self, id: i64) -> Result<(String, Vec<(u64, u64)>)> {
        let url = self.episode_url(id).await?;
        let range = |from: u64, to: u64| (reqwest::header::RANGE, format!("bytes={from}-{to}"));
        // Simplecast (AdsWizz) n'indique pas ses pubs, mais son API publique donne le fichier d'origine, sans elles.
        if let Some(ep) = simplecast_episode(&url) {
            let original = async {
                let api = format!("https://api.simplecast.com/episodes/{ep}");
                let v: Value = self.http().get(api).timeout(std::time::Duration::from_secs(8)).send().await.ok()?.error_for_status().ok()?.json().await.ok()?;
                let file = format!("https://cdn.simplecast.com/{}", v.get("audio_file_path_tc")?.as_str()?.strip_prefix("/prod/")?);
                // Fichier bien là (sinon l'épisode échouerait) : sinon, l'adresse de Deezer, pubs comprises.
                let (k, v) = range(0, 0);
                self.http().get(&file).header(k, v).timeout(std::time::Duration::from_secs(8)).send().await.ok()?.error_for_status().ok()?;
                Some(file)
            };
            return Ok((original.await.unwrap_or(url), Vec::new()));
        }
        if !url.contains(".megaphone.fm/") && !url.contains("audiomeans.fr/") {
            return Ok((url, Vec::new()));
        }
        let (k, v) = range(0, 0);
        let probe = self.http().get(&url).header(k, v).timeout(std::time::Duration::from_secs(8)).send().await;
        let Ok(r) = probe.and_then(|r| r.error_for_status()) else { return Ok((url, Vec::new())) };
        let fin = r.url().clone();
        if let Some(h) = r.headers().get("x-megaphone-payload-2").and_then(|v| v.to_str().ok()) {
            return Ok((fin.to_string(), megaphone_cuts(h)));
        }
        let q: std::collections::HashMap<_, _> = fin.query_pairs().collect();
        // `o3` : taille de l'étiquette ID3 sans ses 10 octets d'en-tête ; le son commence juste après.
        let (Some(ap), Some(audio)) = (q.get("ap"), q.get("o3").and_then(|o| o.parse::<u64>().ok()).map(|o| o + 10)) else {
            return Ok((fin.to_string(), Vec::new()));
        };
        let mut cuts = audiomeans_cuts(ap, audio);
        // Premier son gardé : après la pub du début s'il y en a une.
        let start = cuts.first().filter(|c| c.0 == audio).map_or(audio, |c| c.1);
        if !cuts.is_empty() {
            // Son en-tête Info ne donne pas la durée de l'épisode : celle du fichier avec ses pubs, ou, après une pub au début,
            // celle du premier morceau seulement (l'épisode s'arrêtait à la pub du milieu ; après 3 s de jingle chez RTL).
            // Retiré aussi.
            let (k, v) = range(start, start + 95);
            let head = match self.http().get(fin.clone()).header(k, v).timeout(std::time::Duration::from_secs(8)).send().await {
                Ok(r) => r.bytes().await.ok(),
                Err(_) => None,
            };
            if let Some(n) = head.as_deref().and_then(info_frame_end) {
                if start == audio {
                    cuts.insert(0, (audio, audio + n));
                } else {
                    cuts[0].1 += n;
                }
            }
        }
        Ok((fin.to_string(), cuts))
    }

    /// Podcasts suivis par le compte.
    pub async fn user_podcasts(&self) -> Result<Vec<Card>> {
        let uid = self.user_id().await?;
        let r: Value = self.gw("show.getFavorites", &json!({ "USER_ID": uid.to_string(), "NB": 500, "START": 0 })).await?;
        Ok(podcast_cards(&r))
    }

    /// Derniers épisodes des podcasts suivis : la rangée « Derniers épisodes » de la Bibliothèque du site Deezer, qui
    /// l'appelle sans paramètre (le compte vient de la session).
    pub async fn latest_episodes(&self) -> Result<Vec<TrackInfo>> {
        let r: Value = self.gw("user.getLatestEpisodes", &json!({})).await?;
        Ok(episodes(&r))
    }

    /// Suit (ou ne suit plus) un podcast.
    pub async fn set_podcast_favorite(&self, id: u64, on: bool) -> Result<()> {
        let method = if on { "show.addFavorite" } else { "show.deleteFavorite" };
        let _: Value = self.gw(method, &json!({ "SHOW_ID": id.to_string() })).await?;
        Ok(())
    }

    /// Positions des épisodes partagées par le compte Deezer (iPhone, PC, Mac, apps Deezer) : lit les siennes, envoie celles
    /// d'ici qui sont plus récentes. Renvoie ce qui change ici (position reçue, ou envoyée et datée par Deezer). `user` : le
    /// profil à qui sont ces positions (0 : compte simple) ; un autre est ouvert, rien n'est lu ni envoyé.
    pub async fn sync_episodes(&self, user: u64, local: &[EpisodeMark]) -> Result<Vec<EpisodeMark>> {
        let session = self.ensure_session().await?.user_id;
        self.owned_by(user, session)?;
        let r = self.pipe("EpisodeMarks", MARKS, json!({})).await?;
        let list = r.pointer("/me/rawPodcastEpisodeBookmarks").and_then(Value::as_array).ok_or(DeezerError::EmptyResults)?;
        // Profil changé pendant la lecture : c'est peut-être la liste de l'autre.
        self.owned_by(session, self.ensure_session().await?.user_id)?;
        let now = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs());
        let (mut out, there) = plan_marks(local, &account_marks(list), now);
        for (m, known) in there {
            if self.marks_refused.lock().is_ok_and(|s| s.contains(&(m.id, m.at))) {
                continue;
            }
            self.owned_by(session, self.ensure_session().await?.user_id)?;
            match self.send_mark(&m, known).await {
                Ok(at) => out.push(EpisodeMark { at: at.unwrap_or(m.at), sent: true, ..m }),
                // Refusée (épisode retiré de Deezer…) : pas redemandée à chaque pause, et les autres partent quand même.
                Err(DeezerError::Gateway(_)) => {
                    if let Ok(mut s) = self.marks_refused.lock() {
                        s.insert((m.id, m.at));
                    }
                }
                // Réseau coupé : ce qui est parti est gardé, le reste attend la prochaine fois.
                Err(_) => break,
            }
        }
        Ok(out)
    }

    /// Envoie une position ; rend l'heure notée par Deezer.
    async fn send_mark(&self, m: &EpisodeMark, known: bool) -> Result<Option<u64>> {
        let id = (m.id - EPISODE_BASE).to_string();
        let send = |name: &'static str, query: &'static str, vars: Value| async move {
            let r = self.pipe(name, query, vars).await?;
            if r.pointer("/out/status") != Some(&Value::Bool(true)) {
                return Err(DeezerError::Gateway("position refusée".into()));
            }
            Ok(r.pointer("/out/bookmark/bookmarkedAt").and_then(parse_added))
        };
        if m.ms == 0 {
            return send("EpisodeUnmark", UNMARK, json!({ "id": id })).await;
        }
        if m.ms < 0 {
            return send("EpisodePlayed", MARK_PLAYED, json!({ "id": id })).await;
        }
        // Deezer répond « ok » à une nouvelle position sans remplacer l'ancienne : elle est d'abord effacée.
        if known {
            send("EpisodeUnmark", UNMARK, json!({ "id": id })).await?;
        }
        let mark = || send("EpisodeMark", MARK, json!({ "id": id, "at": m.ms / 1000 }));
        match mark().await {
            // Coupure entre les deux : le compte n'a plus rien, et un autre appareil effacerait sa propre position. Un essai de plus.
            Err(e) if known && !matches!(e, DeezerError::Gateway(_)) => mark().await,
            r => r,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn episode_is_a_track_of_its_podcast() {
        let v = json!({ "EPISODE_ID": "976155002", "EPISODE_TITLE": "L'invité", "SHOW_ID": "48593", "SHOW_NAME": "Affaires sensibles",
            "DURATION": "1006", "SHOW_ART_MD5": "abc", "EPISODE_IMAGE_MD5": "", "SHOW_IS_DIRECT_STREAM": "1", "AVAILABLE": true,
            "EPISODE_PUBLISHED_TIMESTAMP": "2026-12-09 14:41:00" });
        let t = episode(&v).unwrap();
        assert!(is_episode(t.id) && !is_episode(976155002));
        assert_eq!((t.id - EPISODE_BASE, t.album_id, t.duration_s), (976155002, 48593, 1006));
        assert_eq!((t.album.as_str(), t.release_date.as_deref(), t.restricted), ("Affaires sensibles", Some("2026-12-09"), false));
        assert!(t.cover_url.unwrap().contains("/talk/abc/"));
        // Hébergé par Deezer (pas d'adresse directe) : grisé.
        let hosted = episode(&json!({ "EPISODE_ID": 1, "SHOW_IS_DIRECT_STREAM": "0" })).unwrap();
        assert!(hosted.restricted);
        // Le numéro décalé reste exact en JavaScript (2^53).
        assert!(EPISODE_BASE + 10_000_000_000 < 1 << 53);
    }

    #[test]
    fn podcast_cards_from_search_and_lists() {
        let v = json!({ "data": [ { "SHOW_ID": "48593", "SHOW_NAME": "Affaires sensibles", "LABEL_NAME": "France Inter", "SHOW_ART_MD5": "abc" }, { "SHOW_NAME": "sans numéro" } ] });
        let cards = podcast_cards(&v);
        assert_eq!(cards.len(), 1);
        assert_eq!((cards[0].kind, cards[0].id, cards[0].subtitle.as_str()), ("podcast", 48593, "France Inter"));
        assert_eq!(podcast_cards(&json!([ { "SHOW_ID": 7, "SHOW_NAME": "x" } ]))[0].subtitle, "Podcast");
    }

    #[test]
    fn ad_cuts() {
        // En-tête réel (COUCH by Lena Situations) : deux pubs au début, deux à la fin.
        let h = "#1269375#pre#1#307235##true#true,3d81#2200587#pre#2#1269376#8ddd#true#true,#53913003#post#1#52950863##true#true,#54875980#post#2#53913004##true#true@4d89#256000#307235";
        assert_eq!(megaphone_cuts(h), vec![(307235, 1269376), (1269376, 2200588), (52950863, 53913004), (53913004, 54875981)]);
        assert!(megaphone_cuts("n'importe quoi").is_empty());
        // Audiomeans réel (Transfert) : deux pubs collées au début, réunies ; puis une au milieu.
        assert_eq!(audiomeans_cuts("34761-516668,516669-1626350,9000000-9481071", 34770), vec![(34770, 1626354), (9000005, 9481075)]);
        assert!(audiomeans_cuts("", 10).is_empty());
        // Adresses réelles de Deezer : directe (L'After Foot), et derrière des adresses de comptage (Mel Robbins).
        assert_eq!(simplecast_episode("https://altice.simplecastaudio.com/f76a158a-7b31-4927-b4eb-1bfdd57c5700/episodes/bb9b09fe-be3c-4ebd-ac46-62f0b782042b/audio/128/default.mp3?aid=rss_feed"), Some("bb9b09fe-be3c-4ebd-ac46-62f0b782042b"));
        assert_eq!(simplecast_episode("https://mgln.ai/e/2/dts.podtrac.com/redirect.mp3/pdst.fm/e/pdrl.fm/123755/stitcher.simplecastaudio.com/b9de9f5f-6dab-4833-b4c2-05f1d28dd998/episodes/13c43d82-9fac-497b-acaf-0d1100e8a7a5/audio/128/default.mp3"), Some("13c43d82-9fac-497b-acaf-0d1100e8a7a5"));
        assert_eq!(simplecast_episode("https://traffic.megaphone.fm/BAD5872583683.mp3"), None);
        // Trame Info réelle d'Audiomeans (128 kbit/s, 44,1 kHz) : 417 octets ; une trame de son ordinaire : rien.
        let mut info = vec![0xFF, 0xFB, 0x90, 0x00];
        info.extend([0u8; 32]);
        info.extend(b"Info");
        assert_eq!(info_frame_len(&info), Some(417));
        // Après une pub au début (Konbini) : 4 octets restants, puis l'en-tête du premier morceau.
        assert_eq!(info_frame_end(&[&[0xAA; 4], &info[..]].concat()), Some(421));
        assert_eq!(info_frame_end(&[0xAA; 96]), None);
        assert_eq!(info_frame_len(&[0xFF, 0xFB, 0x90, 0x00, 0, 0, 0, 0]), None);
    }

    #[test]
    fn episode_file_format() {
        assert_eq!(episode_ext("https://a.fm/x/Épisode.MP3?key=1.2"), Some("mp3".into()));
        assert_eq!(episode_ext("https://a.fm/x.m4a#t"), Some("m4a".into()));
        // Pas d'extension : ni le nom de l'hébergeur, ni un bout de chemin (l'extension nomme le fichier enregistré).
        assert_eq!(episode_ext("https://a.fm/play/123"), None);
        assert_eq!(episode_ext("https://a.fm"), None);
        assert_eq!(episode_ext("https://a.fm/v1.2/ep"), None);
    }

    #[test]
    fn episodes_from_a_list() {
        let v = json!({ "data": [ { "EPISODE_ID": "5", "SHOW_ID": "48593" }, { "EPISODE_TITLE": "sans numéro" } ], "total": 2 });
        let list = episodes(&v);
        assert_eq!(list.len(), 1);
        assert_eq!((list[0].id, list[0].album_id), (EPISODE_BASE + 5, 48593));
        assert_eq!(episodes(&json!([ { "EPISODE_ID": 6 } ]))[0].id, EPISODE_BASE + 6);
    }

    #[test]
    fn the_latest_episode_position_wins() {
        let now = 2_000_000_000;
        let m = |id: i64, ms: i64, at: u64, sent: bool| EpisodeMark { id, ms, at, sent };
        let plan = |local: &[EpisodeMark], account: &[EpisodeMark]| plan_marks(local, account, now);
        // Rien de neuf : rien à faire.
        assert_eq!(plan(&[m(1, 60_400, now, true)], &[m(1, 60_000, now, true)]), (vec![], vec![]));
        // Écouté ailleurs depuis : reçu. Écouté ici depuis : envoyé (Deezer en a déjà une).
        let a = m(1, 90_000, now, true);
        assert_eq!(plan(&[m(1, 60_000, now - 9, false)], &[a]), (vec![a], vec![]));
        assert_eq!(plan(&[m(1, 60_000, now - 9, true)], &[a]), (vec![a], vec![]));
        let l = m(1, 120_000, now + 5, false);
        assert_eq!(plan(&[l], &[a]), (vec![], vec![(l, true)]));
        // Jamais envoyé, ou jamais vu ici.
        let first = m(2, -1, now, false);
        assert_eq!(plan(&[first], &[]), (vec![], vec![(first, false)]));
        assert_eq!(plan(&[], &[a, m(3, 0, now, true)]), (vec![a], vec![]));
        // Positions d'avant la synchronisation, sans date : la plus avancée.
        let old = m(1, 100_000, 0, false);
        assert_eq!(plan(&[old], &[a]), (vec![], vec![(old, true)]));
        assert_eq!(plan(&[m(1, 50_000, 0, false)], &[a]), (vec![a], vec![]));
        let heard = m(1, -1, 0, false);
        assert_eq!(plan(&[heard], &[a]), (vec![], vec![(heard, true)]));
        // Même position des deux côtés : seulement datée, la nôtre (au ms près) reste.
        assert_eq!(plan(&[m(1, 90_700, 0, false)], &[a]), (vec![m(1, 90_700, now, true)], vec![]));
        // « Non écouté » ici : effacé chez Deezer ; ailleurs : effacé ici.
        let none = m(1, 0, now + 1, false);
        assert_eq!(plan(&[none], &[a]), (vec![], vec![(none, true)]));
        assert_eq!(plan(&[none], &[]), (vec![m(1, 0, now + 1, true)], vec![]));
        assert_eq!(plan(&[m(4, 70_000, now, true)], &[]), (vec![m(4, 0, now, true)], vec![]));
        // Ancien, ou plus vieux que tout ce que Deezer a rendu : gardé.
        assert_eq!(plan(&[m(4, 70_000, now - 40 * 86_400, true)], &[]), (vec![], vec![]));
        assert_eq!(plan(&[a, m(4, 70_000, now - 9, true)], &[a]), (vec![], vec![]));
    }

    #[test]
    fn account_positions_are_in_seconds() {
        let v = json!([
            { "episodeId": "12", "position": 123, "isPlayed": false, "bookmarkedAt": "2026-01-02T03:04:05.000Z" },
            { "episodeId": "13", "position": 5, "isPlayed": true, "bookmarkedAt": "2026-01-02T03:04:05.000Z" },
            { "episodeId": "x", "position": 5, "isPlayed": false, "bookmarkedAt": "2026-01-02T03:04:05.000Z" },
            { "episodeId": "14", "position": 5, "isPlayed": false, "bookmarkedAt": null }
        ]);
        let m = account_marks(v.as_array().unwrap());
        assert_eq!(m.iter().map(|m| (m.id - EPISODE_BASE, m.ms, m.at)).collect::<Vec<_>>(), [(12, 123_000, 1_767_323_045), (13, -1, 1_767_323_045)]);
    }
}
