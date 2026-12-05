//! A small HTTP server on 127.0.0.1 that QML images, the video player and
//! mpv load from. It adds the session token, so the token never reaches QML
//! or a command line, keeps posters on disk, and passes Range requests and
//! HLS playlists through for video.
//!
//! Every path starts with a random token: another user on the same machine
//! can connect to the port, but cannot use the session without the token.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, SystemTime};

use futures_util::StreamExt;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::Semaphore;

use crate::jellyfin::{Jellyfin, valid_id};

const MAX_HEAD: usize = 16 * 1024;
/// Connections served at once. The port is open to every account on this
/// computer and the token is checked only once a request has arrived, so
/// what a stranger can hold open is bounded here, before anything is read.
const MAX_CONNECTIONS: usize = 64;
/// The whole request head must arrive within this, however it is paced.
const HEAD_WITHIN: Duration = Duration::from_secs(3);
/// The most a subtitle track may weigh.
const SUBTITLE_MAX: usize = 16 * 1024 * 1024;
/// How long a client may take to accept a piece of a small answer, and of a
/// stream. A paused player stops reading and comes back, so a stream waits
/// long, but not for ever.
const WRITE_WITHIN: Duration = Duration::from_secs(60);
const STREAM_WRITE_WITHIN: Duration = Duration::from_secs(2 * 60 * 60);
/// How long the server may go quiet in the middle of a stream.
const UPSTREAM_IDLE: Duration = Duration::from_secs(60);
/// The most a picture kept in the cache may weigh, and how long it may take.
const CACHED_MAX: usize = 32 * 1024 * 1024;
const CACHED_WITHIN: Duration = Duration::from_secs(60);
/// How long a request waits for one of the fetch slots.
const SLOT_WITHIN: Duration = Duration::from_secs(60);

pub struct Media {
    pub port: u16,
    pub token: String,
    cache_dir: PathBuf,
    jellyfin: Arc<Jellyfin>,
    fetches: Semaphore,
    /// Downloads, for their files and for pictures when the server is out
    /// of reach. Set once the downloads list has loaded.
    pub downloads: std::sync::OnceLock<Arc<crate::downloads::Downloads>>,
}

#[derive(Debug, PartialEq)]
enum Route {
    /// A poster, backdrop, thumb or logo at a width, cached by its tag.
    Image { id: String, kind: &'static str, tag: String, width: u32 },
    /// A path on the server under /Videos/{id}/: the file, HLS playlists and
    /// segments, subtitles and trickplay tiles.
    Server { path: String, cache: bool },
    /// A downloaded title's file, or one of its saved subtitle tracks.
    Local { id: String, sub: Option<i64> },
}

impl Media {
    pub async fn start(jellyfin: Arc<Jellyfin>, cache_dir: PathBuf) -> std::io::Result<Arc<Media>> {
        let listener = TcpListener::bind(("127.0.0.1", 0)).await?;
        let port = listener.local_addr()?.port();
        let mut bytes = [0u8; 16];
        getrandom::fill(&mut bytes).map_err(|e| std::io::Error::other(e.to_string()))?;
        std::fs::create_dir_all(&cache_dir)?;
        let media = Arc::new(Media {
            port,
            token: hex::encode(bytes),
            cache_dir,
            jellyfin,
            fetches: Semaphore::new(12),
            downloads: std::sync::OnceLock::new(),
        });
        let server = media.clone();
        let slots = Arc::new(Semaphore::new(MAX_CONNECTIONS));
        tokio::spawn(async move {
            loop {
                // A place first, then the connection: past the limit, new
                // connections wait in the kernel's queue instead of each
                // taking a task and a descriptor here.
                let Ok(slot) = slots.clone().acquire_owned().await else { return };
                let (stream, peer) = match listener.accept().await {
                    Ok(accepted) => accepted,
                    Err(_) => {
                        // Out of descriptors, most likely: wait, do not spin.
                        tokio::time::sleep(Duration::from_millis(200)).await;
                        continue;
                    }
                };
                if !peer.ip().is_loopback() {
                    continue;
                }
                let media = server.clone();
                tokio::spawn(async move {
                    let _ = media.handle(stream).await;
                    drop(slot);
                });
            }
        });
        Ok(media)
    }

