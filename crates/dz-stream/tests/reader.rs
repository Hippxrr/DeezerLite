use std::io::{Read, Seek, SeekFrom, Write};
use std::net::TcpListener;
use std::sync::Arc;
use std::time::Duration;

use dz_stream::{ChunkDecryptor, Passthrough, StreamReader, CHUNK};
use symphonia::core::io::MediaSource;

/// Serveur HTTP minimal : attend 300 ms avant d'envoyer les en-têtes (comme un CDN lent).
fn serve(body: Vec<u8>) -> String {
    let l = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = l.local_addr().unwrap();
    std::thread::spawn(move || {
        let (mut s, _) = l.accept().unwrap();
        let mut buf = [0u8; 1024];
        let _ = s.read(&mut buf);
        std::thread::sleep(Duration::from_millis(300));
        let head = format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", body.len());
        s.write_all(head.as_bytes()).unwrap();
        for part in body.chunks(1500) {
            s.write_all(part).unwrap();
            std::thread::sleep(Duration::from_millis(5));
        }
    });
    format!("http://{addr}/t.mp3")
}

/// Faux déchiffreur qui dépend du numéro de bloc. Avant, il l'ignorait : un mauvais numéro après une reprise ou un saut
/// passait inaperçu dans les tests.
struct Xor;
impl ChunkDecryptor for Xor {
    fn decrypt_chunk(&self, i: u64, c: &mut [u8]) {
        c.iter_mut().for_each(|b| *b ^= 0xFF ^ i as u8);
    }
}

/// Octet attendu à la position `pos` après `Xor` (blocs complets seulement).
fn xored(pos: usize, b: u8) -> u8 {
    b ^ 0xFF ^ (pos / CHUNK) as u8
}

fn data() -> Vec<u8> {
    (0..10_000u32).map(|i| (i % 251) as u8).collect()
}

#[test]
fn reports_seekable_only_once_headers_arrive_and_reads_everything() {
    let rt = tokio::runtime::Runtime::new().unwrap();
    let url = serve(data());
    let mut r = StreamReader::spawn(rt.handle(), reqwest::Client::new(), url, Arc::new(Passthrough));

    // Appelé immédiatement, avant les en-têtes : doit attendre, pas répondre « non seekable ».
    assert!(r.is_seekable());
    assert_eq!(r.byte_len(), Some(10_000));

    let mut out = Vec::new();
    r.read_to_end(&mut out).unwrap();
    assert_eq!(out, data());

    // Seek arrière puis relecture.
    r.seek(SeekFrom::Start(1234)).unwrap();
    let mut b = [0u8; 4];
    r.read_exact(&mut b).unwrap();
    assert_eq!(b.to_vec(), data()[1234..1238].to_vec());
    assert_eq!(r.seek(SeekFrom::End(-10)).unwrap(), 9_990);
}

#[test]
fn decrypts_full_chunks_only() {
    let rt = tokio::runtime::Runtime::new().unwrap();
    let url = serve(data());
    let mut r = StreamReader::spawn(rt.handle(), reqwest::Client::new(), url, Arc::new(Xor));
    let mut out = Vec::new();
    r.read_to_end(&mut out).unwrap();
    let full = 10_000 / CHUNK * CHUNK;
    assert!(out[..full].iter().zip(data()).enumerate().all(|(i, (a, b))| *a == xored(i, b)));
    assert_eq!(&out[full..], &data()[full..]); // dernier bloc partiel laissé tel quel
}

/// Serveur qui coupe la connexion au milieu du titre, puis accepte la reprise (`Range`) sur une seconde connexion.
fn serve_with_cut(body: Vec<u8>, cut_at: usize) -> (String, std::sync::mpsc::Receiver<String>) {
    let l = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = l.local_addr().unwrap();
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        {
            let (mut s, _) = l.accept().unwrap();
            let mut buf = [0u8; 1024];
            let _ = s.read(&mut buf);
            let head = format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", body.len());
            s.write_all(head.as_bytes()).unwrap();
            s.write_all(&body[..cut_at]).unwrap();
            let _ = s.flush();
        } // connexion fermée avant la fin annoncée
        let (mut s, _) = l.accept().unwrap();
        let mut buf = [0u8; 2048];
        let n = s.read(&mut buf).unwrap();
        let req = String::from_utf8_lossy(&buf[..n]).to_string();
        let range = req.lines().find_map(|l| l.to_ascii_lowercase().strip_prefix("range: bytes=").map(|r| r.trim_end_matches('-').to_string())).unwrap_or_default();
        let _ = tx.send(range.clone());
        let from: usize = range.parse().unwrap();
        let head = format!("HTTP/1.1 206 Partial Content\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", body.len() - from);
        s.write_all(head.as_bytes()).unwrap();
        s.write_all(&body[from..]).unwrap();
    });
    (format!("http://{addr}/t.flac"), rx)
}

