//! Réglages du Flow, comme la page « Personnaliser Flow » de l'app officielle : styles inclus ou proposés, et titres à ne
//! plus recommander. Tout est enregistré sur le compte Deezer, donc valable aussi dans l'app officielle.
use crate::{catalog::{image, vi, vs}, cover::pipe_data, DeezerClient, DeezerError, Result};
use serde_json::{json, Value};

/// Le Flow principal (les autres sont les Flow à thème : « Chill »…).
const FLOW: &str = "default";
const STYLES: &str = "query FlowStyles($flow: String!, $others: Int!, $after: String) { flowConfig(flowConfigId: $flow) { included: clusterConfigurations(filter: CONSIDERED, first: 50) { ...Styles } others: clusterConfigurations(filter: NOT_CONSIDERED, first: $others, after: $after) { ...Styles } } } fragment Styles on FlowConfigClusterConnection { edges { node { isEnabled isEditedByUser cluster { id title artists(limit: 3) { name picture { md5 } } } } } pageInfo { hasNextPage endCursor } }";
const SET_STYLES: &str = "mutation SetFlowStyles($input: UpdateFlowConfigClustersInput!) { updateFlowConfigClusters(input: $input) { __typename } }";
const RESET_STYLES: &str = "mutation ResetFlowStyles($input: ResetFlowConfigClustersInput!) { resetFlowConfigClusters(input: $input) { __typename } }";
const BAN: &str = "mutation BanTrack($id: String!) { result: banTrackFromRecommendation(trackId: $id) { status } }";
const AI_FILTER: &str = "query AiFilter { me { settings { isFilterAIContentEnabled } } }";
const AI_FILTER_ON: &str = "mutation SetAiFilter { result: enableFilterAIContent { ... on EnableFilterAIContentOutput { settings { isFilterAIContentEnabled } } } }";
const AI_FILTER_OFF: &str = "mutation SetAiFilter { result: disableFilterAIContent { ... on DisableFilterAIContentOutput { settings { isFilterAIContentEnabled } } } }";
const UNBAN: &str = "mutation UnbanTrack($id: String!) { result: unbanTrackFromRecommendation(trackId: $id) { status } }";
const BAN_ARTIST: &str = "mutation BanArtist($id: String!) { result: banArtistFromRecommendation(artistId: $id) { status } }";
const UNBAN_ARTIST: &str = "mutation UnbanArtist($id: String!) { result: unbanArtistFromRecommendation(artistId: $id) { status } }";
/// Titres et artistes refusés, chacun avec sa page suivante.
const REFUSED: &str = "query Refused($withTracks: Boolean!, $withArtists: Boolean!, $tracksAfter: String, $artistsAfter: String) { me { bannedFromRecommendation { tracks(first: 50, after: $tracksAfter) @include(if: $withTracks) { edges { node { id title contributors(first: 3) { edges { node { ... on Artist { name } } } } album { cover { md5 } } } } pageInfo { hasNextPage endCursor } } artists(first: 50, after: $artistsAfter) @include(if: $withArtists) { edges { node { id name picture { md5 } } } pageInfo { hasNextPage endCursor } } } } }";

/// Un style du Flow (« Rap français ») et quelques-uns de ses artistes.
#[derive(Debug, Clone, PartialEq)]
pub struct FlowStyle {
    pub id: String,
    pub title: String,
    pub artists: Vec<String>,
    pub pictures: Vec<String>,
    pub enabled: bool,
    /// Choisi (activé ou coupé) par l'utilisateur, pas par Deezer.
    pub edited: bool,
}

#[derive(Debug, Clone, Default)]
pub struct FlowStyles {
    pub included: Vec<FlowStyle>,
    pub others: Vec<FlowStyle>,
    /// Deezer a d'autres styles à proposer que `others`.
    pub more: bool,
}

/// Un titre ou un artiste refusé (« Je n'aime pas »).
#[derive(Debug, Clone, PartialEq)]
pub struct Refused {
    pub id: i64,
    pub title: String,
    /// Artistes d'un titre ; vide pour un artiste.
    pub subtitle: String,
    pub picture: Option<String>,
}

#[derive(Debug, Clone, Default)]
pub struct RefusedList {
    pub tracks: Vec<Refused>,
    pub artists: Vec<Refused>,
}

