//! « Mon mois » : le récap mensuel de Deezer (My Deezer Month) — temps d'écoute, artistes, titres et genres les plus
//! écoutés. Ce sont les statistiques officielles du compte (ou du profil ouvert), lues comme le fait l'app Deezer.

use serde::Serialize;
use serde_json::{json, Value};

use crate::{cover::pipe_data, DeezerClient, Result};

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct StatArtist {
    pub id: u64,
    pub name: String,
    pub picture_url: Option<String>,
    pub minutes: u32,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct StatTrack {
    pub id: i64,
    pub title: String,
    pub artist: String,
    pub album_id: u64,
    pub cover_url: Option<String>,
    pub streams: u32,
    pub minutes: u32,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct StatGenre {
    pub name: String,
    pub minutes: u32,
}

/// Artiste écouté pour la première fois ce mois-là.
#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct StatNewArtist {
    pub id: u64,
    pub name: String,
    pub picture_url: Option<String>,
    pub minutes: u32,
    /// Jour de la découverte, « 2026-10-01 ».
    pub date: String,
}

/// Place parmi les fans de l'artiste le plus écouté du mois.
#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct StatFan {
    pub id: u64,
    pub name: String,
    pub picture_url: Option<String>,
    pub rank: u32,
    pub fans: u32,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct MonthStats {
    pub year: u32,
    /// 1 à 12.
    pub month: u32,
    pub minutes: u32,
    /// Moyenne des utilisateurs de Deezer, pour comparer.
    pub average_minutes: u32,
    pub previous_minutes: Option<u32>,
    pub streams: u32,
    pub tracks: u32,
    pub artists: u32,
    pub discovered: u32,
    pub top_artists: Vec<StatArtist>,
    pub top_tracks: Vec<StatTrack>,
    pub top_genres: Vec<StatGenre>,
    /// Souvent vide : Deezer n'en annonce pas tous les mois.
    pub new_artists: Vec<StatNewArtist>,
    /// Absent des premiers récaps (avant l'été 2025).
    pub fan: Option<StatFan>,
    /// Moment où tu écoutes le plus (« morning », « afternoon », « evening », « night »).
    pub period: Option<String>,
    /// Mois disponibles (année, mois), du plus récent au plus ancien : pour passer de l'un à l'autre.
    pub months: Vec<(u32, u32)>,
}

const MONTH_STATS: &str = "fragment S on PrivateUserMonthlyUsageStatistics { year month nbStreams listenedMinutes globalAverageListenedMinutes listenedMinutesPreviousMonth nbStreamedArtists nbStreamedTracks nbDiscoveredTracks \
mostStreamedArtists(first: 10) { listenedMinutes artist { id name picture { urls(pictureRequest: {width: 264, height: 264}) } } } \
mostStreamedTracks(first: 10) { nbStreams listenedMinutes track { id title album { id cover { urls(pictureRequest: {width: 264, height: 264}) } } contributors(first: 1) { edges { node { ... on Artist { name } } } } } } \
discoveredArtists(first: 10) { listenedMinutes discoveryDate artist { id name picture { urls(pictureRequest: {width: 264, height: 264}) } } } \
fandom { rankInFanbase totalFans artist { id name picture { urls(pictureRequest: {width: 264, height: 264}) } } } \
mostStreamedGenres(first: 3) { genre listenedMinutes } mostStreamedPeriods(first: 1) { period listenedMinutes } } \
query MonthStats($m: Int!, $y: Int!, $last: Boolean!) { me { usageStats { monthsPreviews(first: 24) { month year isMonthAvailable } \
lastMonth @include(if: $last) { ...S } month(month: $m, year: $y) @skip(if: $last) { ...S } } } }";

/// Mois dont le récap est prêt, sans le récap lui-même : quelques octets, pour annoncer le nouveau (voir `latest_month_recap`).
const MONTHS_READY: &str = "query MonthsReady { me { usageStats { monthsPreviews(first: 24) { month year isMonthAvailable } } } }";

/// « Mon année » : un chiffre du récap annuel, avec les mots de Deezer (« Tu as streamé pendant » / « 43 521 minutes »).
#[derive(Debug, Clone, Serialize, PartialEq, Default)]
pub struct YearFigure {
    pub label: String,
    pub value: String,
    pub note: Option<String>,
}

/// Une ligne du récap annuel : un titre, un artiste, un album ou un moment de l'année (« Ton titre n°1 »…).
#[derive(Debug, Clone, Serialize, PartialEq, Default)]
pub struct YearItem {
    /// Petit texte au-dessus (« Ton premier titre de l'année ») ; vide pour les listes.
    pub label: String,
    pub title: String,
    pub subtitle: String,
    /// Écoutes, durée, date… déjà écrites par Deezer.
    pub detail: String,
    pub picture_url: Option<String>,
}

/// Artiste n°1 de l'année : son temps d'écoute (en sous-titre), son album et son titre les plus écoutés.
#[derive(Debug, Clone, Serialize, PartialEq, Default)]
pub struct YearTopArtist {
    pub artist: YearItem,
    pub album: Option<YearItem>,
    pub track: Option<YearItem>,
}

/// Récap annuel officiel de Deezer (My Deezer Year) de l'année en cours. Deezer le donne sous forme de « cartes » déjà
/// rédigées, dans la langue demandée : elles sont rangées ici par sorte. Les années précédentes ne sont plus servies.
#[derive(Debug, Clone, Serialize, PartialEq, Default)]
pub struct YearStats {
    pub year: u32,
    /// Minutes d'écoute de l'année (0 : inconnues), pour les afficher aussi en heures.
    pub minutes: u32,
    /// « C'est 1 860 de plus que l'année dernière ».
    pub minutes_note: Option<String>,
    /// Classement parmi les auditeurs : « Top 4% des streamers sur Deezer ».
    pub rank: Option<String>,
    /// Titres et artistes (avec les nouveaux). Minutes et classement sont à part (voir plus haut).
    pub figures: Vec<YearFigure>,
    /// Moment de la journée, mois et jour de la semaine où tu écoutes le plus.
    pub habits: Vec<YearFigure>,
    /// En-tête du calendrier : « Cette année, tu as streamé pendant » / « 322 jours » / « Pic d'écoute : 10 avril ».
    pub calendar: Option<YearFigure>,
    /// Chaque jour depuis le 1er janvier : 0 sans écoute, 1 avec, 2 jour record, 3 pas encore compté par Deezer.
    pub days: Vec<u8>,
    /// Noms courts des mois du calendrier, écrits par Deezer (« janv. », « févr. »…).
    pub month_names: Vec<String>,
    /// Artiste n°1, avec son album et son titre les plus écoutés.
    pub top_artist: Option<YearTopArtist>,
    pub top_artists: Vec<YearItem>,
    pub top_tracks: Vec<YearItem>,
    pub top_albums: Vec<YearItem>,
    /// Premier titre de l'année, titre n°1, titre en boucle, coup de cœur, superfan…
    pub moments: Vec<YearItem>,
    /// « Tu as écouté 21 genres ».
    pub genres_title: Option<String>,
    pub genres: Vec<String>,
    pub top_genre: Option<String>,
}

/// Le récap de l'année en cours (Deezer donne toujours celui-là pour « mdy »).
const YEAR_STATS: &str = "query YearStats { me { personalStats(campaignTitle: \"mdy\") { cards { id meta { type value } } } } }";

/// Moments de l'année, dans l'ordre affiché.
const MOMENTS: [&str; 11] = [
    "first-track-of-year", "top-track", "looped-track", "artist-crush", "superfan-artist", "trendsetter-track",
    "trendsetter-artist", "niche-track", "niche-artist", "new-entry-artist", "ghosted-artist",
];

/// Une écoute de l'historique officiel de Deezer (celles qui comptent dans les statistiques).
#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct RecentListen {
    pub track_id: i64,
    pub title: String,
    pub artist: String,
    pub cover_url: Option<String>,
    /// Début de l'écoute (secondes Unix).
    pub listened_at: u64,
}