#[test]
fn network_cut_resumes_where_it_stopped_and_keeps_decrypting_the_right_blocks() {
    let rt = tokio::runtime::Runtime::new().unwrap();
    let body: Vec<u8> = (0..20_000u32).map(|i| (i % 253) as u8).collect();
    let (url, ranges) = serve_with_cut(body.clone(), 5_000);
    let mut r = StreamReader::spawn(rt.handle(), reqwest::Client::new(), url, Arc::new(Xor));
    let mut out = Vec::new();
    r.read_to_end(&mut out).unwrap();
    // Reprise au dernier bloc complet reçu (4096), pas au début.
    assert_eq!(ranges.recv_timeout(Duration::from_secs(5)).unwrap(), "4096");
    assert_eq!(out.len(), body.len(), "titre complet malgré la coupure");
    let full = body.len() / CHUNK * CHUNK;
    assert!(out[..full].iter().zip(&body).enumerate().all(|(i, (a, b))| *a == xored(i, *b)), "chaque bloc déchiffré avec le bon numéro");
    assert_eq!(&out[full..], &body[full..]);
}

/// Serveur qui envoie les en-têtes (ou pas) puis un début de titre, et reste muet ensuite (réseau figé).
fn serve_stalled(send_headers: bool) -> String {
    let l = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = l.local_addr().unwrap();
    std::thread::spawn(move || {
        let (mut s, _) = l.accept().unwrap();
        let mut buf = [0u8; 1024];
        let _ = s.read(&mut buf);
        if send_headers {
            let _ = s.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 100000\r\nConnection: close\r\n\r\n");
            let _ = s.write_all(&[7u8; 3000]);
            let _ = s.flush();
        }
        std::thread::sleep(Duration::from_secs(60));
    });
    format!("http://{addr}/t.mp3")
}

#[test]
fn cancel_unblocks_a_read_stuck_on_a_frozen_network() {
    let rt = tokio::runtime::Runtime::new().unwrap();
    let mut r = StreamReader::spawn(rt.handle(), reqwest::Client::new(), serve_stalled(true), Arc::new(Passthrough));
    let cancel = r.cancel_handle();
    let t = std::thread::spawn(move || {
        let mut b = vec![0u8; 50_000];
        let start = std::time::Instant::now();
        let res = r.read_exact(&mut b);
        (res, start.elapsed())
    });
    std::thread::sleep(Duration::from_millis(400));
    cancel.cancel();
    let (res, took) = t.join().unwrap();
    let err = res.expect_err("la lecture doit échouer une fois annulée");
    assert!(err.to_string().contains(dz_stream::CANCELLED), "{err}");
    assert!(took < Duration::from_secs(3), "rendu la main en {took:?}");
}

#[test]
fn cancel_unblocks_the_wait_for_headers() {
    let rt = tokio::runtime::Runtime::new().unwrap();
    let r = StreamReader::spawn(rt.handle(), reqwest::Client::new(), serve_stalled(false), Arc::new(Passthrough));
    let cancel = r.cancel_handle();
    let t = std::thread::spawn(move || {
        let start = std::time::Instant::now();
        let _ = r.is_seekable();
        start.elapsed()
    });
    std::thread::sleep(Duration::from_millis(300));
    cancel.cancel();
    assert!(t.join().unwrap() < Duration::from_secs(3));
}

#[test]
fn cancel_after_drop_is_harmless() {
    let rt = tokio::runtime::Runtime::new().unwrap();
    let r = StreamReader::spawn(rt.handle(), reqwest::Client::new(), serve_stalled(true), Arc::new(Passthrough));
    let cancel = r.cancel_handle();
    drop(r);
    cancel.cancel();
    cancel.clone().cancel();
}

