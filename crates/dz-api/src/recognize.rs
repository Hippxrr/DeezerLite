//! Reconnaissance d'une musique jouée autour du téléphone (Recherche › « Reconnaître une musique »).
//!
//! Le son reste sur l'appareil : seule son empreinte (les pics de fréquences dans le temps) et sa durée partent chez Shazam.
//! Ni compte, ni cookie, ni position, ni heure, ni fuseau, ni langue, ni modèle : vérifié, il répond pareil sans eux. Deezer n'ouvre pas sa propre reconnaissance (SongCatcher), et celle d'Apple (ShazamKit)
//! demande un réglage du compte développeur que les apps installées hors App Store n'ont pas. Service non officiel :
//! s'il change, la recherche ne trouve plus rien et le reste de l'app n'en dépend pas.
//!
//! Empreinte reprise de shazamio-core (licence MIT, Copyright (c) 2024 dotX12), d'après SongRec de marin-m (GPL-3.0).

use base64::Engine;
use realfft::RealFftPlanner;
use serde::Deserialize;
use serde_json::{json, Value};

use crate::genius::{main_artist, same_song};
use crate::{DeezerClient, DeezerError, Result, TrackInfo};

/// Son attendu : mono, 16 bits, 16 000 échantillons par seconde.
const RATE: usize = 16_000;
const FRAME: usize = 2048;
const HOP: usize = 128;
const BINS: usize = FRAME / 2 + 1;
/// Trames gardées : plus que le plus grand recul lu (48 + 42).
const HISTORY: usize = 128;
/// Une trame est jugée 45 pas après son calcul, une fois ses voisines connues ; celles-ci sont lues autour du recul 48.
const PEAK_LAG: usize = 45;
const REFERENCE_LAG: usize = 48;
/// Écart de vitesse ou de hauteur au-delà duquel la réponse est douteuse. Mesuré sur des extraits de 4 à 6 s avec du bruit :
/// jusqu'à 0,0033 pour de bonnes réponses (le calcul est moins précis que sur 12 s), 0,013 pour une autre édition.
const SURE_SKEW: f64 = 5e-3;

/// Titre reconnu ; `track` : le même chez Deezer, s'il y est.
#[derive(Debug, Clone)]
pub struct Recognized {
    pub title: String,
    pub artist: String,
    pub track: Option<TrackInfo>,
}

impl DeezerClient {
    /// Cherche quel titre est joué dans `samples` (voir `RATE`). `Ok(None)` : pas reconnu. `last` : dernier essai de l'écoute,
    /// une réponse douteuse est alors donnée aussi (musique accélérée, DJ) ; avant, mieux vaut écouter un peu plus.
    pub async fn recognize(&self, samples: &[i16], last: bool) -> Result<Option<Recognized>> {
        // Silence complet (micro coupé par un appel…) : rien à reconnaître, aucune demande.
        let Some(uri) = signature_uri(samples) else { return Ok(None) };
        let answer = self.ask_shazam(&uri, samples.len() * 1000 / RATE).await?;
        let Some(found) = read_answer(&answer, last) else { return Ok(None) };
        // Par le code du titre (ISRC), puis par son nom. Reconnu mais introuvable : son nom seul.
        let mut track = match &found.isrc {
            Some(isrc) => self.track_by_isrc(isrc).await.ok(),
            None => None,
        };
        if track.as_ref().map_or(true, unavailable) {
            match self.search_tracks(&format!("{} {}", found.title, main_artist(&found.artist)), 10).await {
                Ok(named) => {
                    let same = named.into_iter().find(|t| !unavailable(t) && same_song(&t.title, &t.artist, &found.title, &found.artist));
                    track = same.or(track);
                }
                Err(e) if track.is_none() => return Err(e),
                Err(_) => {}
            }
        }
        Ok(Some(Recognized { title: found.title, artist: found.artist, track }))
    }

