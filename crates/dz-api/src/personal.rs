//! MP3 importés sur le compte Deezer (« Mes MP3 »), comme sur le site : liste, envoi, modification, suppression.
//! Mêmes appels que le site (`personal_song.*`, envoi sur `upload.deezer.com`). Les MP3 importés ont des identifiants
//! négatifs ; ils se lisent comme les autres titres (format `MP3_MISC`).

use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde::Deserialize;
use serde_json::{json, Value};

use crate::{DeezerClient, DeezerError, RawTrack, Result, TrackInfo};

impl DeezerClient {
    /// Tous les MP3 importés du compte, par pages de 1 000.
    pub async fn personal_songs(&self) -> Result<Vec<TrackInfo>> {
        #[derive(Deserialize)]
        struct Page {
            #[serde(default)]
            data: Vec<Value>,
        }
        const NB: usize = 1000;
        // Garde-fous : au plus 50 000 MP3, et arrêt si une page recommence la première (serveur qui ignorerait `start`).
        // Avant, la boucle pouvait tourner sans fin.
        const MAX: usize = 50_000;
        let mut all: Vec<TrackInfo> = Vec::new();
        let mut first = None;
        let mut read = 0;
        while read < MAX {
            let page: Page = self.gw("personal_song.getList", &json!({ "start": read, "nb": NB })).await?;
            let n = page.data.len();
            let head = page.data.first().cloned();
            if read > 0 && head.is_some() && head == first {
                break;
            }
            if read == 0 {
                first = head;
            }
            read += n;
            // Ligne par ligne : une ligne illisible est sautée, sans perdre toute la page.
            all.extend(page.data.into_iter().filter_map(|v| serde_json::from_value::<RawTrack>(v).ok()).map(TrackInfo::from));
            if n < NB {
                break;
            }
        }
        Ok(all)
    }

    /// Envoie un MP3 sur le compte (formulaire multipart, champ « file », comme le site). Renvoie la réponse du serveur.
    /// `progress(envoyé, total)` : octets, à chaque morceau parti.
    pub async fn upload_personal_song(&self, file_name: &str, mp3: Vec<u8>, progress: impl Fn(u64, u64) + Send + 'static) -> Result<Value> {
        let session = self.session().await.ok_or_else(|| DeezerError::Gateway("session Deezer fermée".into()))?;
        self.owned_by(self.asking(), session.user_id)?; // jamais chez un autre profil
        let sid = session.sid.ok_or_else(|| DeezerError::Gateway("session Deezer sans identifiant".into()))?;
        // Nom du fichier : sans « & » (le site les retire) ni guillemet (il cassait l'en-tête du formulaire), et
        // toujours en .mp3.
        let name: String = file_name.chars().filter(|c| *c != '&' && *c != '"' && !c.is_control()).collect();
        let name = if name.to_lowercase().ends_with(".mp3") { name } else { format!("{name}.mp3") };
        let mut url = url::Url::parse("https://upload.deezer.com/").expect("adresse fixe");
        url.query_pairs_mut()
            .append_pair("sid", &sid)
            .append_pair("id", &session.user_id.to_string())
            .append_pair("resize", "1")
            .append_pair("directory", "user")
            .append_pair("type", "audio")
            .append_pair("referer", "FR")
            .append_pair("file", &name);
        let boundary = format!(
            "----DeezerLite{:016x}",
            std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_nanos() as u64).unwrap_or(0)
        );
        let body = crate::cover::multipart_body(&boundary, "file", &name, "audio/mpeg", &mp3);
        drop(mp3); // déjà copié dans le formulaire : une copie de moins en mémoire pendant l'envoi
        let total = body.len();
        // Client à part, sans délai de lecture : Deezer ne répond qu'une fois tout reçu. Avec celui de la session, un envoi de plus
        // de 20 s (gros MP3, réseau lent) échouait toujours.
        let moved = Arc::new(Mutex::new(Instant::now()));
        let last = moved.clone();
        let progress = move |sent, total| {
            if let Ok(mut at) = last.lock() {
                *at = Instant::now();
            }
            progress(sent, total)
        };
        let request = Self::http_builder(self.jar.clone())
            .build()?
            .post(url)
            .header(reqwest::header::CONTENT_TYPE, format!("multipart/form-data; boundary={boundary}"))
            // Taille donnée : sans elle, un corps envoyé par morceaux part en « chunked ».
            .header(reqwest::header::CONTENT_LENGTH, total)
            .body(reqwest::Body::wrap_stream(in_pieces(body, progress)))
            .send();
        // 5 minutes sans que rien parte ni réponse. Avant, 5 minutes pour tout l'envoi : un gros MP3 sur un réseau lent n'arrivait
        // jamais au bout.
        let answer: Value =
            unless_stalled(async { Ok(request.await?.error_for_status()?.json().await?) }, &moved, Duration::from_secs(300)).await?;
        if let Some(e) = answer.get("error").filter(|e| crate::cover::has_content(e)) {
            return Err(DeezerError::Gateway(format!("envoi du MP3 refusé : {e}")));
        }
        Ok(answer.get("results").cloned().unwrap_or(Value::Null))
    }

    /// Change le titre, l'artiste et l'album d'un MP3 importé (les trois sont obligatoires pour Deezer).
    pub async fn update_personal_song(&self, id: i64, title: &str, artist: &str, album: &str) -> Result<()> {
        let data = json!({ "SNG_TITLE": title, "ART_NAME": artist, "ALB_TITLE": album });
        let ok: Value = self.gw("personal_song.update", &json!({ "upload_id": id, "data": data })).await?;
        if ok == Value::Bool(false) {
            return Err(DeezerError::Gateway("Deezer a refusé la modification".into()));
        }
        self.invalidate_loved(); // il y est peut-être : la liste gardée 5 min montrait encore l'ancien nom
        Ok(())
    }

    /// Supprime un MP3 importé du compte.
    pub async fn delete_personal_song(&self, id: i64) -> Result<()> {
        let _: Value = self.gw("personal_song.delete", &json!({ "upload_id": id })).await?;
        Ok(())
    }

    /// Supprime un MP3 du compte, puis de partout où il est sur le compte : Deezer, lui, ne le retire que de la liste des
    /// MP3 (il restait dans les titres aimés et les playlists). Supprimé d'abord : si Deezer refuse, rien d'autre n'a
    /// changé (avant, il quittait les titres aimés et les playlists tout en restant sur le compte). Puis retiré des titres
    /// aimés s'il y est, et de chaque playlist de l'utilisateur qui le contient (4 regardées à la fois). Renvoie ces
    /// playlists, et si tout a pu être vérifié et retiré (avant, un échec restait caché derrière « MP3 supprimé »).
    pub async fn delete_personal_song_everywhere(&self, id: i64) -> Result<(Vec<u64>, bool)> {
        use futures_util::{stream, StreamExt};
        self.delete_personal_song(id).await?;
        // Liste illisible : on tente quand même (sans effet s'il n'y est pas).
        let mut all = true;
        if self.loved_tracks().await.map_or(true, |loved| loved.iter().any(|t| t.id == id)) {
            all = self.unlike_track(id).await.is_ok();
        }
        let loved = self.session().await.map_or(0, |s| s.loved_playlist_id);
        let mine = self.user_playlists().await;
        all &= mine.is_ok();
        let mine: Vec<u64> = mine
            .unwrap_or_default()
            .into_iter()
            .filter(|c| c.kind == "playlist" && c.owned && c.id != loved)
            .map(|c| c.id)
            .collect();
        let looked: Vec<Result<Option<u64>>> = stream::iter(mine)
            .map(|pid| async move {
                if !self.collection("playlist", pid).await?.tracks.iter().any(|t| t.id == id) {
                    return Ok(None);
                }
                self.playlist_remove(pid, &[id]).await.map(|()| Some(pid))
            })
            .buffer_unordered(4)
            .collect()
            .await;
        all &= looked.iter().all(Result::is_ok);
        Ok((looked.into_iter().filter_map(|r| r.ok().flatten()).collect(), all))
    }
}