impl DeezerClient {
    /// Les `n` dernières écoutes de l'historique officiel du compte ou du profil ouvert, de la plus récente à la plus
    /// ancienne : pour vérifier que les écoutes sont bien comptées par Deezer.
    pub async fn recent_listens(&self, n: u32) -> Result<Vec<RecentListen>> {
        let me = self.ensure_session().await?.user_id;
        let v: Value = self
            .gw("deezer.pageProfile", &json!({ "user_id": me.to_string(), "tab": "history", "nb": n }))
            .await?;
        Ok(parse_history(&v))
    }

    /// Récap d'un mois (`Some((année, mois))`), ou du dernier disponible. `None` : pas encore de récap (il faut au
    /// moins un quart d'heure d'écoute dans le mois).
    pub async fn month_stats(&self, which: Option<(u32, u32)>) -> Result<Option<MonthStats>> {
        let (y, m) = which.unwrap_or((0, 0));
        let r = self.pipe_reply("MonthStats", MONTH_STATS, json!({ "m": m, "y": y, "last": which.is_none() }), None).await?;
        // Une seule stat refusée par Deezer (découvertes, fans…) : le reste du mois est là, il est affiché.
        if let Some(s) = r.get("data").and_then(parse_month_stats) {
            return Ok(Some(s));
        }
        Ok(parse_month_stats(&pipe_data(&r)?))
    }