    async fn ask_shazam(&self, uri: &str, ms: usize) -> Result<Value> {
        // Langue, pays et appareil de l'adresse : toujours les mêmes, pas ceux du téléphone.
        let url = format!("https://amp.shazam.com/discovery/v5/en-US/GB/iphone/-/tag/{}/{}", random_uuid(), random_uuid());
        let body = json!({ "signature": { "uri": uri, "samplems": ms } });
        let resp = self.bare_http().post(url).timeout(std::time::Duration::from_secs(8)).json(&body).send().await?;
        if resp.status().as_u16() == 429 {
            return Err(DeezerError::Busy);
        }
        Ok(resp.error_for_status()?.json().await?)
    }

    async fn track_by_isrc(&self, isrc: &str) -> Result<TrackInfo> {
        #[derive(Deserialize)]
        struct R {
            id: i64,
        }
        let r: R = self
            .http()
            .get(format!("https://api.deezer.com/track/isrc:{isrc}"))
            .timeout(std::time::Duration::from_secs(8))
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?;
        self.track_info(r.id).await
    }
}

/// Ni lisible, ni remplacé par une autre édition.
fn unavailable(t: &TrackInfo) -> bool {
    t.restricted && t.fallback_id.is_none()
}

#[derive(Debug, PartialEq)]
struct Answer {
    title: String,
    artist: String,
    isrc: Option<String>,
}

fn read_answer(v: &Value, last: bool) -> Option<Answer> {
    let track = v.get("track")?;
    let skew = |k: &str| v.pointer(&format!("/matches/0/{k}")).and_then(Value::as_f64).unwrap_or(0.0).abs();
    if !last && skew("timeskew").max(skew("frequencyskew")) > SURE_SKEW {
        return None;
    }
    let text = |k: &str| track.get(k).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty()).map(str::to_owned);
    Some(Answer {
        title: text("title")?,
        artist: text("subtitle").unwrap_or_default(),
        // Il finit dans une adresse : seulement des lettres et des chiffres.
        isrc: text("isrc").filter(|i| i.bytes().all(|b| b.is_ascii_alphanumeric())),
    })
}

/// Identifiant au hasard demandé par l'adresse, différent à chaque requête : rien ne relie deux recherches.
fn random_uuid() -> String {
    use std::hash::{BuildHasher, Hasher};
    let r = || std::collections::hash_map::RandomState::new().build_hasher().finish();
    let (a, b) = (r(), r());
    format!("{:08X}-{:04X}-4{:03X}-8{:03X}-{:012X}", a >> 32, (a >> 16) & 0xFFFF, a & 0xFFF, b >> 52, b & 0xFFFF_FFFF_FFFF)
}

/// Un pic : numéro de trame, force, fréquence (en 64es de case).
struct Peak {
    frame: u32,
    magnitude: u16,
    bin: u16,
}

#[derive(Clone)]
struct Frame {
    power: Vec<f32>,
    /// Puissance étalée sur les cases et les trames voisines : ce qu'un pic doit dépasser.
    spread: Vec<f32>,
}