    pub fn base_url(&self) -> String {
        format!("http://127.0.0.1:{}/{}", self.port, self.token)
    }

    async fn handle(&self, mut stream: TcpStream) -> std::io::Result<()> {
        let mut head = Vec::with_capacity(1024);
        let mut buf = [0u8; 2048];
        // One deadline for the whole head: a client that sends a byte now
        // and then is not kept for as long as it likes.
        let deadline = tokio::time::Instant::now() + HEAD_WITHIN;
        loop {
            let n = tokio::time::timeout_at(deadline, stream.read(&mut buf))
                .await
                .map_err(|_| std::io::Error::other("timeout"))??;
            if n == 0 {
                return Ok(());
            }
            head.extend_from_slice(&buf[..n]);
            if head.windows(4).any(|w| w == b"\r\n\r\n") {
                break;
            }
            if head.len() > MAX_HEAD {
                return respond_status(&mut stream, 431, "Request Header Fields Too Large").await;
            }
        }
        let text = String::from_utf8_lossy(&head).to_string();
        let mut lines = text.split("\r\n");
        let request_line = lines.next().unwrap_or("");
        let mut parts = request_line.split(' ');
        let method = parts.next().unwrap_or("");
        let target = parts.next().unwrap_or("");
        let mut range = None;
        for line in lines {
            if let Some((name, value)) = line.split_once(':') {
                if name.trim().eq_ignore_ascii_case("range") {
                    range = Some(value.trim().to_string());
                }
            }
        }
        if method != "GET" && method != "HEAD" {
            return respond_status(&mut stream, 405, "Method Not Allowed").await;
        }
        let Some(route) = parse_target(target, &self.token) else {
            return respond_status(&mut stream, 404, "Not Found").await;
        };
        let head_only = method == "HEAD";
        match route {
            Route::Image { id, kind, tag, width } => {
                let upstream = format!("/Items/{id}/Images/{kind}?tag={tag}&fillWidth={width}&quality=90");
                let file = self.cache_path("image", &id, &format!("{kind}-{width}-{tag}"));
                // A download saved its pictures: they stand in when the server cannot.
                let saved = self.downloads.get().and_then(|d| d.local_image(&id, kind));
                self.serve_cached_or(&mut stream, &upstream, &file, saved, head_only).await
            }
            Route::Local { id, sub } => {
                let Some(downloads) = self.downloads.get() else {
                    return respond_status(&mut stream, 404, "Not Found").await;
                };
                let found = match sub {
                    None => downloads.playable(&id).map(|e| (e.video(), mime_for(&e.file))),
                    Some(index) => downloads.subtitle_file(&id, index).map(|p| (p, "text/vtt")),
                };
                match found {
                    Some((path, mime)) => serve_file(&mut stream, &path, mime, range, head_only).await,
                    None => respond_status(&mut stream, 404, "Not Found").await,
                }
            }
            Route::Server { path, cache: true } => {
                let digest = hex::encode(&sha1_bytes(path.as_bytes())[..12]);
                let file = self.cache_path("tiles", &digest, "1");
                self.serve_cached(&mut stream, &path, &file, head_only).await
            }
            Route::Server { path, cache: false } => self.serve_stream(&mut stream, &path, range, head_only).await,
        }
    }

    fn cache_path(&self, kind: &str, id: &str, variant: &str) -> PathBuf {
        let variant: String = variant
            .chars()
            .filter(|c| c.is_ascii_alphanumeric() || *c == '-')
            .take(60)
            .collect();
        self.cache_dir.join(kind).join(&id[..2]).join(format!("{id}-{variant}"))
    }

    async fn serve_cached(&self, stream: &mut TcpStream, upstream: &str, file: &Path, head_only: bool) -> std::io::Result<()> {
        self.serve_cached_or(stream, upstream, file, None, head_only).await
    }