fn styles(list: &Value) -> Vec<FlowStyle> {
    let on = |n: &Value, k: &str| n.get(k).and_then(Value::as_bool).unwrap_or(false);
    let edges = list.get("edges").and_then(Value::as_array).map_or(&[][..], Vec::as_slice);
    edges.iter().filter_map(|e| {
        let n = e.get("node")?;
        let c = n.get("cluster")?;
        let artists = c.get("artists").and_then(Value::as_array).map_or(&[][..], Vec::as_slice);
        let style = FlowStyle {
            id: vs(c, "id"),
            title: vs(c, "title"),
            artists: artists.iter().map(|a| vs(a, "name")).filter(|n| !n.is_empty()).collect(),
            pictures: artists.iter().filter_map(|a| image("artist", &vs(a.get("picture")?, "md5"), 250)).collect(),
            enabled: on(n, "isEnabled"),
            edited: on(n, "isEditedByUser"),
        };
        (!style.id.is_empty() && !style.title.is_empty()).then_some(style)
    }).collect()
}

/// Réponse « …Output » : accepté. « …Error » ou rien : refusé.
fn accepted(data: &Value, key: &str) -> Result<()> {
    if data.get(key).is_some_and(|r| vs(r, "__typename").ends_with("Output")) { Ok(()) } else { Err(DeezerError::Gateway("Deezer a refusé la modification".into())) }
}

/// Filtre de la musique faite par IA, lu dans les réglages du compte ; `None` : Deezer ne l'a pas dit.
fn ai_filter_of(owner: &Value) -> Option<bool> {
    owner.pointer("/settings/isFilterAIContentEnabled").and_then(Value::as_bool)
}

/// Styles d'un titre du Flow, avec les identifiants de `FlowStyle`.
fn genres(track: &Value) -> Option<Vec<String>> {
    let list = track.pointer("/__PAYLOAD__/genres")?.as_array()?;
    Some(list.iter().filter_map(Value::as_str).map(str::to_owned).collect())
}

/// Une page de titres ou d'artistes refusés. Sans nom (retiré de Deezer) : laissé de côté.
fn refused_page(list: &Value) -> Vec<Refused> {
    let edges = list.get("edges").and_then(Value::as_array).map_or(&[][..], Vec::as_slice);
    edges.iter().filter_map(|e| {
        let n = e.get("node")?;
        let names = n.pointer("/contributors/edges").and_then(Value::as_array).map_or(&[][..], Vec::as_slice);
        let artist = n.get("name").is_some();
        let found = Refused {
            id: vi(n, "id"),
            title: vs(n, if artist { "name" } else { "title" }),
            subtitle: names.iter().filter_map(|c| c.pointer("/node/name")?.as_str()).collect::<Vec<_>>().join(", "),
            picture: if artist { image("artist", &vs(n.get("picture")?, "md5"), 250) } else { n.pointer("/album/cover").and_then(|c| image("cover", &vs(c, "md5"), 250)) },
        };
        (found.id > 0 && !found.title.is_empty()).then_some(found)
    }).collect()
}

/// Repère de la page suivante, s'il y en a une.
fn next_page(list: &Value) -> Option<Value> {
    let info = list.get("pageInfo")?;
    (info["hasNextPage"].as_bool() == Some(true) && info["endCursor"].is_string()).then(|| info["endCursor"].clone())
}

impl DeezerClient {
    pub(crate) fn note_flow_genres(&self, items: &[Value]) {
        if let Ok(mut g) = self.flow_genres.lock() {
            g.extend(items.iter().filter_map(|t| Some((vi(t, "SNG_ID"), genres(t)?))));
        }
    }

    /// Styles (voir `FlowStyle::id`) d'un titre reçu du Flow ; vide si Deezer ne les a pas dits.
    pub fn flow_styles_of(&self, track: i64) -> Vec<String> {
        self.flow_genres.lock().ok().and_then(|g| g.get(&track).cloned()).unwrap_or_default()
    }