/// Serveur qui coupe au milieu, puis ignore la demande de reprise (`Range`) et renvoie tout le fichier (réponse 200).
fn serve_with_cut_ignoring_range(body: Vec<u8>, cut_at: usize) -> String {
    let l = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = l.local_addr().unwrap();
    std::thread::spawn(move || {
        {
            let (mut s, _) = l.accept().unwrap();
            let mut buf = [0u8; 1024];
            let _ = s.read(&mut buf);
            let head = format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", body.len());
            s.write_all(head.as_bytes()).unwrap();
            s.write_all(&body[..cut_at]).unwrap();
            let _ = s.flush();
        }
        let (mut s, _) = l.accept().unwrap();
        let mut buf = [0u8; 2048];
        let _ = s.read(&mut buf);
        let head = format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", body.len());
        s.write_all(head.as_bytes()).unwrap();
        for part in body.chunks(1000) {
            s.write_all(part).unwrap();
        }
    });
    format!("http://{addr}/t.mp3")
}

#[test]
fn network_cut_resumes_even_when_the_server_ignores_range() {
    let rt = tokio::runtime::Runtime::new().unwrap();
    let body: Vec<u8> = (0..20_000u32).map(|i| (i % 249) as u8).collect();
    let url = serve_with_cut_ignoring_range(body.clone(), 5_000);
    let mut r = StreamReader::spawn(rt.handle(), reqwest::Client::new(), url, Arc::new(Xor));
    let mut out = Vec::new();
    r.read_to_end(&mut out).expect("titre complet malgré un serveur qui ignore la reprise");
    assert_eq!(out.len(), body.len());
    let full = body.len() / CHUNK * CHUNK;
    assert!(out[..full].iter().zip(&body).enumerate().all(|(i, (a, b))| *a == xored(i, *b)), "chaque bloc déchiffré avec le bon numéro");
    assert_eq!(&out[full..], &body[full..]);
}