    async fn serve_cached_or(&self, stream: &mut TcpStream, upstream: &str, file: &Path, saved: Option<PathBuf>, head_only: bool) -> std::io::Result<()> {
        if let Ok(bytes) = tokio::fs::read(file).await {
            touch(file);
            return respond_bytes(stream, &bytes, head_only).await;
        }
        let Ok(permit) = tokio::time::timeout(SLOT_WITHIN, self.fetches.acquire()).await else {
            return respond_status(stream, 503, "Busy").await;
        };
        // Another request may have filled the cache while this one waited.
        if let Ok(bytes) = tokio::fs::read(file).await {
            drop(permit);
            return respond_bytes(stream, &bytes, head_only).await;
        }
        let response = match self.jellyfin.raw(upstream, &[]).await {
            Ok(response) => response,
            Err(err) => {
                drop(permit);
                if let Some(bytes) = saved.and_then(|p| crate::paths::read_small(&p, CACHED_MAX as u64)) {
                    return respond_bytes(stream, &bytes, head_only).await;
                }
                let code = if err.code == crate::error::NOT_FOUND { 404 } else { 502 };
                return respond_status(stream, code, "Upstream").await;
            }
        };
        // Within a size and a time, with the slot held only that long.
        let bytes = match crate::jellyfin::read_body(response, CACHED_MAX, CACHED_WITHIN).await {
            Ok(bytes) => bytes,
            Err(_) => {
                drop(permit);
                return respond_status(stream, 502, "Upstream").await;
            }
        };
        drop(permit);
        // Only a picture is kept: a sign-in page some proxy answered with
        // is passed on once, not cached. Through a new file of its own name
        // that then takes the place, so two requests for one picture never
        // share a half-written file and nothing is written through a link.
        if sniff(&bytes) != "application/octet-stream" {
            let (file, kept) = (file.to_path_buf(), bytes.clone());
            let _ = tokio::task::spawn_blocking(move || crate::paths::write_private(&file, &kept)).await;
        }
        respond_bytes(stream, &bytes, head_only).await
    }