/// Pics du son, rangés dans les 4 bandes de fréquences de Shazam (250, 520, 1450, 3500 à 5500 Hz).
fn peaks(samples: &[i16]) -> [Vec<Peak>; 4] {
    let fft = RealFftPlanner::<f32>::new().plan_fft_forward(FRAME);
    let mut spectrum = fft.make_output_vec();
    let mut input = fft.make_input_vec();
    let window: Vec<f32> =
        (1..=FRAME).map(|i| (std::f64::consts::PI * i as f64 / (FRAME + 1) as f64).sin().powi(2) as f32).collect();
    let mut history = vec![Frame { power: vec![0.0; BINS], spread: vec![0.0; BINS] }; HISTORY];
    let mut last = vec![0i16; FRAME];
    let mut bands: [Vec<Peak>; 4] = Default::default();

    for (n, hop) in samples.chunks_exact(HOP).enumerate() {
        last.copy_within(HOP.., 0);
        last[FRAME - HOP..].copy_from_slice(hop);
        for ((x, &s), w) in input.iter_mut().zip(&last).zip(&window) {
            *x = f32::from(s) * w;
        }
        if fft.process(&mut input, &mut spectrum).is_err() {
            return bands; // tailles fixes : n'arrive pas
        }
        let at = |lag: usize| (n + HISTORY - lag) % HISTORY;
        let power: Vec<f32> = spectrum.iter().map(|c| (c.norm_sqr() / 131_072.0).max(1e-10)).collect();
        let mut spread = power.clone();
        for (s, w) in spread.iter_mut().zip(power.windows(3)) {
            *s = w[0].max(w[1]).max(w[2]);
        }
        for lag in [1, 3, 6] {
            for (old, new) in history[at(lag)].spread.iter_mut().zip(&spread) {
                *old = old.max(*new);
            }
        }
        history[at(0)] = Frame { power, spread };
        if n >= PEAK_LAG {
            pick_peaks(&history, at, (n - PEAK_LAG) as u32, &mut bands);
        }
    }
    bands
}

fn pick_peaks(history: &[Frame], at: impl Fn(usize) -> usize, frame: u32, bands: &mut [Vec<Peak>; 4]) {
    let log = |p: f32| p.ln().max(1.0 / 64.0) * 1477.3 + 6144.0;
    let candidate = &history[at(PEAK_LAG)].power;
    let reference = &history[at(REFERENCE_LAG)].spread;
    for bin in 10..=1014 {
        let p = candidate[bin];
        let below = bin - 1;
        if p < 1.0 / 64.0 || p < reference[below] {
            continue;
        }
        let stands_out = [2, 3, 6, 9].iter().all(|d| p > reference[below - d] && p > reference[below + d])
            && [4, 7, 14, 21, 28, 35, 42]
                .iter()
                .all(|d| p > history[at(REFERENCE_LAG - d)].spread[below] && p > history[at(REFERENCE_LAG + d)].spread[below]);
        if !stands_out {
            continue;
        }
        // Sommet de la parabole qui passe par le pic et ses deux voisins.
        let (before, peak, after) = (log(candidate[bin - 1]), log(p), log(candidate[bin + 1]));
        let refined = (bin as i32 * 64 + ((after - before) * 32.0 / (peak * 2.0 - before - after)) as i32) as u16;
        let band = match u32::from(refined) * 125 / 1024 {
            250..=519 => 0,
            520..=1449 => 1,
            1450..=3499 => 2,
            3500..=5500 => 3,
            _ => continue,
        };
        bands[band].push(Peak { frame, magnitude: peak as u16, bin: refined });
    }
}

/// Empreinte au format de Shazam (en-tête de 48 octets, puis les pics de chaque bande), écrite dans une adresse `data:`.
/// `None` : aucun pic.
fn signature_uri(samples: &[i16]) -> Option<String> {
    let bands = peaks(samples);
    if bands.iter().all(Vec::is_empty) {
        return None;
    }
    let mut body = Vec::new();
    for (band, peaks) in bands.iter().enumerate().filter(|(_, p)| !p.is_empty()) {
        let mut list = Vec::with_capacity(peaks.len() * 5);
        let mut previous = 0;
        for p in peaks {
            let mut delta = p.frame - previous;
            // Trop loin du précédent pour un octet : numéro de trame écrit en entier.
            if delta >= 255 {
                list.push(255);
                list.extend_from_slice(&p.frame.to_le_bytes());
                delta = 0;
            }
            list.push(delta as u8);
            list.extend_from_slice(&p.magnitude.to_le_bytes());
            list.extend_from_slice(&p.bin.to_le_bytes());
            previous = p.frame;
        }
        body.extend_from_slice(&(0x6003_0040 + band as u32).to_le_bytes());
        body.extend_from_slice(&(list.len() as u32).to_le_bytes());
        body.extend_from_slice(&list);
        body.resize(body.len().next_multiple_of(4), 0);
    }
    let size = body.len() as u32 + 8;
    let count = (samples.len() + RATE * 24 / 100) as u32;
    let header: [u32; 14] = [0xcafe_2580, 0, size, 0x9411_9c00, 0, 0, 0, 3 << 27, 0, 0, count, 0x007c_0000, 0x4000_0000, size];
    let mut out: Vec<u8> = header.iter().flat_map(|w| w.to_le_bytes()).collect();
    out.extend_from_slice(&body);
    let sum = crc32(&out[8..]).to_le_bytes();
    out[4..8].copy_from_slice(&sum);
    Some(format!("data:audio/vnd.shazam.sig;base64,{}", base64::engine::general_purpose::STANDARD.encode(out)))
}