/// Serveur lent (environ 400 Ko/s) qui sert chaque connexion dans son propre fil, avec ou sans prise en charge de `Range`.
/// Renvoie l'adresse et la liste des débuts de requête reçus.
/// `fail_once` : la première requête partielle dont le début lui convient reçoit un 503 (serveur momentanément indisponible).
fn serve_slow(body: Vec<u8>, honor_range: bool, fail_once: fn(usize) -> bool) -> (String, Arc<std::sync::Mutex<Vec<u64>>>) {
    let l = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = l.local_addr().unwrap();
    let starts = Arc::new(std::sync::Mutex::new(Vec::new()));
    let seen = starts.clone();
    let body = Arc::new(body);
    let failed = Arc::new(std::sync::atomic::AtomicBool::new(false));
    std::thread::spawn(move || {
        for s in l.incoming().flatten() {
            let body = body.clone();
            let seen = seen.clone();
            let failed = failed.clone();
            std::thread::spawn(move || {
                let mut s = s;
                let mut buf = [0u8; 2048];
                let n = s.read(&mut buf).unwrap_or(0);
                let req = String::from_utf8_lossy(&buf[..n]).to_ascii_lowercase();
                let from = req
                    .lines()
                    .find_map(|l| l.strip_prefix("range: bytes=").map(|r| r.trim_end_matches('-').trim().parse::<usize>().unwrap_or(0)))
                    .filter(|_| honor_range)
                    .unwrap_or(0);
                seen.lock().unwrap().push(from as u64);
                if from > 0 && fail_once(from) && !failed.swap(true, std::sync::atomic::Ordering::SeqCst) {
                    let _ = s.write_all(b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                    return;
                }
                let head = if from > 0 {
                    format!(
                        "HTTP/1.1 206 Partial Content\r\nContent-Length: {}\r\nContent-Range: bytes {}-{}/{}\r\nConnection: close\r\n\r\n",
                        body.len() - from, from, body.len() - 1, body.len()
                    )
                } else {
                    format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", body.len())
                };
                if s.write_all(head.as_bytes()).is_err() {
                    return;
                }
                for part in body[from..].chunks(8 * 1024) {
                    if s.write_all(part).is_err() {
                        return; // connexion fermée par le lecteur (saut ailleurs, fin)
                    }
                    std::thread::sleep(Duration::from_millis(20));
                }
            });
        }
    });
    (format!("http://{addr}/t.flac"), starts)
}

fn big_body() -> Vec<u8> {
    (0..3_000_000u32).map(|i| (i.wrapping_mul(7) % 253) as u8).collect()
}

#[test]
fn far_seek_restarts_the_download_there_and_fills_the_gap_afterwards() {
    let rt = tokio::runtime::Runtime::new().unwrap();
    let body = big_body();
    let (url, starts) = serve_slow(body.clone(), true, |_| false);
    let mut r = StreamReader::spawn(rt.handle(), reqwest::Client::new(), url, Arc::new(Xor));
    assert!(r.is_seekable());

    // Saut à 90 % : au rythme du serveur, il faudrait ~7 s pour y arriver dans l'ordre.
    let target = 2_700_001u64;
    let t = std::time::Instant::now();
    r.seek(SeekFrom::Start(target)).unwrap();
    let mut b = [0u8; 64];
    r.read_exact(&mut b).unwrap();
    assert!(t.elapsed() < Duration::from_secs(2), "saut servi en {:?}", t.elapsed());
    let at = target as usize;
    let expect: Vec<u8> = (at..at + 64).map(|i| if i / CHUNK < body.len() / CHUNK { xored(i, body[i]) } else { body[i] }).collect();
    assert_eq!(b.to_vec(), expect, "bon déchiffrement après le saut (numéro de bloc recalculé)");
    let requested = starts.lock().unwrap().clone();
    assert!(requested.contains(&(target / CHUNK as u64 * CHUNK as u64)), "relancé au bloc du saut : {requested:?}");

    // Puis tout le titre, depuis le début : le trou laissé avant le saut est comblé.
    r.seek(SeekFrom::Start(0)).unwrap();
    let mut out = Vec::new();
    r.read_to_end(&mut out).unwrap();
    assert_eq!(out.len(), body.len());
    let full = body.len() / CHUNK * CHUNK;
    assert!(out[..full].iter().zip(&body).enumerate().all(|(i, (a, b))| *a == xored(i, *b)));
    assert_eq!(&out[full..], &body[full..]);
}

/// Épisode de podcast repris loin : les longues minutes sautées ne sont pas téléchargées, sauf si le lecteur y revient,
/// même quand le serveur est momentanément indisponible à ce moment-là.
#[test]
fn a_long_skipped_start_is_only_downloaded_if_asked() {
    let rt = tokio::runtime::Runtime::new().unwrap();
    let body: Vec<u8> = (0..24 * 1024 * 1024u32).map(|i| (i.wrapping_mul(7) % 253) as u8).collect();
    let (url, starts) = serve_slow(body.clone(), true, |from| from < 20_000_000);
    let mut r = StreamReader::spawn(rt.handle(), reqwest::Client::new(), url, Arc::new(Passthrough));
    let target = body.len() as u64 - 100 * 1024;
    r.seek(SeekFrom::Start(target)).unwrap();
    let mut out = Vec::new();
    r.read_to_end(&mut out).unwrap();
    assert!(out == body[target as usize..]);
    std::thread::sleep(Duration::from_millis(300));
    assert_eq!(*starts.lock().unwrap(), [0, target], "le début sauté n'est pas redemandé");

    let back = 10_000_001usize;
    r.seek(SeekFrom::Start(back as u64)).unwrap();
    let mut b = [0u8; 5000];
    r.read_exact(&mut b).unwrap();
    assert!(b == body[back..back + 5000]);
}

#[test]
fn far_seek_waits_normally_when_the_server_cannot_resume() {
    let rt = tokio::runtime::Runtime::new().unwrap();
    let body: Vec<u8> = big_body()[..600_000].to_vec();
    let (url, _) = serve_slow(body.clone(), false, |_| false);
    let mut r = StreamReader::spawn(rt.handle(), reqwest::Client::new(), url, Arc::new(Passthrough));
    r.seek(SeekFrom::Start(590_000)).unwrap();
    let mut b = [0u8; 100];
    r.read_exact(&mut b).unwrap();
    assert_eq!(b.to_vec(), body[590_000..590_100].to_vec());
    r.seek(SeekFrom::Start(0)).unwrap();
    let mut out = Vec::new();
    r.read_to_end(&mut out).unwrap();
    assert_eq!(out, body);
}

#[test]
fn far_seek_still_jumps_after_a_passing_server_error() {
    let rt = tokio::runtime::Runtime::new().unwrap();
    let body = big_body();
    let (url, starts) = serve_slow(body.clone(), true, |_| true);
    let mut r = StreamReader::spawn(rt.handle(), reqwest::Client::new(), url, Arc::new(Xor));
    assert!(r.is_seekable());
    // 1er saut : la première requête reçoit un 503, la suivante passe. Avant, ce seul échec faisait attendre le
    // téléchargement dans l'ordre (~7 s) pour ce saut et tous les suivants.
    for target in [2_700_001u64, 1_500_001] {
        let t = std::time::Instant::now();
        r.seek(SeekFrom::Start(target)).unwrap();
        let mut b = [0u8; 64];
        r.read_exact(&mut b).unwrap();
        assert!(t.elapsed() < Duration::from_secs(2), "saut à {target} servi en {:?}", t.elapsed());
        let at = target as usize;
        let expect: Vec<u8> = (at..at + 64).map(|i| xored(i, body[i])).collect();
        assert_eq!(b.to_vec(), expect);
    }
    let requested = starts.lock().unwrap().clone();
    assert!(requested.contains(&(1_500_001 / CHUNK as u64 * CHUNK as u64)), "2e saut relancé là-bas : {requested:?}");
}

/// Serveur qui envoie le titre en plusieurs connexions : la n-ième s'arrête à `ends[n]`, la dernière va jusqu'au bout.
/// `short` : les reprises (206) annoncent une longueur courte et se terminent proprement, sans erreur réseau ; sinon
/// elles annoncent toute la suite et coupent. Renvoie l'octet de départ de chaque requête.
fn serve_in_parts(body: Vec<u8>, ends: Vec<usize>, short: bool) -> (String, std::sync::mpsc::Receiver<usize>) {
    let l = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = l.local_addr().unwrap();
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        for k in 0..=ends.len() {
            let Ok((mut s, _)) = l.accept() else { return };
            let mut buf = [0u8; 2048];
            let n = s.read(&mut buf).unwrap_or(0);
            let req = String::from_utf8_lossy(&buf[..n]).to_ascii_lowercase();
            let from: usize = req.lines().find_map(|l| l.strip_prefix("range: bytes=")).map_or(0, |r| r.trim_end_matches('-').parse().unwrap());
            let _ = tx.send(from);
            let end = ends.get(k).copied().unwrap_or(body.len());
            let (status, len) = match (from, short) {
                (0, _) => ("200 OK", body.len()),
                (_, true) => ("206 Partial Content", end - from),
                (_, false) => ("206 Partial Content", body.len() - from),
            };
            let _ = s.write_all(format!("HTTP/1.1 {status}\r\nContent-Length: {len}\r\nConnection: close\r\n\r\n").as_bytes());
            let _ = s.write_all(&body[from..end]);
            let _ = s.flush();
        }
    });
    (format!("http://{addr}/t.flac"), rx)
}