    async fn serve_stream(&self, stream: &mut TcpStream, upstream: &str, range: Option<String>, head_only: bool) -> std::io::Result<()> {
        let mut extra = Vec::new();
        if let Some(range) = range.filter(|r| r.len() < 200 && r.starts_with("bytes=")) {
            extra.push(("Range", range));
        }
        let method = if head_only { reqwest::Method::HEAD } else { reqwest::Method::GET };
        let response = match self.jellyfin.raw_with(method, upstream, &extra).await {
            Ok(response) => response,
            Err(_) => return respond_status(stream, 502, "Upstream").await,
        };
        let status = response.status();
        let playlist = response
            .headers()
            .get("content-type")
            .and_then(|v| v.to_str().ok())
            .map(|t| t.contains("mpegurl"))
            .unwrap_or(false)
            || upstream.split('?').next().unwrap_or("").ends_with(".m3u8");
        if playlist {
            // Playlists name their segments with the token in the query;
            // the proxy adds it itself, so it is taken out on the way past.
            let text = match crate::jellyfin::read_body(response, 4 * 1024 * 1024, CACHED_WITHIN).await {
                Ok(bytes) => String::from_utf8_lossy(&bytes).into_owned(),
                Err(_) => return respond_status(stream, 502, "Upstream").await,
            };
            let body = clean_playlist(&text);
            let head = format!(
                "HTTP/1.1 {} {}\r\ncontent-type: application/vnd.apple.mpegurl\r\ncontent-length: {}\r\ncache-control: no-store\r\nconnection: close\r\n\r\n",
                status.as_u16(),
                status.canonical_reason().unwrap_or("OK"),
                body.len()
            );
            send(stream, head.as_bytes(), WRITE_WITHIN).await?;
            if !head_only {
                send(stream, body.as_bytes(), WRITE_WITHIN).await?;
            }
            return stream.shutdown().await;
        }
        if upstream.contains("/Subtitles/") {
            // The window reads a subtitle track whole into memory: it comes
            // through with a size and a time limit, never as an open stream.
            let kind = response.headers().get("content-type").and_then(|v| v.to_str().ok()).filter(|v| !v.contains(['\r', '\n'])).unwrap_or("text/vtt").to_string();
            let bytes = match crate::jellyfin::read_body(response, SUBTITLE_MAX, CACHED_WITHIN).await {
                Ok(bytes) => bytes,
                Err(_) => return respond_status(stream, 502, "Upstream").await,
            };
            let head = format!(
                "HTTP/1.1 {} {}\r\ncontent-type: {kind}\r\ncontent-length: {}\r\ncache-control: no-store\r\nconnection: close\r\n\r\n",
                status.as_u16(),
                status.canonical_reason().unwrap_or("OK"),
                bytes.len()
            );
            send(stream, head.as_bytes(), WRITE_WITHIN).await?;
            if !head_only {
                send(stream, &bytes, WRITE_WITHIN).await?;
            }
            return stream.shutdown().await;
        }
        let mut head = format!("HTTP/1.1 {} {}\r\n", status.as_u16(), status.canonical_reason().unwrap_or("OK"));
        for name in ["content-type", "content-length", "content-range", "accept-ranges", "last-modified", "etag"] {
            if let Some(value) = response.headers().get(name).and_then(|v| v.to_str().ok()) {
                if !value.contains('\r') && !value.contains('\n') {
                    head.push_str(&format!("{name}: {value}\r\n"));
                }
            }
        }
        if response.headers().get("accept-ranges").is_none() {
            head.push_str("accept-ranges: bytes\r\n");
        }
        head.push_str("cache-control: no-store\r\nconnection: close\r\n\r\n");
        if head_only {
            send(stream, head.as_bytes(), WRITE_WITHIN).await?;
            return stream.shutdown().await;
        }
        let mut body = response.bytes_stream();
        // A playlist under a name and a type that are not a playlist's would
        // reach the player uncleaned, free to send it to other addresses:
        // the first bytes are looked at before anything is passed on.
        let first = match tokio::time::timeout(UPSTREAM_IDLE, body.next()).await {
            Ok(Some(Ok(chunk))) => Some(chunk),
            Ok(None) => None,
            _ => return respond_status(stream, 502, "Upstream").await,
        };
        if first.as_ref().is_some_and(|chunk| chunk.starts_with(b"#EXTM3U")) {
            return respond_status(stream, 502, "Upstream").await;
        }
        send(stream, head.as_bytes(), WRITE_WITHIN).await?;
        if let Some(chunk) = first {
            send(stream, &chunk, STREAM_WRITE_WITHIN).await?;
        }
        while let Ok(Some(chunk)) = tokio::time::timeout(UPSTREAM_IDLE, body.next()).await {
            match chunk {
                Ok(chunk) => send(stream, &chunk, STREAM_WRITE_WITHIN).await?,
                Err(_) => break,
            }
        }
        stream.shutdown().await
    }

    /// Bytes on disk, for the settings page.
    pub fn cache_size(&self) -> u64 {
        walkdir::WalkDir::new(&self.cache_dir)
            .into_iter()
            .filter_map(|e| e.ok())
            .filter(|e| e.file_type().is_file())
            .filter_map(|e| e.metadata().ok())
            .map(|m| m.len())
            .sum()
    }

    pub fn clear(&self) -> u64 {
        let size = self.cache_size();
        for kind in ["image", "tiles"] {
            let _ = std::fs::remove_dir_all(self.cache_dir.join(kind));
        }
        size
    }