fn crc32(data: &[u8]) -> u32 {
    !data.iter().fold(!0u32, |crc, &b| (0..8).fold(crc ^ u32::from(b), |c, _| (c >> 1) ^ (0xEDB8_8320 & (c & 1).wrapping_neg())))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crc32_is_the_usual_one() {
        assert_eq!(crc32(b"123456789"), 0xCBF4_3926);
    }

    /// 1000 Hz coupé toutes les demi-secondes.
    fn beeps() -> Vec<i16> {
        (0..RATE * 4)
            .map(|i| if (i / 8000) % 2 == 0 { ((i as f32 * 1000.0 * std::f32::consts::TAU / RATE as f32).sin() * 8000.0) as i16 } else { 0 })
            .collect()
    }

    #[test]
    fn a_tone_gives_peaks_at_its_frequency() {
        // Un pic à chaque attaque, dans la bande 520-1450 Hz, à la bonne case.
        let found = peaks(&beeps());
        assert!(!found[1].is_empty());
        assert!(found[1].iter().any(|p| (f32::from(p.bin) / 64.0 - 128.0).abs() < 0.5));
    }

    #[test]
    fn the_signature_is_well_formed_and_silence_has_none() {
        assert_eq!(signature_uri(&[0; RATE * 4]), None);
        let uri = signature_uri(&beeps()).unwrap();
        let raw = base64::engine::general_purpose::STANDARD.decode(uri.split(',').nth(1).unwrap()).unwrap();
        assert_eq!(u32::from_le_bytes(raw[8..12].try_into().unwrap()) as usize, raw.len() - 48);
        assert_eq!(u32::from_le_bytes(raw[4..8].try_into().unwrap()), crc32(&raw[8..]));
    }

    #[test]
    fn a_doubtful_answer_waits_for_the_last_try() {
        let v = json!({ "matches": [{ "timeskew": 0.02, "frequencyskew": 0.0 }], "track": { "title": "DIE", "subtitle": "Gazo", "isrc": "FR1" } });
        assert_eq!(read_answer(&v, false), None);
        assert_eq!(read_answer(&v, true), Some(Answer { title: "DIE".into(), artist: "Gazo".into(), isrc: Some("FR1".into()) }));
        assert_eq!(read_answer(&json!({ "matches": [] }), true), None);
    }

    #[test]
    fn the_same_song_is_found_under_both_spellings() {
        assert!(same_song("DIE (Remastered)", "Gazo, Tiakola", "Die", "Gazo & Tiakola"));
        assert!(same_song("La vie en rose", "Édith Piaf", "La Vie en Rose", "Edith PIAF"));
        assert!(!same_song("Zombie", "The Cranberries", "Zombie", "Fela Kuti"));
        assert!(!same_song("Shakara", "Fela Kuti", "Zombie", "Fela Kuti"));
    }

    #[test]
    fn an_odd_isrc_is_left_out() {
        let v = json!({ "track": { "title": "A", "subtitle": "B", "isrc": "../x" } });
        assert_eq!(read_answer(&v, true).unwrap().isrc, None);
    }
}
