//! Réglages du Flow, comme la page « Personnaliser Flow » de l'app officielle : styles inclus ou proposés, et titres à ne
//! plus recommander. Tout est enregistré sur le compte Deezer, donc valable aussi dans l'app officielle.
use crate::{catalog::{image, vi, vs}, DeezerClient, DeezerError, Result};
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
        let data = self.pipe(name, query, json!({ "id": id.to_string() })).await?;
        if data.pointer("/result/status").and_then(Value::as_bool) == Some(true) { Ok(()) } else { Err(DeezerError::Gateway("Deezer a refusé la modification".into())) }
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
    fn only_an_output_is_a_success() {
        assert!(accepted(&json!({ "x": { "__typename": "ResetFlowConfigClustersOutput" } }), "x").is_ok());
        assert!(accepted(&json!({ "x": { "__typename": "ResetFlowConfigClustersError" } }), "x").is_err());
        assert!(accepted(&json!({ "x": null }), "x").is_err());
    }
}