    /// Drop the least recently used files until the cache is back under 80 %
    /// of its cap.
    pub fn prune(&self, cap_bytes: u64) -> u64 {
        let mut files: Vec<(SystemTime, u64, PathBuf)> = walkdir::WalkDir::new(&self.cache_dir)
            .into_iter()
            .filter_map(|e| e.ok())
            .filter(|e| e.file_type().is_file())
            .filter_map(|e| {
                let meta = e.metadata().ok()?;
                Some((meta.modified().unwrap_or(SystemTime::UNIX_EPOCH), meta.len(), e.into_path()))
            })
            .collect();
        let mut total: u64 = files.iter().map(|f| f.1).sum();
        if total <= cap_bytes {
            return 0;
        }
        files.sort_by_key(|f| f.0);
        let target = cap_bytes / 10 * 8;
        let mut removed = 0;
        for (_, len, path) in files {
            if total <= target {
                break;
            }
            if std::fs::remove_file(&path).is_ok() {
                total = total.saturating_sub(len);
                removed += len;
            }
        }
        removed
    }
}

fn touch(file: &Path) {
    // Recency drives pruning; an hour's precision is plenty and saves writes.
    if let Ok(meta) = std::fs::metadata(file) {
        let stale = meta
            .modified()
            .ok()
            .and_then(|m| m.elapsed().ok())
            .map(|age| age > Duration::from_secs(3600))
            .unwrap_or(true);
        if stale {
            if let Ok(f) = std::fs::File::options().append(true).open(file) {
                let _ = f.set_modified(SystemTime::now());
            }
        }
    }
}

fn parse_target(target: &str, token: &str) -> Option<Route> {
    let (path, query) = target.split_once('?').unwrap_or((target, ""));
    let path = path.trim_start_matches('/');
    let (given, rest) = path.split_once('/')?;
    if !constant_time_eq(given.as_bytes(), token.as_bytes()) {
        return None;
    }
    let param = |name: &str| -> String {
        query
            .split('&')
            .filter_map(|kv| kv.split_once('='))
            .find(|(k, _)| *k == name)
            .map(|(_, v)| v.to_string())
            .unwrap_or_default()
    };
    let (kind, rest) = rest.split_once('/')?;
    match kind {
        "img" => {
            let mut segments = rest.split('/');
            let id = segments.next()?.to_string();
            let image = match segments.next()? {
                "Primary" => "Primary",
                "Backdrop" => "Backdrop",
                "Thumb" => "Thumb",
                "Logo" => "Logo",
                "Banner" => "Banner",
                _ => return None,
            };
            if segments.next().is_some() || !valid_id(&id) {
                return None;
            }
            let tag = param("tag");
            if tag.is_empty() || tag.len() > 64 || !tag.chars().all(|c| c.is_ascii_alphanumeric()) {
                return None;
            }
            // A few widths only, so the cache holds each picture a few times at most.
            let asked: u32 = param("w").parse().unwrap_or(400);
            let width = [160, 240, 320, 400, 600, 800, 1200, 1920, 2560, 3840]
                .into_iter()
                .find(|w| *w >= asked)
                .unwrap_or(3840);
            Some(Route::Image { id, kind: image, tag, width })
        }
        "local" => {
            let mut segments = rest.split('/');
            let id = segments.next()?.to_string();
            if !valid_id(&id) {
                return None;
            }
            let route = match (segments.next()?, segments.next()) {
                ("file", None) => Route::Local { id, sub: None },
                ("sub", Some(n)) => Route::Local { id, sub: Some(n.parse::<i64>().ok().filter(|n| *n >= 0 && *n < 1000)?) },
                _ => return None,
            };
            if segments.next().is_some() {
                return None;
            }
            Some(route)
        }
        "jf" => {
            let mut segments = rest.split('/');
            let root = segments.next()?;
            if root != "Videos" && root != "videos" {
                return None;
            }
            let id = segments.next()?;
            if !valid_id(id) {
                return None;
            }
            let tail: Vec<&str> = segments.collect();
            // Only plain names pass: a URL parser later drops tabs and
            // newlines and resolves dots, so anything else could climb out
            // of this video's folder.
            let plain = |s: &&str| !s.is_empty() && !s.starts_with('.') && s.bytes().all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b));
            if tail.is_empty() || !tail.iter().all(plain) {
                return None;
            }
            if !query.bytes().all(|b| b.is_ascii_alphanumeric() || b"._-~,=&%:".contains(&b)) {
                return None;
            }
            let clean = crate::playback::strip_token(&format!("/{root}/{id}/{}?{query}", tail.join("/")));
            // And check what a URL parser makes of it, in case it disagrees.
            let parsed = url::Url::parse(&format!("http://h{clean}")).ok()?;
            if !parsed.path().starts_with(&format!("/{root}/{id}/")) || parsed.path().contains("/..") {
                return None;
            }
            let cache = tail.first() == Some(&"Trickplay") && tail.last().map(|t| t.ends_with(".jpg")).unwrap_or(false);
            Some(Route::Server { path: clean, cache })
        }
        _ => None,
    }
}

