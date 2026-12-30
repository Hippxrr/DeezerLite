//! Paroles de secours via LRCLIB (base libre, remplie par ses utilisateurs), pour les titres sans paroles chez Deezer, ou choisie
//! par l'utilisateur. Souvent synchronisées, contrairement à Genius. Ce qui part : le titre et l'artiste recherchés, rien d'autre
//! (la durée est comparée ici). Aucun compte, aucun cookie.

use serde::Deserialize;

use crate::catalog::{with_breaks, LyricLine, Lyrics};
use crate::genius::{clean_title, credited, main_artist, norm, without_feat, LyricsQuery, UA};
use crate::{DeezerClient, Result};

/// Une version des paroles. Tout est facultatif : une fiche incomplète n'empêche pas de lire les autres.
#[derive(Debug, Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct Found {
    track_name: Option<String>,
    artist_name: Option<String>,
    duration: Option<f64>,
    synced_lyrics: Option<String>,
    plain_lyrics: Option<String>,
}

impl DeezerClient {
    /// Paroles d'un morceau sur LRCLIB. `Ok(None)` : morceau introuvable, instrumental ou sans paroles.
    pub async fn lyrics_lrclib(&self, q: &LyricsQuery, duration_s: u64) -> Result<Option<Lyrics>> {
        let (version, title) = (without_feat(&q.title), clean_title(&q.title));
        if norm(&title).is_empty() {
            return Ok(None);
        }
        // Avec la version (« Remix », « Live »…) d'abord : LRCLIB ne rend que 20 fiches, et pour un titre connu, toutes de
        // l'original. Puis sans : « Remastered 2011 » n'y est souvent pas écrit.
        if let Some(l) = best(&self.lrclib(&version, q).await?, q, duration_s) {
            return Ok(Some(l));
        }
        if norm(&version) == norm(&title) {
            return Ok(None);
        }
        Ok(best(&self.lrclib(&title, q).await?, q, duration_s))
    }

    async fn lrclib(&self, title: &str, q: &LyricsQuery) -> Result<Vec<Found>> {
        Ok(self
            .bare_http()
            .get("https://lrclib.net/api/search")
            .query(&[("track_name", title), ("artist_name", &main_artist(&q.artist))])
            .header(reqwest::header::USER_AGENT, UA)
            // Répond en 0,1 s d'habitude, 3 s au pire : au-delà, la source suivante est essayée.
            .timeout(std::time::Duration::from_secs(6))
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?)
    }
}

/// Le bon morceau seulement : même titre, même artiste, et même durée à 3 s près (une autre version aurait des paroles décalées).
/// La même version d'abord (un remix peut durer autant que l'original, avec d'autres paroles), puis les synchronisées, puis la
/// durée la plus proche.
fn best(found: &[Found], q: &LyricsQuery, duration_s: u64) -> Option<Lyrics> {
    let (title, artist) = (norm(&clean_title(&q.title)), norm(&main_artist(&q.artist)));
    let mut same: Vec<(f64, &Found)> = found
        .iter()
        .filter(|f| f.track_name.as_deref().is_some_and(|t| norm(&clean_title(t)) == title))
        .filter(|f| f.artist_name.as_deref().is_some_and(|a| artist.is_empty() || credited(&one_separator(a), &artist)))
        .filter_map(|f| Some(((f.duration? - duration_s as f64).abs(), f)))
        .filter(|(gap, _)| *gap <= 3.0)
        .collect();
    same.sort_by(|a, b| a.0.total_cmp(&b.0));
    let version = norm(&without_feat(&q.title));
    let (exact, other): (Vec<&Found>, Vec<&Found>) =
        same.into_iter().map(|(_, f)| f).partition(|f| f.track_name.as_deref().is_some_and(|t| norm(&without_feat(t)) == version));
    lyrics_of(&exact).or_else(|| lyrics_of(&other))
}

fn lyrics_of(found: &[&Found]) -> Option<Lyrics> {
    let sung = |lines: &[LyricLine]| lines.iter().any(|l| !l.text.is_empty());
    let lyrics = |synced, lines| Lyrics { synced, lines, copyright: String::new(), source: "lrclib" };
    let synced = found.iter().filter_map(|f| f.synced_lyrics.as_deref()).map(timed).find(|l| sung(l));
    if let Some(lines) = synced {
        return Some(lyrics(true, with_breaks(lines.into_iter().map(|l| (l, 0)).collect())));
    }
    let plain = |text: &str| text.trim().lines().map(|t| LyricLine { ms: 0, text: t.trim().to_owned() }).collect::<Vec<_>>();
    found.iter().filter_map(|f| f.plain_lyrics.as_deref()).map(plain).find(|l| sung(l)).map(|l| lyrics(false, l))
}

/// « A feat. B », « A; B », « A / B » : les façons d'écrire plusieurs artistes, ramenées à la virgule (voir `credited`).
fn one_separator(artists: &str) -> String {
    [" feat. ", " ft. ", " feat ", " ft ", ";", "/"].iter().fold(artists.to_lowercase(), |a, s| a.replace(s, ","))
}