/// Attend `work`, abandonné si `moved` (dernier avancement) date de plus de `limit`.
async fn unless_stalled<T>(work: impl std::future::Future<Output = Result<T>>, moved: &Mutex<Instant>, limit: Duration) -> Result<T> {
    tokio::pin!(work);
    loop {
        let left = limit.saturating_sub(moved.lock().map_or(limit, |at| at.elapsed()));
        if left.is_zero() {
            return Err(DeezerError::Unreachable);
        }
        tokio::select! {
            done = &mut work => return done,
            () = tokio::time::sleep(left) => {}
        }
    }
}

/// Corps du formulaire envoyé par morceaux de 64 Kio : `progress(envoyé, total)` à chaque départ. Avant, il partait d'un bloc, sans
/// aucun moyen de savoir où en était un envoi de plusieurs minutes.
fn in_pieces(body: Vec<u8>, progress: impl Fn(u64, u64) + Send + 'static) -> impl futures_util::Stream<Item = std::io::Result<Vec<u8>>> + Send + 'static {
    const PIECE: usize = 64 << 10;
    let total = body.len();
    futures_util::stream::iter((0..total).step_by(PIECE).map(move |at| {
        let end = (at + PIECE).min(total);
        progress(end as u64, total as u64);
        Ok(body[at..end].to_vec())
    }))
}

/// Vrai si le fichier contient du son MP3 (MPEG audio) : une trame valable suivie d'une autre du même genre, au début
/// du son (après l'étiquette ID3). Un M4A, un WAV ou une image ne passent pas : envoyés sous le nom « .mp3 », ils
/// donnaient un titre cassé chez Deezer.
pub fn is_mp3(mp3: &[u8]) -> bool {
    let start = audio_start(mp3);
    let end = mp3.len().min(start + 64 * 1024);
    (start..end.saturating_sub(3)).any(|at| frame_at(mp3, at, None).is_some())
}

/// MP3 prêt à envoyer : titre, artiste, album et pochette (JPEG ou PNG) écrits dans son étiquette ID3 (v2.3, lue partout),
/// à la place de toutes celles d'origine. Le son n'est pas touché.
pub fn tag_mp3(mp3: &[u8], title: &str, artist: &str, album: &str, cover: Option<&[u8]>) -> Vec<u8> {
    let start = audio_start(mp3);
    let audio = &mp3[start..start + audio_len(&mp3[start..])];
    let mut frames = Vec::new();
    for (id, text) in [(b"TIT2", title), (b"TPE1", artist), (b"TALB", album)] {
        if text.is_empty() {
            continue;
        }
        // Texte en UTF-16 avec marque d'ordre (encodage 1) : accents et emoji conservés.
        let mut body = vec![1u8, 0xFF, 0xFE];
        body.extend(text.encode_utf16().flat_map(u16::to_le_bytes));
        frame(&mut frames, id, &body);
    }
    if let Some(image) = cover {
        // Encodage 0, type de l'image, image de type 3 (pochette avant), description vide.
        let mut body = vec![0u8];
        body.extend_from_slice(if image.starts_with(PNG) { b"image/png\0" } else { b"image/jpeg\0" });
        body.extend_from_slice(&[3, 0]);
        body.extend_from_slice(image);
        frame(&mut frames, b"APIC", &body);
    }
    let size = frames.len() as u32;
    let mut out = Vec::with_capacity(10 + frames.len() + audio.len());
    out.extend_from_slice(b"ID3\x03\x00\x00");
    // Taille « synchsafe » : 7 bits par octet.
    out.extend_from_slice(&[(size >> 21) as u8 & 0x7F, (size >> 14) as u8 & 0x7F, (size >> 7) as u8 & 0x7F, size as u8 & 0x7F]);
    out.extend_from_slice(&frames);
    out.extend_from_slice(audio);
    out
}

fn frame(out: &mut Vec<u8>, id: &[u8; 4], body: &[u8]) {
    out.extend_from_slice(id);
    out.extend_from_slice(&(body.len() as u32).to_be_bytes());
    out.extend_from_slice(&[0, 0]);
    out.extend_from_slice(body);
}

/// Longueur de l'étiquette ID3v2 au début du fichier (0 s'il n'y en a pas).
fn id3_len(mp3: &[u8]) -> usize {
    if mp3.len() < 10 || &mp3[..3] != b"ID3" {
        return 0;
    }
    let size = mp3[6..10].iter().fold(0usize, |acc, b| (acc << 7) | (*b as usize & 0x7F));
    let footer = if mp3[5] & 0x10 != 0 { 10 } else { 0 };
    10 + size + footer
}

/// Début du son : après toutes les étiquettes ID3v2 du début. Avant, seule la première était retirée : la suivante (fichier déjà
/// étiqueté par deux logiciels) gardait l'ancien nom et l'ancienne pochette dans le fichier envoyé.
fn audio_start(mp3: &[u8]) -> usize {
    let mut at = 0;
    loop {
        match id3_len(&mp3[at..]) {
            0 => return at,
            n => at = (at + n).min(mp3.len()),
        }
    }
}

/// Longueur du son, sans les étiquettes de fin : ID3v1 (128 octets) et APEv2, qui gardaient elles aussi l'ancien nom et
/// l'ancienne pochette.
fn audio_len(audio: &[u8]) -> usize {
    let mut end = audio.len();
    if end >= 128 && audio[end - 128..].starts_with(b"TAG") {
        end -= 128;
    }
    if let Some(foot) = end.checked_sub(32).map(|at| &audio[at..end]).filter(|f| f.starts_with(b"APETAGEX")) {
        let word = |at: usize| u32::from_le_bytes([foot[at], foot[at + 1], foot[at + 2], foot[at + 3]]);
        // La taille compte la fin de l'étiquette, pas son en-tête facultatif (32 octets).
        let size = word(12) as usize + if word(20) >> 31 == 1 { 32 } else { 0 };
        end = end.checked_sub(size.max(32)).unwrap_or(end);
    }
    end
}

/// Titre, artiste et album lus dans l'étiquette ID3v2 d'un MP3 (pour préremplir la fenêtre d'import), s'il y en a une.
pub fn read_mp3_tags(mp3: &[u8]) -> (Option<String>, Option<String>, Option<String>) {
    let (mut title, mut artist, mut album) = (None, None, None);
    id3_frames(mp3, |id, body| match id {
        // Noms de 3 lettres : étiquettes v2.2 (vieux fichiers d'iTunes). Avant, leur titre et leur artiste étaient ignorés.
        b"TIT2" | b"TT2" => title = decode_text(body),
        b"TPE1" | b"TP1" => artist = decode_text(body),
        b"TALB" | b"TAL" => album = decode_text(body),
        _ => {}
    });
    (title, artist, album)
}

const JPEG: &[u8] = &[0xFF, 0xD8, 0xFF];
const PNG: &[u8] = b"\x89PNG";

/// Pochette (JPEG ou PNG) rangée dans l'étiquette d'un MP3 : celle de face si elle est indiquée, sinon la première. À lire avant
/// de couper le fichier (`cut_mp3` retire l'étiquette). Avant, l'import l'effaçait sans rien dire.
pub fn read_mp3_cover(mp3: &[u8]) -> Option<Vec<u8>> {
    let mut found: Option<(bool, Vec<u8>)> = None;
    id3_frames(mp3, |id, body| {
        // Encodage de la description, format (texte terminé par un zéro ; 3 lettres en v2.2), genre d'image, description, image.
        let kind = match id {
            b"APIC" => body.iter().skip(1).position(|&b| b == 0).map(|n| n + 2),
            b"PIC" => Some(4),
            _ => None,
        };
        let Some(kind) = kind.filter(|&k| k < body.len()) else { return };
        // Début de l'image cherché juste après la description (terminée par un ou deux zéros selon l'encodage).
        let rest = &body[kind + 1..];
        let text_end = if matches!(body[0], 1 | 2) {
            rest.chunks_exact(2).position(|c| c == [0, 0]).map(|n| n * 2 + 2)
        } else {
            rest.iter().position(|&b| b == 0).map(|n| n + 1)
        };
        let Some(image) = text_end.map(|n| &rest[n..]).filter(|i| i.starts_with(JPEG) || i.starts_with(PNG)) else { return };
        let front = body[kind] == 3;
        if found.as_ref().is_none_or(|(was_front, _)| front && !was_front) {
            found = Some((front, image.to_vec()));
        }
    });
    found.map(|(_, image)| image)
}

/// Lit chaque champ de l'étiquette ID3v2 (nom, contenu) : v2.2 à v2.4, « désynchronisée » ou non. Champs compressés ou
/// chiffrés (rares) : sautés.
fn id3_frames(mp3: &[u8], mut each: impl FnMut(&[u8], &[u8])) {
    let end = id3_len(mp3).min(mp3.len());
    if end == 0 {
        return;
    }
    let (version, flags) = (mp3[3], mp3[5]);
    let safe = |raw: &[u8]| raw.iter().fold(0usize, |acc, b| (acc << 7) | (*b as usize & 0x7F));
    let plain = |raw: &[u8]| raw.iter().fold(0usize, |acc, b| (acc << 8) | *b as usize);
    let all = flags & 0x80 != 0;
    let whole = if all && version < 4 { Some(resync(&mp3[10..end])) } else { None };
    let tag = whole.as_deref().unwrap_or(&mp3[10..end]);
    let mut at = match tag.get(..4) {
        // En-tête facultatif : sa taille ne se compte pas elle-même en v2.3, mais si en v2.4.
        Some(raw) if flags & 0x40 != 0 && version == 3 => 4 + plain(raw),
        Some(raw) if flags & 0x40 != 0 && version >= 4 => safe(raw),
        _ => 0,
    };
    let (name, head) = if version < 3 { (3, 6) } else { (4, 10) };
    while let Some(h) = tag.get(at..at + head).filter(|h| h[0] != 0) {
        let len = if version >= 4 { safe(&h[4..8]) } else { plain(&h[name..2 * name]) };
        let start = at + head;
        let Some(mut body) = tag.get(start..start + len) else { break };
        at = start + len;
        let format = if version < 3 { 0 } else { h[9] };
        if version == 3 && format & 0xC0 != 0 || version >= 4 && format & 0x0C != 0 {
            continue;
        }
        if version >= 4 && format & 1 != 0 {
            body = body.get(4..).unwrap_or(&[]); // taille réelle, répétée devant le contenu
        }
        if version >= 4 && (all || format & 2 != 0) {
            each(&h[..name], &resync(body));
        } else {
            each(&h[..name], body);
        }
    }
}

/// Retire les zéros ajoutés après chaque 0xFF par une étiquette « désynchronisée ».
fn resync(data: &[u8]) -> Vec<u8> {
    let mut after_ff = false;
    data.iter().copied().filter(|&b| {
        let added = after_ff && b == 0;
        after_ff = b == 0xFF;
        !added
    }).collect()
}

fn decode_text(body: &[u8]) -> Option<String> {
    let (enc, rest) = body.split_first()?;
    let text = match enc {
        1 | 2 => {
            let (le, data) = match rest {
                [0xFF, 0xFE, d @ ..] => (true, d),
                [0xFE, 0xFF, d @ ..] => (false, d),
                d => (*enc == 1, d),
            };
            let units: Vec<u16> = data.chunks_exact(2).map(|c| if le { u16::from_le_bytes([c[0], c[1]]) } else { u16::from_be_bytes([c[0], c[1]]) }).collect();
            String::from_utf16_lossy(&units)
        }
        3 => String::from_utf8_lossy(rest).into_owned(),
        _ => rest.iter().map(|&b| b as char).collect(),
    };
    let t = text.trim_matches(char::from(0)).trim().to_owned();
    (!t.is_empty()).then_some(t)
}

/// Une trame MPEG audio : longueur en octets, échantillons, fréquence, et de quoi reconnaître les suivantes.
#[derive(Clone, Copy)]
struct MpegFrame {
    len: usize,
    samples: u64,
    rate: u64,
    /// Version, couche et fréquence : les mêmes pour toutes les trames d'un fichier (évite les faux débuts de trame).
    kind: u16,
    /// Taille des infos de côté (position d'un en-tête Xing / Info dans la première trame).
    side: usize,
}

fn mpeg_frame(h: &[u8]) -> Option<MpegFrame> {
    let [a, b, c, d] = *h.get(..4)? else { return None };
    if a != 0xFF || b & 0xE0 != 0xE0 {
        return None;
    }
    let version = (b >> 3) & 3; // 0 : MPEG 2.5, 2 : MPEG 2, 3 : MPEG 1
    let layer = (b >> 1) & 3; // 1 : couche III, 2 : II, 3 : I
    let (bi, si) = ((c >> 4) as usize, ((c >> 2) & 3) as usize);
    if version == 1 || layer == 0 || bi == 0 || bi == 15 || si == 3 {
        return None;
    }
    let v1 = version == 3;
    const B: [[u16; 14]; 5] = [
        [32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448], // MPEG 1, couche I
        [32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384],    // MPEG 1, couche II
        [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320],     // MPEG 1, couche III
        [32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256],    // MPEG 2 / 2.5, couche I
        [8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160],         // MPEG 2 / 2.5, couches II et III
    ];
    let row = match (v1, layer) {
        (true, 3) => 0,
        (true, 2) => 1,
        (true, _) => 2,
        (false, 3) => 3,
        _ => 4,
    };
    let bitrate = B[row][bi - 1] as usize * 1000;
    let rate = [44100, 48000, 32000][si] >> if v1 { 0 } else if version == 2 { 1 } else { 2 };
    let pad = ((c >> 1) & 1) as usize;
    let (len, samples) = match layer {
        3 => ((12 * bitrate / rate + pad) * 4, 384),
        2 => (144 * bitrate / rate + pad, 1152),
        _ if v1 => (144 * bitrate / rate + pad, 1152),
        _ => (72 * bitrate / rate + pad, 576),
    };
    let mono = d >> 6 == 3;
    let side = match (v1, mono) {
        (true, true) => 17,
        (true, false) => 32,
        (false, true) => 9,
        (false, false) => 17,
    };
    Some(MpegFrame { len, samples, rate: rate as u64, kind: u16::from(b & 0xFE) << 8 | u16::from(c & 0x0C), side })
}

/// Vraie trame à `at` : son en-tête est valable et la trame suivante (s'il y en a une) est du même genre.
fn frame_at(data: &[u8], at: usize, kind: Option<u16>) -> Option<MpegFrame> {
    let f = mpeg_frame(data.get(at..)?)?;
    if kind.is_some_and(|k| k != f.kind) || at + f.len > data.len() {
        return None;
    }
    match data.get(at + f.len..at + f.len + 4) {
        Some(next) if kind.is_none() => mpeg_frame(next).filter(|n| n.kind == f.kind).map(|_| f),
        _ => Some(f),
    }
}

/// Garde de `start_ms` à `end_ms` (`None` : jusqu'à la fin) d'un MP3. Coupé entre deux trames entières : aucun bout de
/// trame, ni étiquette (ID3, APE), ni en-tête Xing / Info (il donnerait l'ancienne durée) ne reste. `None` si le fichier
/// n'a pas de son MPEG lisible ou si rien ne reste.
pub fn cut_mp3(mp3: &[u8], start_ms: u64, end_ms: Option<u64>) -> Option<Vec<u8>> {
    let mut at = audio_start(mp3);
    // Première vraie trame (des octets parasites peuvent précéder).
    let first = loop {
        if at + 4 > mp3.len() {
            return None;
        }
        if let Some(f) = frame_at(mp3, at, None) {
            break f;
        }
        at += 1;
    };
    // En-tête Xing / Info (LAME) ou VBRI : une trame sans son qui décrit l'ancien fichier entier.
    let head = &mp3[at..at + first.len];
    let info = [4 + first.side, 36].iter().any(|&o| matches!(head.get(o..o + 4), Some(b"Xing" | b"Info" | b"VBRI")));
    if info {
        at += first.len;
    }
    let mut out = Vec::new();
    let (mut count, mut bitrates) = (0u32, std::collections::BTreeSet::new());
    let mut elapsed = 0u64; // échantillons déjà passés
    while at + 4 <= mp3.len() {
        let Some(f) = frame_at(mp3, at, Some(first.kind)) else {
            // Étiquette de fin (ID3v1 « TAG », APE…) ou octets abîmés : on cherche la trame suivante, sinon c'est fini.
            match (at + 1..mp3.len().saturating_sub(3)).find(|&i| frame_at(mp3, i, None).is_some_and(|f| f.kind == first.kind)) {
                Some(next) if !mp3[at..].starts_with(b"TAG") && !mp3[at..].starts_with(b"APETAGEX") => {
                    at = next;
                    continue;
                }
                _ => break,
            }
        };
        let ms = elapsed * 1000 / f.rate;
        if end_ms.is_some_and(|end| ms >= end) {
            break;
        }
        if ms >= start_ms {
            out.extend_from_slice(&mp3[at..at + f.len]);
            count += 1;
            bitrates.insert(mp3[at + 2] >> 4);
        }
        elapsed += f.samples;
        at += f.len;
    }
    if out.is_empty() {
        return None;
    }
    Some(match info_frame(&out, count, bitrates.len() > 1) {
        Some(mut head) => {
            head.extend_from_slice(&out);
            head
        }
        None => out,
    })
}

/// Nouvel en-tête Xing (débit variable) ou Info (constant) : nombre de trames et taille du son coupé, pour que la durée
/// soit exacte partout (sans lui, celle d'un débit variable est estimée, souvent fausse). Une trame muette, comme LAME.
fn info_frame(audio: &[u8], frames: u32, vbr: bool) -> Option<Vec<u8>> {
    let h = [audio[0], audio[1] | 1, audio[2], audio[3]]; // sans somme de contrôle (CRC)
    let f = mpeg_frame(&h)?;
    if f.len < 4 + f.side + 16 {
        return None; // trame trop petite pour l'en-tête (très bas débit) : on s'en passe
    }
    let mut out = vec![0u8; f.len];
    out[..4].copy_from_slice(&h);
    let at = 4 + f.side;
    out[at..at + 4].copy_from_slice(if vbr { b"Xing" } else { b"Info" });
    out[at + 4..at + 8].copy_from_slice(&3u32.to_be_bytes()); // champs présents : trames et octets
    out[at + 8..at + 12].copy_from_slice(&frames.to_be_bytes());
    out[at + 12..at + 16].copy_from_slice(&((f.len + audio.len()) as u32).to_be_bytes());
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Envoi lent mais qui avance : jamais coupé, même bien plus long que la limite ; à l'arrêt : abandonné.
    #[tokio::test]
    async fn only_a_stalled_upload_is_given_up() {
        let limit = Duration::from_millis(400);
        let moved = Mutex::new(Instant::now());
        let slow = async {
            for _ in 0..12 {
                tokio::time::sleep(Duration::from_millis(100)).await;
                *moved.lock().unwrap() = Instant::now();
            }
            Ok(7)
        };
        assert_eq!(unless_stalled(slow, &moved, limit).await.unwrap(), 7);
        let dead = std::future::pending::<Result<()>>();
        assert!(matches!(unless_stalled(dead, &moved, limit).await, Err(DeezerError::Unreachable)));
    }

    /// Envoi par morceaux : le serveur reçoit le même corps, avec sa taille, et la progression va jusqu'au bout.
    #[tokio::test(flavor = "multi_thread")]
    async fn a_body_sent_in_pieces_arrives_whole_with_its_progress() {
        use std::io::{Read, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/", listener.local_addr().unwrap());
        let body: Vec<u8> = (0..200_000u32).map(|i| (i % 251) as u8).collect();
        let wanted = body.clone();
        let server = std::thread::spawn(move || {
            let (mut socket, _) = listener.accept().unwrap();
            let (mut got, mut buf) = (Vec::new(), [0u8; 8192]);
            let head = loop {
                let n = socket.read(&mut buf).unwrap();
                got.extend_from_slice(&buf[..n]);
                if let Some(at) = got.windows(4).position(|w| w == b"\r\n\r\n") {
                    break at + 4;
                }
            };
            while got.len() < head + wanted.len() {
                let n = socket.read(&mut buf).unwrap();
                assert!(n > 0, "corps coupé");
                got.extend_from_slice(&buf[..n]);
            }
            socket.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}").unwrap();
            let headers = String::from_utf8_lossy(&got[..head]).to_lowercase();
            assert!(headers.contains("content-length: 200000") && !headers.contains("chunked"), "{headers}");
            assert!(got[head..] == wanted[..]);
        });
        let steps = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let seen = steps.clone();
        let total = body.len();
        let stream = in_pieces(body, move |sent, total| seen.lock().unwrap().push((sent, total)));
        let answer = reqwest::Client::new()
            .post(url)
            .header(reqwest::header::CONTENT_LENGTH, total)
            .body(reqwest::Body::wrap_stream(stream))
            .send()
            .await
            .unwrap();
        assert!(answer.status().is_success());
        server.join().unwrap();
        assert_eq!(*steps.lock().unwrap(), [(65_536, 200_000), (131_072, 200_000), (196_608, 200_000), (200_000, 200_000)]);
    }


    /// MP3 factice : MPEG 1 couche III, 128 kbit/s, 44,1 kHz (trames de 417 octets, 1152 échantillons ≈ 26,1 ms),
    /// numérotées dans leur 5e octet.
    fn fake_mp3(frames: usize, xing: bool) -> Vec<u8> {
        let mut out = tag_mp3(b"", "Titre", "", "", None);
        let mut frame = |n: u8, xing: bool| {
            let mut f = vec![0u8; 417];
            f[..4].copy_from_slice(&[0xFF, 0xFB, 0x90, 0x00]);
            f[4] = n;
            if xing {
                f[36..40].copy_from_slice(b"Info");
            }
            out.extend_from_slice(&f);
        };
        if xing {
            frame(255, true);
        }
        for n in 0..frames {
            frame(n as u8, false);
        }
        out.extend_from_slice(b"TAG");
        out.extend_from_slice(&[0u8; 125]);
        out
    }

    #[test]
    fn cut_keeps_whole_frames_of_the_chosen_part_only() {
        let mp3 = fake_mp3(100, true);
        let cut = cut_mp3(&mp3, 1000, Some(2000)).unwrap();
        // Nouvel en-tête Info (1re trame, muette), puis les trames qui commencent entre 1 s et 2 s : n° 39 (1018 ms)
        // à 76 (1985 ms).
        assert_eq!(cut.len(), 39 * 417, "trames entières seulement");
        let (info, audio) = cut.split_at(417);
        assert_eq!(&info[36..40], b"Info");
        assert_eq!(info[44..48], 38u32.to_be_bytes(), "nombre de trames du son coupé");
        assert_eq!(info[48..52], (39u32 * 417).to_be_bytes(), "taille du fichier coupé");
        let numbers: Vec<u8> = audio.chunks(417).map(|f| f[4]).collect();
        assert_eq!(numbers, (39..=76).collect::<Vec<u8>>());
        assert!(audio.chunks(417).all(|f| f[..4] == [0xFF, 0xFB, 0x90, 0x00]));
        assert_eq!(cut.windows(4).filter(|w| w == b"Info").count(), 1, "l'ancien en-tête est retiré");
        assert!(!cut.windows(3).any(|w| w == b"TAG" || w == b"ID3"));
        // Jusqu'à la fin : toutes les trames depuis le début choisi, sans l'étiquette de fin.
        assert_eq!(cut_mp3(&mp3, 0, None).unwrap().len(), 101 * 417);
        assert_eq!(cut_mp3(&fake_mp3(10, false), 0, None).unwrap().len(), 11 * 417);
        // Rien de lisible, ou rien dans la partie choisie.
        assert!(cut_mp3(b"pas un mp3", 0, None).is_none());
        assert!(is_mp3(&mp3) && !is_mp3(b"RIFF....WAVEfmt ") && !is_mp3(b"    ftypM4A "));
        assert!(cut_mp3(&mp3, 10_000, None).is_none());
    }

    #[test]
    fn tags_replace_the_old_ones_and_are_read_back() {
        // Ancienne étiquette (à retirer), puis le son.
        let old = tag_mp3(b"\xFF\xFBson", "Ancien", "Vieux", "", None);
        let jpeg = [0xFF, 0xD8, 0xFF, 0xD9];
        let out = tag_mp3(&old, "Mon titre é 🎵", "Moi", "Mes MP3", Some(&jpeg));
        assert!(out.ends_with(b"\xFF\xFBson"), "le son reste intact");
        assert_eq!(out.windows(4).filter(|w| w == b"TIT2").count(), 1, "une seule étiquette");
        assert!(out.windows(10).any(|w| w == b"image/jpeg"));
        assert_eq!(read_mp3_tags(&out), (Some("Mon titre é 🎵".into()), Some("Moi".into()), Some("Mes MP3".into())));
        assert_eq!(read_mp3_tags(b"\xFF\xFBson"), (None, None, None));
    }

    /// Pochette du fichier retrouvée dans chaque version d'étiquette, et gardée à l'envoi, même si le son est coupé.
    #[test]
    fn the_cover_inside_the_file_is_kept() {
        let jpeg: &[u8] = &[0xFF, 0xD8, 0xFF, 0x00, 0xE0, 1, 2];
        let png: &[u8] = b"\x89PNG\r\n\x1a\nimage";
        for image in [jpeg, png] {
            let file = tag_mp3(&fake_mp3(100, false), "Titre", "", "", Some(image));
            assert_eq!(read_mp3_cover(&file).as_deref(), Some(image));
            assert!(read_mp3_cover(&cut_mp3(&file, 1000, None).unwrap()).is_none(), "à lire avant de couper");
        }
        let tag = |version: u8, flags: u8, content: &[u8]| {
            let n = content.len();
            [b"ID3".as_slice(), &[version, 0, flags, 0, 0, (n >> 7) as u8 & 0x7F, n as u8 & 0x7F], content, b"\xFF\xFBson"].concat()
        };
        let field = |head: &[u8], body: &[u8]| [head, body].concat();
        // v2.2 : noms de 3 lettres, tailles sur 3 octets.
        let body = [&[0u8], b"JPG".as_slice(), &[3], b"face\0", jpeg].concat();
        assert_eq!(read_mp3_cover(&tag(2, 0, &field(&[b'P', b'I', b'C', 0, 0, body.len() as u8], &body))).as_deref(), Some(jpeg));
        let old = [field(b"TT2\0\0\x06", b"\0Titre"), field(b"TP1\0\0\x04", b"\0Moi"), field(b"TAL\0\0\x07", b"\0Disque")].concat();
        assert_eq!(read_mp3_tags(&tag(2, 0, &old)), (Some("Titre".into()), Some("Moi".into()), Some("Disque".into())));
        // v2.4 désynchronisée, description en UTF-16, taille répétée devant ; et une image du dos avant celle de face.
        let picture = |kind: u8, image: &[u8]| [&[1u8], b"image/jpeg\0".as_slice(), &[kind, 0xFF, 0xFE, b'a', 0, 0, 0], image].concat();
        let unsync = |data: &[u8]| data.iter().flat_map(|&b| if b == 0xFF { vec![b, 0] } else { vec![b] }).collect::<Vec<u8>>();
        let frames: Vec<u8> = [picture(4, &[0xFF, 0xD8, 0xFF, 9]), picture(3, jpeg)].iter().flat_map(|p| {
            let body = [&[0, 0, 0, p.len() as u8], unsync(p).as_slice()].concat();
            field(&[b'A', b'P', b'I', b'C', 0, 0, 0, body.len() as u8, 0, 3], &body)
        }).collect();
        assert_eq!(read_mp3_cover(&tag(4, 0x80, &frames)).as_deref(), Some(jpeg));
        // v2.3 désynchronisée en entier, avec un en-tête facultatif.
        let p = picture(0, jpeg);
        let whole = [&[0, 0, 0, 6, 0, 0, 0, 0, 0, 0], field(&[b'A', b'P', b'I', b'C', 0, 0, 0, p.len() as u8, 0, 0], &p).as_slice()].concat();
        assert_eq!(read_mp3_cover(&tag(3, 0xC0, &unsync(&whole))).as_deref(), Some(jpeg));
        // Lien vers une image, étiquette coupée, pas d'étiquette : aucune pochette, aucun plantage.
        let link = [&[0u8], b"-->\0".as_slice(), &[3, 0], b"http://x"].concat();
        assert!(read_mp3_cover(&tag(3, 0, &field(&[b'A', b'P', b'I', b'C', 0, 0, 0, link.len() as u8, 0, 0], &link))).is_none());
        let full = tag_mp3(b"son", "Titre", "", "", Some(jpeg));
        (0..full.len()).for_each(|n| { read_mp3_cover(&full[..n]); });
        assert!(read_mp3_cover(b"\xFF\xFBson").is_none());
    }

    /// Fichier étiqueté par plusieurs logiciels : aucune ancienne étiquette ne part, ni au début ni à la fin, et le son est entier.
    #[test]
    fn every_old_tag_is_removed_and_the_sound_is_kept() {
        let sound: Vec<u8> = (0..20u8).flat_map(|n| { let mut f = vec![n; 417]; f[..4].copy_from_slice(&[0xFF, 0xFB, 0x90, 0]); f }).collect();
        let ape = |header: bool| {
            let mark = |head: bool| {
                let flags = (u32::from(header) << 31) | (u32::from(head) << 29);
                [b"APETAGEX".as_slice(), &2000u32.to_le_bytes(), &42u32.to_le_bytes(), &1u32.to_le_bytes(), &flags.to_le_bytes(), &[0; 8]].concat()
            };
            [if header { mark(true) } else { vec![] }, b"Vieux nom.".to_vec(), mark(false)].concat()
        };
        let v1 = [b"TAG".as_slice(), &[b'v'; 125]].concat();
        let twice = tag_mp3(b"", "Un", "", "", None).into_iter().chain(tag_mp3(b"", "Deux", "", "", None)).collect::<Vec<u8>>();
        for tail in [vec![], v1.clone(), ape(false), ape(true), [ape(true), v1].concat()] {
            let file = [twice.as_slice(), &sound, &tail].concat();
            assert!(is_mp3(&file));
            let out = tag_mp3(&file, "Neuf", "", "", None);
            assert!(out.ends_with(&sound), "son entier, rien derrière");
            assert_eq!(out.windows(3).filter(|w| w == b"ID3").count(), 1);
            assert_eq!(read_mp3_tags(&out).0.as_deref(), Some("Neuf"));
            assert_eq!(cut_mp3(&file, 0, None).unwrap().len(), sound.len() + 417, "coupe : son et nouvel en-tête");
        }
        // Tailles fausses : rien n'est coupé dans le son, aucun plantage.
        let mut broken = [sound.as_slice(), &ape(false)].concat();
        let size = broken.len() - 20;
        broken[size..size + 4].copy_from_slice(&u32::MAX.to_le_bytes());
        assert!(tag_mp3(&broken, "Neuf", "", "", None).ends_with(&broken));
        assert_eq!(audio_start(b"ID3\x03\0\0\x7F\x7F\x7F\x7F"), 10);
    }

    #[test]
    fn id3_length_counts_header_and_footer() {
        let t = tag_mp3(b"x", "a", "", "", None);
        assert_eq!(id3_len(&t), t.len() - 1);
    }
}