fn mime_for(file: &str) -> &'static str {
    match file.rsplit('.').next().unwrap_or("").to_ascii_lowercase().as_str() {
        "mkv" => "video/x-matroska",
        "mp4" | "m4v" | "mov" => "video/mp4",
        "webm" => "video/webm",
        "avi" => "video/x-msvideo",
        "ts" | "m2ts" => "video/mp2t",
        _ => "application/octet-stream",
    }
}

/// A file from disk, with Range, so players can seek in a downloaded film.
async fn serve_file(stream: &mut TcpStream, path: &Path, mime: &str, range: Option<String>, head_only: bool) -> std::io::Result<()> {
    use tokio::io::AsyncSeekExt;
    // The listed file itself: not through a link, and never waiting on a pipe.
    let opened = {
        use std::os::unix::fs::OpenOptionsExt;
        std::fs::OpenOptions::new().read(true).custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK).open(path)
    };
    let mut file = match opened {
        Ok(f) if f.metadata().is_ok_and(|m| m.file_type().is_file()) => tokio::fs::File::from_std(f),
        _ => return respond_status(stream, 404, "Not Found").await,
    };
    let len = file.metadata().await?.len();
    let (start, end) = match range.as_deref().and_then(|r| r.strip_prefix("bytes=")).and_then(|r| r.split_once('-')) {
        Some((a, b)) => {
            let start = a.trim().parse::<u64>().unwrap_or(0);
            let end = b.trim().parse::<u64>().ok().map(|e| e.min(len.saturating_sub(1))).unwrap_or(len.saturating_sub(1));
            if start >= len || start > end {
                let head = format!("HTTP/1.1 416 Range Not Satisfiable\r\ncontent-range: bytes */{len}\r\ncontent-length: 0\r\nconnection: close\r\n\r\n");
                send(stream, head.as_bytes(), WRITE_WITHIN).await?;
                return stream.shutdown().await;
            }
            (start, end)
        }
        None => (0, len.saturating_sub(1)),
    };
    let partial = range.is_some();
    let count = if len == 0 { 0 } else { end - start + 1 };
    let mut head = format!(
        "HTTP/1.1 {}\r\ncontent-type: {mime}\r\ncontent-length: {count}\r\naccept-ranges: bytes\r\ncache-control: no-store\r\nconnection: close\r\n",
        if partial { "206 Partial Content" } else { "200 OK" }
    );
    if partial {
        head.push_str(&format!("content-range: bytes {start}-{end}/{len}\r\n"));
    }
    head.push_str("\r\n");
    send(stream, head.as_bytes(), WRITE_WITHIN).await?;
    if head_only || count == 0 {
        return stream.shutdown().await;
    }
    file.seek(std::io::SeekFrom::Start(start)).await?;
    let mut left = count;
    let mut buf = vec![0u8; 256 * 1024];
    while left > 0 {
        let want = buf.len().min(left as usize);
        let n = file.read(&mut buf[..want]).await?;
        if n == 0 {
            break;
        }
        send(stream, &buf[..n], STREAM_WRITE_WITHIN).await?;
        left -= n as u64;
    }
    stream.shutdown().await
}

/// Take the token out of every URI of an HLS playlist: the segment lines
/// and the `URI="…"` attributes of tags (subtitles, maps, keys).
fn clean_playlist(text: &str) -> String {
    text.lines()
        .map(|line| {
            if line.trim().is_empty() {
                line.to_string()
            } else if line.starts_with('#') {
                clean_uri_attributes(line)
            } else if off_proxy(line.trim()) {
                // A segment somewhere else: the player would fetch it
                // directly, outside the proxy. Jellyfin's are all relative.
                String::new()
            } else {
                crate::playback::strip_token(line.trim())
            }
        })
        .collect::<Vec<_>>()
        .join("\n")
        + "\n"
}

/// Does this URI lead away from the folder the playlist came from: another
/// host (`https://…`, `//host/…`), another scheme (`file:`, `data:`), or a
/// path from the root? Only a relative one stays behind the proxy.
fn off_proxy(uri: &str) -> bool {
    if uri.starts_with('/') || uri.starts_with('\\') || uri.contains("://") {
        return true;
    }
    let scheme = uri.split([':', '/', '?', '#']).next().unwrap_or("");
    uri.len() > scheme.len()
        && uri.as_bytes()[scheme.len()] == b':'
        && scheme.chars().next().is_some_and(|c| c.is_ascii_alphabetic())
        && scheme.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '+' | '.' | '-'))
}