    /// Styles du Flow. `all` : tous ceux que Deezer propose (« Tout voir »), sinon les 5 premiers.
    pub async fn flow_styles(&self, all: bool) -> Result<FlowStyles> {
        let lang = self.lang();
        let mut found = FlowStyles::default();
        let mut after = Value::Null;
        for page in 0..5 {
            let vars = json!({ "flow": FLOW, "others": if all { 100 } else { 5 }, "after": after });
            let data = self.pipe_in("FlowStyles", STYLES, vars, Some(&lang)).await?;
            let config = data.get("flowConfig").filter(|c| !c.is_null()).ok_or(DeezerError::EmptyResults)?;
            if page == 0 {
                found.included = styles(&config["included"]);
            }
            found.others.extend(styles(&config["others"]));
            let info = &config["others"]["pageInfo"];
            after = info["endCursor"].clone();
            found.more = info["hasNextPage"].as_bool().unwrap_or(false) && after.is_string();
            if !all || !found.more {
                break;
            }
        }
        Ok(found)
    }

    /// Enregistre les styles du Flow : (identifiant, activé, choisi par l'utilisateur).
    pub async fn set_flow_styles(&self, list: Vec<(String, bool, bool)>) -> Result<()> {
        let clusters: Vec<Value> = list.into_iter().map(|(id, on, edited)| json!({ "clusterId": id, "isEnabled": on, "isEditedByUser": edited })).collect();
        let data = self.pipe("SetFlowStyles", SET_STYLES, json!({ "input": { "flowConfigId": FLOW, "clusters": clusters } })).await?;
        accepted(&data, "updateFlowConfigClusters")
    }

    /// Remet les styles choisis par Deezer.
    pub async fn reset_flow_styles(&self) -> Result<()> {
        let data = self.pipe("ResetFlowStyles", RESET_STYLES, json!({ "input": { "flowConfigId": FLOW } })).await?;
        accepted(&data, "resetFlowConfigClusters")
    }

    /// Filtre de Deezer contre la musique faite par IA : allumé sur ce compte ou profil ?
    pub async fn ai_filter(&self) -> Result<bool> {
        let data = self.pipe("AiFilter", AI_FILTER, json!({})).await?;
        ai_filter_of(&data["me"]).ok_or(DeezerError::EmptyResults)
    }

    /// Allume ou coupe ce filtre ; rend l'état donné par Deezer.
    pub async fn set_ai_filter(&self, on: bool) -> Result<bool> {
        let data = self.pipe("SetAiFilter", if on { AI_FILTER_ON } else { AI_FILTER_OFF }, json!({})).await?;
        ai_filter_of(&data["result"]).ok_or_else(|| DeezerError::Gateway("Deezer a refusé la modification".into()))
    }

    /// « Je n'aime pas » : Deezer ne recommande plus ce titre (`banned`), ou de nouveau.
    pub async fn ban_track(&self, id: i64, banned: bool) -> Result<()> {
        let (name, query) = if banned { ("BanTrack", BAN) } else { ("UnbanTrack", UNBAN) };
        self.ban(name, query, id).await
    }

    async fn ban(&self, name: &str, query: &str, id: i64) -> Result<()> {
        let data = self.pipe(name, query, json!({ "id": id.to_string() })).await?;
        if data.pointer("/result/status").and_then(Value::as_bool) == Some(true) { Ok(()) } else { Err(DeezerError::Gateway("Deezer a refusé la modification".into())) }
    }

    /// Pareil pour tous les titres d'un artiste.
    pub async fn ban_artist(&self, id: i64, banned: bool) -> Result<()> {
        let (name, query) = if banned { ("BanArtist", BAN_ARTIST) } else { ("UnbanArtist", UNBAN_ARTIST) };
        self.ban(name, query, id).await
    }