    /// Dernier mois dont le récap est prêt (année, mois). `None` : aucun.
    pub async fn latest_month_recap(&self) -> Result<Option<(u32, u32)>> {
        let data = self.pipe("MonthsReady", MONTHS_READY, json!({})).await?;
        Ok(latest_ready(&data))
    }

    /// Récap de l'année en cours, rédigé dans la langue `lang` (« fr », « en », « es »). `None` : pas de récap (Deezer
    /// ne le publie qu'en fin d'année).
    pub async fn year_stats(&self, lang: &str) -> Result<Option<YearStats>> {
        let data = self.pipe_in("YearStats", YEAR_STATS, json!({}), Some(lang)).await?;
        Ok(parse_year_stats(&data))
    }
}

fn parse_year_stats(data: &Value) -> Option<YearStats> {
    let cards = data.pointer("/me/personalStats/cards")?.as_array()?;
    // Valeurs d'une carte pour une sorte (« title », « covers »…), et la carte par son nom si Deezer la donne.
    let meta = |card: &Value, kind: &str| -> Vec<String> {
        card.get("meta")
            .and_then(Value::as_array)
            .and_then(|m| m.iter().find(|e| e.get("type").and_then(Value::as_str) == Some(kind)))
            .and_then(|e| e.get("value"))
            .and_then(Value::as_array)
            .map(|v| v.iter().filter_map(|x| x.as_str().map(|s| s.trim().to_owned())).collect())
            .unwrap_or_default()
    };
    let card = |id: &str| {
        cards.iter().find(|c| c.get("id").and_then(Value::as_str) == Some(id) && meta(c, "available").first().map(String::as_str) != Some("false"))
    };
    let joined = |c: &Value, kind: &str| meta(c, kind).join(" ");
    let first = |c: &Value, kind: &str| meta(c, kind).into_iter().next().unwrap_or_default();
    let picture = |c: &Value| {
        ["cover", "artistCover", "trackCover", "covers"].iter().find_map(|k| meta(c, k).into_iter().next()).filter(|u| !u.is_empty())
    };
    // Titre en deux morceaux (« Tu as streamé pendant » / « 43 521 minutes ») : le premier sert d'intitulé.
    let figure = |id: &str| {
        let c = card(id)?;
        let title = meta(c, "title");
        let (label, value) = match title.as_slice() {
            [] => return None,
            [one] => (first(c, "surtitle"), one.clone()),
            [head @ .., last] => (head.join(" "), last.clone()),
        };
        let note = Some(first(c, "caption")).filter(|n| !n.is_empty());
        Some(YearFigure { label, value, note })
    };
    // Listes de 5 ou 10 (noms, artistes, écoutes ou durée, pochettes) : une ligne par place.
    let list = |c: &Value, names: &str, others: &str, detail: &str| -> Vec<YearItem> {
        let (names, others, detail, covers) = (meta(c, names), meta(c, others), meta(c, detail), meta(c, "covers"));
        names
            .into_iter()
            .enumerate()
            .map(|(i, title)| YearItem {
                label: String::new(),
                title,
                subtitle: others.get(i).cloned().unwrap_or_default(),
                detail: detail.get(i).cloned().unwrap_or_default(),
                picture_url: covers.get(i).cloned(),
            })
            .collect()
    };

    let year = card("minutes-streamed").map(|c| first(c, "currentYear")).and_then(|y| y.parse().ok()).unwrap_or_else(|| {
        // Sinon l'année écrite dans le titre de la première carte (« MY DEEZER YEAR 2026 »).
        cards.first().map(|c| first(c, "title")).and_then(|t| t.split_whitespace().find_map(|w| w.parse().ok())).unwrap_or(0)
    });
    // Jours d'écoute : en tête du calendrier, pas dans les chiffres (avant les deux à la fois).
    // Minutes : le nombre du récap final (« 43521 »), sinon les chiffres du titre (« 43 521 minutes »).
    let digits = |t: &str| t.chars().filter(char::is_ascii_digit).collect::<String>().parse::<u32>().ok();
    let minutes = card("final-recap")
        .and_then(|c| meta(c, "minuteListened").last().and_then(|v| digits(v)))
        .or_else(|| card("minutes-streamed").and_then(|c| meta(c, "title").last().and_then(|v| digits(v))))
        .unwrap_or(0);
    let minutes_note = figure("minutes-streamed").and_then(|f| f.note);
    let rank = figure("top-listeners").map(|f| f.value);
    let figures = ["total-tracks"].iter().filter_map(|id| figure(id)).collect();
    let mut s = YearStats { year, minutes, minutes_note, rank, figures, ..Default::default() };
    // Nouveaux artistes sous le nombre d'artistes (« Dont » / « 34 découvertes » : seuls, ils ne disaient rien).
    let found = figure("new-artists").map(|f| format!("{} {}", f.label, f.value).trim().to_owned());
    match figure("total-artists") {
        Some(mut artists) => {
            artists.note = artists.note.or(found);
            s.figures.push(artists);
        }
        None => s.figures.extend(figure("new-artists")),
    }
    if let Some(c) = card("routine-recap") {
        s.habits = ["time", "month", "day"]
            .iter()
            .filter_map(|k| {
                let v = meta(c, k);
                let label = v.first()?.trim_end_matches([':', ' ', '\u{a0}']).to_owned();
                Some(YearFigure { label, value: v.get(1)?.clone(), note: None })
            })
            .collect();
    }
    if let Some(c) = card("routine-calendar") {
        s.calendar = figure("routine-calendar");
        // Code inconnu (format changé chez Deezer) : compté comme « pas encore compté », jamais comme une écoute.
        s.days = meta(c, "daysPlayed").iter().map(|d| d.parse::<u8>().ok().filter(|&d| d <= 3).unwrap_or(3)).collect();
        s.month_names = meta(c, "monthNames");
    }
    if let Some(c) = card("top-artist") {
        // « Top album : » / « M.I.L.S 4 » : l'intitulé sans ses deux-points, le nom, la pochette.
        let part = |kind: &str, cover: &str| {
            let v = meta(c, kind);
            let title = v.get(1)?.clone();
            let label = v.first().map(|l| l.trim_end_matches([':', ' ', '\u{a0}']).to_owned()).unwrap_or_default();
            Some(YearItem { label, title, picture_url: meta(c, cover).into_iter().next(), ..Default::default() })
        };
        let name = joined(c, "title");
        if !name.is_empty() {
            s.top_artist = Some(YearTopArtist {
                artist: YearItem {
                    label: first(c, "surtitle"),
                    title: name,
                    subtitle: joined(c, "listeningTime"),
                    detail: String::new(),
                    picture_url: meta(c, "artistCover").into_iter().next(),
                },
                album: part("topAlbum", "albumCover"),
                track: part("topTrack", "trackCover"),
            });
        }
    }
    if let Some(c) = card("artist-top10") {
        s.top_artists = list(c, "artistsNames", "", "timePlayed");
    }
    for id in ["top5-tracks", "top10-tracks"] {
        if let Some(c) = card(id) {
            s.top_tracks.extend(list(c, "trackNames", "artistNames", "nbPlays"));
        }
    }
    if let Some(c) = card("top-albums") {
        s.top_albums = list(c, "albumNames", "artistNames", "timePlayed");
    }
    s.moments = MOMENTS
        .iter()
        .filter_map(|&id| {
            let c = card(id)?;
            let (label, title, subtitle, detail) = match id {
                // Le nom est en sous-titre, la durée en titre.
                "artist-crush" => (first(c, "surtitle"), first(c, "subtitle"), joined(c, "title"), first(c, "caption")),
                "superfan-artist" => (
                    first(c, "surtitle"),
                    joined(c, "title"),
                    joined(c, "listeningTime"),
                    [joined(c, "topPercent"), joined(c, "fanRanking")].into_iter().filter(|t| !t.is_empty()).collect::<Vec<_>>().join(" · "),
                ),
                "trendsetter-track" | "niche-track" => (first(c, "surtitle"), first(c, "trackName"), first(c, "artistName"), joined(c, "title")),
                "trendsetter-artist" => (first(c, "surtitle"), first(c, "subtitle"), String::new(), joined(c, "title")),
                "niche-artist" => (first(c, "surtitle"), joined(c, "title"), String::new(), first(c, "subtitle")),
                // Entrée et sortie du top 10 : une seule phrase.
                "new-entry-artist" | "ghosted-artist" => (String::new(), joined(c, "title"), String::new(), String::new()),
                _ => (first(c, "surtitle"), joined(c, "title"), first(c, "subtitle"), first(c, "caption")),
            };
            (!title.is_empty()).then(|| YearItem { label, title, subtitle, detail, picture_url: picture(c) })
        })
        .collect();
    if let Some(c) = card("total-genres") {
        s.genres_title = Some(joined(c, "title")).filter(|t| !t.is_empty());
        s.genres = meta(c, "genres").into_iter().filter(|g| !g.is_empty()).collect();
    }
    s.top_genre = card("top-genre").map(|c| joined(c, "title")).filter(|t| !t.is_empty());
    // Aucune carte de chiffres ni de liste : pas de récap cette année (ou pas encore).
    (!s.figures.is_empty() || !s.top_tracks.is_empty() || !s.top_artists.is_empty()).then_some(s)
}