fn clean_uri_attributes(line: &str) -> String {
    let mut out = String::with_capacity(line.len());
    let mut rest = line;
    while let Some(at) = rest.find("URI=\"") {
        let (before, after) = rest.split_at(at + 5);
        out.push_str(before);
        match after.find('"') {
            Some(end) => {
                if !off_proxy(&after[..end]) {
                    out.push_str(&crate::playback::strip_token(&after[..end]));
                }
                rest = &after[end..];
            }
            None => {
                rest = after;
                break;
            }
        }
    }
    out.push_str(rest);
    out
}

fn sha1_bytes(data: &[u8]) -> Vec<u8> {
    use sha1::Digest;
    sha1::Sha1::digest(data).to_vec()
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

fn sniff(bytes: &[u8]) -> &'static str {
    if bytes.starts_with(&[0xFF, 0xD8, 0xFF]) {
        "image/jpeg"
    } else if bytes.len() > 12 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WEBP" {
        "image/webp"
    } else if bytes.starts_with(b"\x89PNG") {
        "image/png"
    } else {
        "application/octet-stream"
    }
}

async fn respond_bytes(stream: &mut TcpStream, bytes: &[u8], head_only: bool) -> std::io::Result<()> {
    let head = format!(
        "HTTP/1.1 200 OK\r\ncontent-type: {}\r\ncontent-length: {}\r\ncache-control: private, max-age=86400\r\nconnection: close\r\n\r\n",
        sniff(bytes),
        bytes.len()
    );
    send(stream, head.as_bytes(), WRITE_WITHIN).await?;
    if !head_only {
        send(stream, bytes, WRITE_WITHIN).await?;
    }
    stream.shutdown().await
}

/// Write to the client, giving up if it does not take the bytes in time: a
/// client that stops reading does not keep its connection, or the server's.
async fn send(stream: &mut TcpStream, bytes: &[u8], within: Duration) -> std::io::Result<()> {
    tokio::time::timeout(within, stream.write_all(bytes)).await.map_err(|_| std::io::Error::other("the client stopped reading"))?
}

async fn respond_status(stream: &mut TcpStream, code: u16, reason: &str) -> std::io::Result<()> {
    let head = format!("HTTP/1.1 {code} {reason}\r\ncontent-length: 0\r\nconnection: close\r\n\r\n");
    send(stream, head.as_bytes(), WRITE_WITHIN).await?;
    stream.shutdown().await
}

#[cfg(test)]
mod tests {
    use super::*;

    const TOKEN: &str = "0123456789abcdef0123456789abcdef";
    const ID: &str = "47dd9fbce5a1b0ac647f37f0a3c4bf8f";

    #[test]
    fn routes_need_the_token_and_a_real_id() {
        assert_eq!(
            parse_target(&format!("/{TOKEN}/img/{ID}/Primary?tag=abc&w=300"), TOKEN),
            Some(Route::Image { id: ID.into(), kind: "Primary", tag: "abc".into(), width: 320 })
        );
        assert_eq!(parse_target(&format!("/wrong/img/{ID}/Primary?tag=a"), TOKEN), None);
        assert_eq!(parse_target(&format!("/{TOKEN}/img/{ID}/Screenshot?tag=a"), TOKEN), None);
        assert_eq!(parse_target(&format!("/{TOKEN}/img/{ID}/Primary?tag=../x"), TOKEN), None);
        assert_eq!(parse_target(&format!("/{TOKEN}/img/../../etc/Primary?tag=a"), TOKEN), None);
    }

