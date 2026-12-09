//! Rapport d'écoute, comme l'app officielle à la fin de chaque titre : l'écoute rejoint l'historique du compte (ou du
//! profil ouvert), les statistiques (My Deezer Month, récap de l'année), « Écoutés récemment » et ce que Flow apprend.

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::{DeezerClient, DeezerError, Result};

/// Origine d'une écoute, envoyée avec elle comme le fait le lecteur web de Deezer (`ctxt`) : type de la page ou de la
/// radio d'où le titre a été lancé, et son identifiant. Deezer en tire « Écouté récemment » (albums, playlists, Flow
/// joués). Avant, nos écoutes partaient sans : la liste ne montrait que ce qui avait été lancé ailleurs (app officielle),
/// parfois des semaines plus tôt.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ListenContext {
    pub t: String,
    pub id: String,
}

impl ListenContext {
    /// Lecture lancée depuis la page `kind` (`album`, `playlist`, `artist`), le Flow (`flow`, `id` = compte) ou le mix
    /// d'un titre (`trackmix`), avec les noms du lecteur web. Le reste (recherche, téléchargements, MP3) n'en a pas.
    pub fn from_page(kind: &str, id: i64) -> Option<Self> {
        let t = match kind {
            "album" => "album_page",
            "playlist" => "playlist_page",
            "artist" => "artist_top",
            "flow" => "dynamic_page_user_radio",
            "trackmix" => "track_mix_contextual",
            _ => return None,
        };
        (id > 0).then(|| Self { t: t.into(), id: id.to_string() })
    }

    /// L'inverse de `from_page` : page et identifiant, gardés par l'app avec sa dernière écoute pour que la file reprise au
    /// lancement garde son origine.
    pub fn page(&self) -> Option<(&'static str, i64)> {
        let kind = match self.t.as_str() {
            "album_page" => "album",
            "playlist_page" => "playlist",
            "artist_top" => "artist",
            "dynamic_page_user_radio" => "flow",
            "track_mix_contextual" => "trackmix",
            _ => return None,
        };
        self.id.parse().ok().map(|id| (kind, id))
    }
}

impl DeezerClient {
    /// Signale l'écoute du titre `track_id`, commencée à `started_at` (secondes Unix) et entendue `listened_s` secondes,
    /// dans le format reçu (`MP3_128`, `MP3_320`, `FLAC`), sur la session du compte ou profil `user` seulement (0 : celle
    /// qui est ouverte, voir `gw_as`), lancé depuis `context` (voir `ListenContext`).
    pub async fn log_listen(&self, track_id: i64, format: &str, started_at: u64, listened_s: u64, user: u64, context: Option<&ListenContext>) -> Result<()> {
        let body = json!({
            "params": {
                "__type__": "ListenData",
                "timestamp": started_at,
                "ts_listen": started_at,
                "type": 1,
                "lt": listened_s,
                "media": { "id": track_id.to_string(), "type": "song", "format": format },
                "stat": { "seek": 0, "pause": 0, "sync": 1 },
                "payload": {},
                "ctxt": context.map_or(json!({}), |c| json!({ "t": c.t, "id": c.id })),
            }
        });
        match self.gw_as::<Value>("log.listen", &body, user).await {
            // Deezer ne renvoie rien d'utile : seule une erreur compte. Reçue, l'écoute change « Écouté récemment » : l'accueil
            // gardé est oublié. Avant, il restait servi sans elle jusqu'à 5 min (voir `home_sections`).
            Ok(_) | Err(DeezerError::EmptyResults) => {
                self.forget_home();
                Ok(())
            }
            Err(e) => Err(e),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::ListenContext;

    #[test]
    fn page_gives_back_what_from_page_received() {
        for kind in ["album", "playlist", "artist", "flow", "trackmix"] {
            let context = ListenContext::from_page(kind, 42).unwrap();
            assert_eq!(context.page(), Some((kind, 42)));
        }
        assert!(ListenContext::from_page("search", 42).is_none());
    }
}
