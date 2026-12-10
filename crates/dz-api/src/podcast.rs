//! Podcasts : recherche, page d'un podcast (ses épisodes), podcasts suivis, adresse du fichier d'un épisode.
//!
//! Un épisode voyage dans l'app comme un titre (`TrackInfo`) : son numéro Deezer décalé de `EPISODE_BASE` (il ne croise
//! jamais celui d'un titre), le podcast à la place de l'album (« Aller à l'album » ouvre le podcast). Son fichier est un
//! simple MP3 chez l'hébergeur du podcast (`EPISODE_DIRECT_STREAM_URL`), non chiffré. Les podcasts hébergés par Deezer
//! lui-même (sans adresse directe) ne sont pas encore lisibles : grisés (`restricted`).

use crate::catalog::{image, vs};
use crate::{Card, DeezerClient, DeezerError, Result, TrackInfo};
use serde::Serialize;
use serde_json::{json, Value};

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
        gain: None,
        disk: 0,
    })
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
        let body = json!({ "SHOW_ID": id.to_string(), "NB": nb, "START": start, "LANG": "fr", "USER_ID": uid.to_string() });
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
    fn episodes_from_a_list() {
        let v = json!({ "data": [ { "EPISODE_ID": "5", "SHOW_ID": "48593" }, { "EPISODE_TITLE": "sans numéro" } ], "total": 2 });
        let list = episodes(&v);
        assert_eq!(list.len(), 1);
        assert_eq!((list[0].id, list[0].album_id), (EPISODE_BASE + 5, 48593));
        assert_eq!(episodes(&json!([ { "EPISODE_ID": 6 } ]))[0].id, EPISODE_BASE + 6);
    }
}