    /// Tous les titres et artistes refusés, ici ou dans l'app officielle (au plus 2000 de chaque).
    pub async fn refused(&self) -> Result<RefusedList> {
        let mut out = RefusedList::default();
        // Repère de la page à demander ; `None` : liste finie.
        let (mut tracks, mut artists) = (Some(Value::Null), Some(Value::Null));
        for _ in 0..40 {
            if tracks.is_none() && artists.is_none() {
                break;
            }
            let vars = json!({ "withTracks": tracks.is_some(), "withArtists": artists.is_some(), "tracksAfter": tracks, "artistsAfter": artists });
            let reply = self.pipe_reply("Refused", REFUSED, vars, None).await?;
            // Un titre dont l'album n'existe plus ajoute une erreur à une réponse complète : la liste est quand même lue.
            let list = |key: &str| reply.pointer(&format!("/data/me/bannedFromRecommendation/{key}")).filter(|l| !l.is_null());
            if (tracks.is_some() && list("tracks").is_none()) || (artists.is_some() && list("artists").is_none()) {
                pipe_data(&reply)?;
            }
            tracks = tracks.and(list("tracks")).and_then(|l| { out.tracks.extend(refused_page(l)); next_page(l) });
            artists = artists.and(list("artists")).and_then(|l| { out.artists.extend(refused_page(l)); next_page(l) });
        }
        Ok(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn styles_are_read_and_broken_ones_skipped() {
        let list = json!({ "edges": [
            { "node": { "isEnabled": true, "isEditedByUser": false, "cluster": { "id": "7", "title": "Style A", "artists": [
                { "name": "Un", "picture": { "md5": "abc" } }, { "name": "Deux", "picture": null }, null
            ] } } },
            { "node": null },
            { "node": { "isEnabled": false, "isEditedByUser": true, "cluster": { "id": "8", "title": "", "artists": [] } } }
        ] });
        let s = styles(&list);
        assert_eq!(s.len(), 1);
        assert!(s[0].enabled && !s[0].edited && s[0].artists == ["Un", "Deux"] && s[0].pictures.len() == 1);
        assert!(styles(&Value::Null).is_empty());
    }

    #[test]
    fn a_flow_track_tells_its_styles() {
        assert_eq!(genres(&json!({ "__PAYLOAD__": { "genres": ["a", "b"] } })), Some(vec!["a".into(), "b".into()]));
        assert_eq!(genres(&json!({})), None);
    }

    #[test]
    fn the_ai_filter_is_never_guessed() {
        assert_eq!(ai_filter_of(&json!({ "settings": { "isFilterAIContentEnabled": true } })), Some(true));
        assert_eq!(ai_filter_of(&json!({ "settings": { "isFilterAIContentEnabled": false } })), Some(false));
        // Refus de Deezer (réponse « …Error », sans réglages) ou valeur absente.
        for v in [json!({}), json!(null), json!({ "settings": { "isFilterAIContentEnabled": null } })] {
            assert_eq!(ai_filter_of(&v), None);
        }
    }

    #[test]
    fn refused_tracks_and_artists_are_read() {
        let tracks = json!({ "edges": [
            { "node": { "id": "11", "title": "Titre A", "contributors": { "edges": [{ "node": { "name": "Un" } }, { "node": {} }, { "node": { "name": "Deux" } }] }, "album": { "cover": { "md5": "abc" } } } },
            { "node": { "id": "12", "title": "Sans album", "contributors": { "edges": [] }, "album": null } },
            { "node": { "id": "13", "title": "" } },
            { "node": null }
        ], "pageInfo": { "hasNextPage": true, "endCursor": "p2" } });
        let t = refused_page(&tracks);
        assert_eq!(t.iter().map(|x| x.id).collect::<Vec<_>>(), [11, 12]);
        assert!(t[0].subtitle == "Un, Deux" && t[0].picture.is_some() && t[1].picture.is_none());
        assert_eq!(next_page(&tracks), Some(json!("p2")));

        let artists = json!({ "edges": [{ "node": { "id": "7", "name": "Trois", "picture": { "md5": "def" } } }], "pageInfo": { "hasNextPage": false, "endCursor": "fin" } });
        let a = refused_page(&artists);
        assert!(a.len() == 1 && a[0].id == 7 && a[0].title == "Trois" && a[0].picture.as_deref().is_some_and(|p| p.contains("/artist/def/")));
        assert_eq!(next_page(&artists), None);
        assert!(refused_page(&Value::Null).is_empty() && next_page(&Value::Null).is_none());
    }

    #[test]
    fn only_an_output_is_a_success() {
        assert!(accepted(&json!({ "x": { "__typename": "ResetFlowConfigClustersOutput" } }), "x").is_ok());
        assert!(accepted(&json!({ "x": { "__typename": "ResetFlowConfigClustersError" } }), "x").is_err());
        assert!(accepted(&json!({ "x": null }), "x").is_err());
    }
}