    #[test]
    fn server_paths_stay_under_one_video() {
        assert_eq!(
            parse_target(&format!("/{TOKEN}/jf/videos/{ID}/master.m3u8?a=1&ApiKey=s"), TOKEN),
            Some(Route::Server { path: format!("/videos/{ID}/master.m3u8?a=1"), cache: false })
        );
        assert_eq!(
            parse_target(&format!("/{TOKEN}/jf/Videos/{ID}/Trickplay/320/0.jpg?mediaSourceId=x"), TOKEN),
            Some(Route::Server { path: format!("/Videos/{ID}/Trickplay/320/0.jpg?mediaSourceId=x"), cache: true })
        );
        assert_eq!(parse_target(&format!("/{TOKEN}/jf/Videos/{ID}/../../Users"), TOKEN), None);
        assert_eq!(parse_target(&format!("/{TOKEN}/jf/Videos/{ID}/%2e%2e/x"), TOKEN), None);
        assert_eq!(parse_target(&format!("/{TOKEN}/jf/Users/{ID}/x"), TOKEN), None);
        assert_eq!(parse_target(&format!("/{TOKEN}/jf/Videos/{ID}"), TOKEN), None);
        // A URL parser drops tabs and newlines, which would turn these into "..".
        assert_eq!(parse_target(&format!("/{TOKEN}/jf/Videos/{ID}/.\t./.\t./Users/Me"), TOKEN), None);
        assert_eq!(parse_target(&format!("/{TOKEN}/jf/Videos/{ID}/.\n./x"), TOKEN), None);
        assert_eq!(parse_target(&format!("/{TOKEN}/jf/Videos/{ID}/stream?a=\t"), TOKEN), None);
        assert_eq!(parse_target(&format!("/{TOKEN}/jf/Videos/{ID}/.hidden"), TOKEN), None);
    }

    #[test]
    fn local_routes_take_only_an_id_and_a_track_number() {
        assert_eq!(parse_target(&format!("/{TOKEN}/local/{ID}/file"), TOKEN), Some(Route::Local { id: ID.into(), sub: None }));
        assert_eq!(parse_target(&format!("/{TOKEN}/local/{ID}/sub/3"), TOKEN), Some(Route::Local { id: ID.into(), sub: Some(3) }));
        assert_eq!(parse_target(&format!("/{TOKEN}/local/{ID}/sub/../x"), TOKEN), None);
        assert_eq!(parse_target(&format!("/{TOKEN}/local/../../etc/passwd/file"), TOKEN), None);
        assert_eq!(parse_target(&format!("/{TOKEN}/local/{ID}/file/x"), TOKEN), None);
        assert_eq!(parse_target(&format!("/{TOKEN}/local/{ID}/sub/-1"), TOKEN), None);
    }

    #[test]
    fn playlists_lose_the_token() {
        let text = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nmain.m3u8?DeviceId=a&ApiKey=secret\n";
        assert_eq!(clean_playlist(text), "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nmain.m3u8?DeviceId=a\n");
        let tag = "#EXT-X-MEDIA:TYPE=SUBTITLES,NAME=\"English\",URI=\"subs.m3u8?a=1&api_key=secret\",LANGUAGE=\"eng\"\n";
        assert_eq!(clean_playlist(tag), "#EXT-X-MEDIA:TYPE=SUBTITLES,NAME=\"English\",URI=\"subs.m3u8?a=1\",LANGUAGE=\"eng\"\n");
    }

    #[test]
    fn playlists_keep_the_player_behind_the_proxy() {
        // Anything that is not relative would be fetched from somewhere else.
        for away in ["https://evil.example/seg.ts", "//evil.example/seg.ts", "file:/etc/passwd", "/Videos/x/main.ts", "data:text/plain,x", "\\\\host\\share"] {
            assert!(off_proxy(away), "{away}");
            assert_eq!(clean_playlist(&format!("#EXTM3U\n{away}\n")), "#EXTM3U\n\n", "{away}");
            let tag = format!("#EXT-X-KEY:METHOD=AES-128,URI=\"{away}\"\n");
            assert_eq!(clean_playlist(&tag), "#EXT-X-KEY:METHOD=AES-128,URI=\"\"\n", "{away}");
        }
        for here in ["hls1/main/0.ts?runtimeTicks=0&a=1:2", "main.m3u8", "0.ts", "sub/seg-1.vtt?t=12:30"] {
            assert!(!off_proxy(here), "{here}");
        }
    }

    #[test]
    fn sniffs_types() {
        assert_eq!(sniff(&[0xFF, 0xD8, 0xFF, 0xE0]), "image/jpeg");
        assert_eq!(sniff(b"RIFF\0\0\0\0WEBPVP8 "), "image/webp");
    }
}