/// Le plus récent des mois prêts : Deezer ne garantit pas l'ordre de sa liste.
fn latest_ready(data: &Value) -> Option<(u32, u32)> {
    let n = |v: &Value, k: &str| v.get(k).and_then(Value::as_u64).unwrap_or(0) as u32;
    data.pointer("/me/usageStats/monthsPreviews")?
        .as_array()?
        .iter()
        .filter(|p| p.get("isMonthAvailable").and_then(Value::as_bool) == Some(true))
        .map(|p| (n(p, "year"), n(p, "month")))
        .filter(|&(y, m)| y > 0 && (1..=12).contains(&m))
        .max()
}

fn parse_month_stats(data: &Value) -> Option<MonthStats> {
    let usage = data.pointer("/me/usageStats")?;
    let s = usage.get("lastMonth").filter(|v| !v.is_null()).or_else(|| usage.get("month")).filter(|v| !v.is_null())?;
    let n = |v: &Value, k: &str| v.get(k).and_then(Value::as_u64).unwrap_or(0) as u32;
    let id = |v: &Value| v.get("id").and_then(|i| i.as_str().and_then(|s| s.parse().ok()).or_else(|| i.as_u64()));
    let url = |v: Option<&Value>| v.and_then(|p| p.pointer("/urls/0")).and_then(Value::as_str).map(str::to_owned);
    let list = |k: &str| s.get(k).and_then(Value::as_array).cloned().unwrap_or_default();

    let top_artists = list("mostStreamedArtists")
        .iter()
        .filter_map(|e| {
            let a = e.get("artist")?;
            Some(StatArtist {
                id: id(a)?,
                name: a.get("name")?.as_str()?.to_owned(),
                picture_url: url(a.get("picture")),
                minutes: n(e, "listenedMinutes"),
            })
        })
        .collect();
    let new_artists = list("discoveredArtists")
        .iter()
        .filter_map(|e| {
            let a = e.get("artist")?;
            Some(StatNewArtist {
                id: id(a)?,
                name: a.get("name")?.as_str()?.to_owned(),
                picture_url: url(a.get("picture")),
                minutes: n(e, "listenedMinutes"),
                date: e.get("discoveryDate")?.as_str()?.get(..10)?.to_owned(),
            })
        })
        .collect();
    let fan = list("fandom").iter().find_map(|e| {
        let a = e.get("artist")?;
        let (rank, fans) = (n(e, "rankInFanbase"), n(e, "totalFans"));
        (rank > 0 && fans >= rank).then_some(())?;
        Some(StatFan { id: id(a)?, name: a.get("name")?.as_str()?.to_owned(), picture_url: url(a.get("picture")), rank, fans })
    });
    let top_tracks = list("mostStreamedTracks")
        .iter()
        .filter_map(|e| {
            let t = e.get("track")?;
            Some(StatTrack {
                id: id(t)? as i64,
                title: t.get("title")?.as_str()?.to_owned(),
                artist: t.pointer("/contributors/edges/0/node/name").and_then(Value::as_str).unwrap_or_default().to_owned(),
                album_id: t.get("album").and_then(id).unwrap_or(0),
                cover_url: url(t.pointer("/album/cover")),
                streams: n(e, "nbStreams"),
                minutes: n(e, "listenedMinutes"),
            })
        })
        .collect();
    let top_genres = list("mostStreamedGenres")
        .iter()
        .filter_map(|e| Some(StatGenre { name: e.get("genre")?.as_str()?.to_owned(), minutes: n(e, "listenedMinutes") }))
        .collect();
    let months = usage
        .get("monthsPreviews")
        .and_then(Value::as_array)
        .map(|a| {
            a.iter()
                .filter(|p| p.get("isMonthAvailable").and_then(Value::as_bool) == Some(true))
                .map(|p| (n(p, "year"), n(p, "month")))
                .filter(|&(y, m)| y > 0 && (1..=12).contains(&m))
                .collect()
        })
        .unwrap_or_default();
    Some(MonthStats {
        year: n(s, "year"),
        month: n(s, "month"),
        minutes: n(s, "listenedMinutes"),
        average_minutes: n(s, "globalAverageListenedMinutes"),
        previous_minutes: s.get("listenedMinutesPreviousMonth").and_then(Value::as_u64).map(|v| v as u32),
        streams: n(s, "nbStreams"),
        tracks: n(s, "nbStreamedTracks"),
        artists: n(s, "nbStreamedArtists"),
        discovered: n(s, "nbDiscoveredTracks"),
        top_artists,
        top_tracks,
        top_genres,
        new_artists,
        fan,
        period: s.pointer("/mostStreamedPeriods/0/period").and_then(Value::as_str).map(str::to_owned),
        months,
    })
}