/// Format LRC : « [mm:ss.cc] ligne », parfois plusieurs moments pour la même ligne. Le reste (« [ar:…] ») est ignoré.
fn timed(text: &str) -> Vec<LyricLine> {
    let mut lines = Vec::new();
    for line in text.lines() {
        let (mut rest, mut moments) = (line.trim(), Vec::new());
        while let Some((ms, after)) = rest.strip_prefix('[').and_then(|r| r.split_once(']')).and_then(|(t, after)| Some((moment(t)?, after))) {
            moments.push(ms);
            rest = after.trim();
        }
        lines.extend(moments.into_iter().map(|ms| LyricLine { ms, text: rest.to_owned() }));
    }
    lines.sort_by_key(|l| l.ms);
    lines
}

fn moment(t: &str) -> Option<u64> {
    let (min, sec) = t.split_once(':')?;
    let (min, sec) = (min.trim().parse::<u32>().ok()?, sec.trim().parse::<f64>().ok()?);
    (0.0..60.0).contains(&sec).then(|| u64::from(min) * 60_000 + (sec * 1000.0).round() as u64)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn search(list: serde_json::Value, title: &str, artist: &str, duration: u64) -> Option<Lyrics> {
        let found: Vec<Found> = serde_json::from_value(list).unwrap();
        best(&found, &LyricsQuery { title: title.into(), artist: artist.into() }, duration)
    }

    #[test]
    fn only_the_same_song_with_the_same_length() {
        let song = |title: &str, artist: &str, duration: f64, synced: Option<&str>| json!({
            "id": 1, "trackName": title, "artistName": artist, "duration": duration, "instrumental": false,
            "plainLyrics": "texte\n\nfin", "syncedLyrics": synced,
        });
        let list = json!([
            song("Bracelet", "Autre", 200.0, Some("[00:01.00] autre artiste")),
            song("Bracelet (Live)", "Alice", 240.0, Some("[00:01.00] trop longue")),
            song("Bracelet", "Alice", 200.0, None),
            song("Bracelet", "ALICE feat. Bob", 202.4, Some("[00:05.50] bonne")),
            { "trackName": null, "artistName": null, "duration": null },
        ]);
        // Synchronisées choisies, même si une version sans moments a exactement la durée.
        let l = search(list.clone(), "Bracelet (feat. Bob)", "Alice, Bob", 200).unwrap();
        assert!(l.synced && l.source == "lrclib");
        assert_eq!(l.lines.iter().map(|x| (x.ms, x.text.as_str())).collect::<Vec<_>>(), [(0, ""), (5500, "bonne")]);
        // Durée trop différente ou inconnue, autre artiste, autre titre : rien.
        for (title, artist, duration) in [("Bracelet", "Alice", 220), ("Bracelet", "Alice", 0), ("Bracelet", "Ali", 200), ("Brace", "Alice", 200)] {
            assert!(search(list.clone(), title, artist, duration).is_none());
        }
        // Remix de même durée : chacun les siennes. Version inconnue (live) : la durée la plus proche.
        let both = json!([song("Titre", "Alice", 200.0, Some("[00:05.00] original")), song("Titre (Remix)", "Alice", 201.0, Some("[00:05.00] remix"))]);
        for (title, text) in [("Titre", "original"), ("Titre (Remix)", "remix"), ("Titre (Remix) [feat. Bob]", "remix"), ("Titre (Live)", "remix")] {
            assert_eq!(search(both.clone(), title, "Alice", 201).unwrap().lines.last().unwrap().text, text);
        }
        // Texte simple seulement.
        let l = search(json!([song("Bracelet", "Alice", 200.0, Some(""))]), "Bracelet", "Alice", 200).unwrap();
        assert!(!l.synced && l.lines.len() == 3);
        // Instrumental : aucune paroles.
        assert!(search(json!([{ "trackName": "X", "artistName": "A", "duration": 10, "instrumental": true }]), "X", "A", 10).is_none());
    }

    #[test]
    fn lrc_lines_are_read_in_order() {
        let lines = timed("[ar:Alice]\n[00:10.5]deux\r\n[01:00.00][00:02] refrain [x2]\n[00:20.00] \nsans moment\n[00:99.00] faux");
        assert_eq!(lines.iter().map(|x| (x.ms, x.text.as_str())).collect::<Vec<_>>(),
                   [(2000, "refrain [x2]"), (10500, "deux"), (20000, ""), (60000, "refrain [x2]")]);
    }

    /// Appel réel (réseau) : `cargo test -p dz-api lrclib_live -- --ignored`.
    #[tokio::test]
    #[ignore]
    async fn lrclib_live() {
        let q = LyricsQuery { title: "Bohemian Rhapsody".into(), artist: "Queen".into() };
        let l = DeezerClient::new().unwrap().lyrics_lrclib(&q, 354).await.unwrap().expect("paroles trouvées");
        assert!(l.synced && l.lines.len() > 20 && l.source == "lrclib");
        // Version live d'un titre très connu : trouvée, malgré toutes les fiches de l'original.
        let q = LyricsQuery { title: "Bohemian Rhapsody (Live Aid)".into(), artist: "Queen".into() };
        assert!(DeezerClient::new().unwrap().lyrics_lrclib(&q, 148).await.unwrap().is_some());
    }
}