#[test]
fn many_cuts_in_one_track_still_finish_when_each_resume_works() {
    let rt = tokio::runtime::Runtime::new().unwrap();
    let body: Vec<u8> = (0..24_000u32).map(|i| (i % 241) as u8).collect();
    // 5 coupures : avant, la 4e arrêtait le titre.
    let (url, _) = serve_in_parts(body.clone(), vec![3_000, 7_000, 11_000, 15_000, 19_000], false);
    let mut r = StreamReader::spawn(rt.handle(), reqwest::Client::new(), url, Arc::new(Xor));
    let mut out = Vec::new();
    r.read_to_end(&mut out).unwrap();
    assert_eq!(out.len(), body.len());
    let full = body.len() / CHUNK * CHUNK;
    assert!(out[..full].iter().zip(&body).enumerate().all(|(i, (a, b))| *a == xored(i, *b)));
}

#[test]
fn short_partial_response_is_resumed_instead_of_ending_the_track() {
    let rt = tokio::runtime::Runtime::new().unwrap();
    let body: Vec<u8> = (0..20_000u32).map(|i| (i % 239) as u8).collect();
    let (url, starts) = serve_in_parts(body.clone(), vec![5_000, 12_000], true);
    let mut r = StreamReader::spawn(rt.handle(), reqwest::Client::new(), url, Arc::new(Xor));
    let mut out = Vec::new();
    r.read_to_end(&mut out).unwrap();
    // Avant : fin du titre à 12 000 octets, sans erreur.
    assert_eq!(out.len(), body.len());
    let full = body.len() / CHUNK * CHUNK;
    assert!(out[..full].iter().zip(&body).enumerate().all(|(i, (a, b))| *a == xored(i, *b)));
    assert_eq!(&out[full..], &body[full..]);
    let starts: Vec<usize> = starts.try_iter().collect();
    assert_eq!(starts, vec![0, 4_096, 10_240], "reprises sur des frontières de bloc");
}