fn parse_history(v: &Value) -> Vec<RecentListen> {
    let text = |x: &Value, k: &str| x.get(k).and_then(Value::as_str).unwrap_or_default().to_owned();
    v.pointer("/TAB/history/data")
        .and_then(Value::as_array)
        .map(|list| {
            list.iter()
                .filter_map(|x| {
                    let id = x.get("SNG_ID").and_then(|i| i.as_str().and_then(|s| s.parse().ok()).or_else(|| i.as_i64()))?;
                    let pic = text(x, "ALB_PICTURE");
                    Some(RecentListen {
                        track_id: id,
                        title: text(x, "SNG_TITLE"),
                        artist: text(x, "ART_NAME"),
                        cover_url: (!pic.is_empty()).then(|| format!("https://cdn-images.dzcdn.net/images/cover/{pic}/120x120-000000-80-0-0.jpg")),
                        listened_at: x.get("TS").and_then(|t| t.as_u64().or_else(|| t.as_str().and_then(|s| s.trim().parse().ok()))).unwrap_or(0),
                    })
                })
                .collect()
        })
        .unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn month_stats_are_read_from_the_pipe_answer() {
        let v = json!({ "me": { "usageStats": {
            "monthsPreviews": [
                { "month": 10, "year": 2026, "isMonthAvailable": true },
                { "month": 11, "year": 2026, "isMonthAvailable": false },
                { "month": 9, "year": 2026, "isMonthAvailable": true }
            ],
            "lastMonth": {
                "year": 2026, "month": 10, "nbStreams": 500, "listenedMinutes": 1200, "globalAverageListenedMinutes": 1000,
                "listenedMinutesPreviousMonth": null, "nbStreamedArtists": 50, "nbStreamedTracks": 200, "nbDiscoveredTracks": 20,
                "mostStreamedArtists": [ { "listenedMinutes": 100, "artist": { "id": "27", "name": "Daft Punk", "picture": { "urls": ["https://a/1.jpg"] } } } ],
                "mostStreamedTracks": [ { "nbStreams": 10, "listenedMinutes": 40, "track": { "id": "3135556", "title": "Harder",
                    "album": { "id": "77", "cover": { "urls": ["https://c/1.jpg"] } }, "contributors": { "edges": [ { "node": { "name": "Daft Punk" } } ] } } } ],
                "mostStreamedGenres": [ { "genre": "Electro", "listenedMinutes": 900 } ],
                "discoveredArtists": [ { "listenedMinutes": 30, "discoveryDate": "2026-10-09T00:00:00.000Z",
                    "artist": { "id": "28", "name": "Justice", "picture": { "urls": [] } } }, null ],
                "fandom": [ { "rankInFanbase": 12, "totalFans": 3000, "artist": { "id": "27", "name": "Daft Punk", "picture": null } } ],
                "mostStreamedPeriods": [ { "period": "afternoon", "listenedMinutes": 300 } ]
            }
        } } });
        let s = parse_month_stats(&v).unwrap();
        assert_eq!((s.year, s.month, s.minutes, s.average_minutes, s.previous_minutes), (2026, 10, 1200, 1000, None));
        assert_eq!(s.top_artists[0], StatArtist { id: 27, name: "Daft Punk".into(), picture_url: Some("https://a/1.jpg".into()), minutes: 100 });
        assert_eq!((s.top_tracks[0].id, s.top_tracks[0].artist.as_str(), s.top_tracks[0].album_id), (3135556, "Daft Punk", 77));
        assert_eq!(s.top_genres[0].name, "Electro");
        assert_eq!(s.period.as_deref(), Some("afternoon"));
        assert_eq!(s.new_artists, vec![StatNewArtist { id: 28, name: "Justice".into(), picture_url: None, minutes: 30, date: "2026-10-09".into() }]);
        assert_eq!(s.fan, Some(StatFan { id: 27, name: "Daft Punk".into(), picture_url: None, rank: 12, fans: 3000 }));
        // Vieux mois : Deezer répond `null` pour les deux.
        let mut old = v.clone();
        let month = &mut old["me"]["usageStats"]["lastMonth"];
        (month["discoveredArtists"], month["fandom"]) = (Value::Null, Value::Null);
        let old = parse_month_stats(&old).unwrap();
        assert!(old.new_artists.is_empty() && old.fan.is_none() && old.minutes == 1200);
        assert_eq!(s.months, vec![(2026, 10), (2026, 9)]);
        // Historique : titre, artiste, pochette et heure d'écoute.
        let h = json!({ "TAB": { "history": { "data": [
            { "SNG_ID": "3135557", "SNG_TITLE": "One More Time", "ART_NAME": "Daft Punk", "ALB_PICTURE": "abc", "TS": 1800000000 },
            { "SNG_ID": 7, "SNG_TITLE": "TS en texte", "ART_NAME": "", "ALB_PICTURE": "", "TS": "1799999000" },
            { "SNG_TITLE": "sans identifiant" }
        ] } } });
        assert_eq!(parse_history(&h), vec![RecentListen {
            track_id: 3135557, title: "One More Time".into(), artist: "Daft Punk".into(),
            cover_url: Some("https://cdn-images.dzcdn.net/images/cover/abc/120x120-000000-80-0-0.jpg".into()), listened_at: 1800000000,
        }, RecentListen { track_id: 7, title: "TS en texte".into(), artist: String::new(), cover_url: None, listened_at: 1799999000 }]);
        // Pas encore de récap : rien.
        assert_eq!(parse_month_stats(&json!({ "me": { "usageStats": { "monthsPreviews": [], "lastMonth": null } } })), None);
        // Dernier mois prêt : le plus récent, quel que soit l'ordre, et pas un mois annoncé mais pas encore prêt.
        assert_eq!(latest_ready(&v), Some((2026, 10)));
        let across = json!({ "me": { "usageStats": { "monthsPreviews": [
            { "month": 12, "year": 2025, "isMonthAvailable": true }, { "month": 1, "year": 2026, "isMonthAvailable": true }
        ] } } });
        assert_eq!(latest_ready(&across), Some((2026, 1)));
        assert_eq!(latest_ready(&json!({ "me": { "usageStats": { "monthsPreviews": [] } } })), None);
    }

    #[test]
    fn year_stats_are_read_from_the_cards() {
        // Même forme que la réponse de Deezer (valeurs inventées).
        let card = |id: &str, meta: Value| json!({ "id": id, "meta": meta });
        let m = |t: &str, v: &[&str]| json!({ "type": t, "value": v });
        let v = json!({ "me": { "personalStats": { "cards": [
            card("mdy26-logo", json!([m("title", &["MY DEEZER YEAR 2026"])])),
            card("minutes-streamed", json!([m("title", &["Tu as streamé pendant", "1 234 minutes"]), m("caption", &["C'est 10 de plus"]),
                m("currentYear", &["2026"]), m("available", &["true"])])),
            card("top-listeners", json!([m("surtitle", &["Tu es dans le"]), m("title", &["Top 5% des streamers"])])),
            card("total-tracks", json!([m("title", &["Tu as streamé", "300 titres"]), m("available", &["false"])])),
            card("total-artists", json!([m("title", &["Tu as écouté", "40 artistes"])])),
            card("new-artists", json!([m("title", &["Dont", "3 découvertes"])])),
            card("routine-recap", json!([m("time", &["Moment préféré :", "L'après-midi", "2"]), m("day", &["Jour :", "Vendredi", "5"])])),
            card("routine-calendar", json!([m("title", &["3 jours"]), m("monthNames", &["janv."]), m("daysPlayed", &["1", "0", "2", "3", "9"])])),
            card("top-artist", json!([m("surtitle", &["Ton Artiste #1"]), m("title", &["A"]), m("artistCover", &["https://a"]),
                m("listeningTime", &["Durée :", "2 h"]), m("topAlbum", &["Top album\u{a0}:", "Al"]), m("albumCover", &["https://al"]),
                m("topTrack", &["Top titre :"])])),
            card("artist-top10", json!([m("artistsNames", &["A", "B"]), m("timePlayed", &["2 h", "1 h"]), m("covers", &["https://a", "https://b"])])),
            card("top5-tracks", json!([m("trackNames", &["T1"]), m("artistNames", &["A"]), m("nbPlays", &["9 écoutes"]), m("covers", &["https://t1"])])),
            card("top10-tracks", json!([m("trackNames", &["T6"]), m("artistNames", &["B"]), m("nbPlays", &["4 écoutes"])])),
            card("artist-crush", json!([m("surtitle", &["Coup de cœur"]), m("title", &["Écouté 1 h"]), m("subtitle", &["C"]), m("cover", &["https://c"])])),
            card("ghosted-artist", json!([m("title", &["D n'est plus dans ton Top 10 "])])),
            card("total-genres", json!([m("title", &["Tu as écouté 2 genres"]), m("genres", &["Rap", "Pop", ""])])),
            card("top-genre", json!([m("title", &["Rap"])])),
        ] } } });
        let s = parse_year_stats(&v).unwrap();
        assert_eq!(s.year, 2026);
        // Minutes lues dans le titre (pas de récap final ici), écart et classement à part.
        assert_eq!((s.minutes, s.minutes_note.as_deref(), s.rank.as_deref()), (1234, Some("C'est 10 de plus"), Some("Top 5% des streamers")));
        // Carte non disponible (« available » à false) : laissée de côté.
        assert_eq!(s.figures, vec![
            // Nouveaux artistes rattachés au nombre d'artistes.
            YearFigure { label: "Tu as écouté".into(), value: "40 artistes".into(), note: Some("Dont 3 découvertes".into()) },
        ]);
        assert_eq!(s.habits[0], YearFigure { label: "Moment préféré".into(), value: "L'après-midi".into(), note: None });
        assert_eq!((s.top_artists.len(), s.top_artists[1].detail.as_str(), s.top_artists[1].picture_url.as_deref()), (2, "1 h", Some("https://b")));
        // Calendrier : son en-tête à part (pas dans les chiffres), un code inconnu devient « pas encore compté ».
        assert_eq!(s.calendar.as_ref().map(|c| c.value.as_str()), Some("3 jours"));
        assert_eq!((s.days.as_slice(), s.month_names.as_slice()), ([1, 0, 2, 3, 3].as_slice(), ["janv.".to_owned()].as_slice()));
        // Artiste n°1 : son temps d'écoute, son album ; le titre sans nom est laissé de côté.
        let top = s.top_artist.as_ref().unwrap();
        assert_eq!((top.artist.label.as_str(), top.artist.title.as_str(), top.artist.subtitle.as_str()), ("Ton Artiste #1", "A", "Durée : 2 h"));
        assert_eq!(top.album, Some(YearItem { label: "Top album".into(), title: "Al".into(), picture_url: Some("https://al".into()), ..Default::default() }));
        assert_eq!(top.track, None);
        // Top 5 puis 6 à 10 à la suite ; une place sans pochette reste.
        assert_eq!(s.top_tracks.iter().map(|t| t.title.as_str()).collect::<Vec<_>>(), ["T1", "T6"]);
        assert_eq!(s.top_tracks[1].picture_url, None);
        assert_eq!(s.moments[0], YearItem { label: "Coup de cœur".into(), title: "C".into(), subtitle: "Écouté 1 h".into(), detail: String::new(), picture_url: Some("https://c".into()) });
        assert_eq!(s.moments[1].title, "D n'est plus dans ton Top 10");
        assert_eq!((s.genres_title.as_deref(), s.genres.len(), s.top_genre.as_deref()), (Some("Tu as écouté 2 genres"), 2, Some("Rap")));
        // Pas de récap (hors période ou compte sans écoutes) : rien.
        assert_eq!(parse_year_stats(&json!({ "me": { "personalStats": { "cards": [] } } })), None);
        assert_eq!(parse_year_stats(&json!({ "me": { "personalStats": null } })), None);
    }
}
