//! Talking to GitHub: the list of releases, `update.json`, and the zip. Plain HTTPS with Windows' own TLS and
//! certificate store; the only thing sent besides the address is the program's name as the User-Agent.

use std::io::{Read, Write};
use std::path::Path;
use std::time::Duration;
use ureq::tls::{RootCerts, TlsConfig, TlsProvider};

pub const USER_AGENT: &str = "DestinovaStudio-updater";
/// The list of releases, newest first; the Windows builds are picked out of it.
pub const RELEASES_URL: &str = "https://api.github.com/repos/falcum-source/video-editor/releases?per_page=20";
/// The most a page of the API or `update.json` may be.
const MAX_TEXT: u64 = 8 * 1024 * 1024;

fn agent(whole_call_limit: Option<Duration>) -> ureq::Agent {
    ureq::Agent::config_builder()
        .user_agent(USER_AGENT)
        .tls_config(TlsConfig::builder().provider(TlsProvider::NativeTls).root_certs(RootCerts::PlatformVerifier).build())
        .timeout_connect(Some(Duration::from_secs(20)))
        .timeout_recv_response(Some(Duration::from_secs(30)))
        .timeout_global(whole_call_limit)
        .build()
        .into()
}

fn plain(e: ureq::Error) -> String {
    match e {
        ureq::Error::StatusCode(403) | ureq::Error::StatusCode(429) => {
            "GitHub is busy right now (too many requests). Try again in an hour.".into()
        }
        ureq::Error::StatusCode(404) => "The update wasn't found on GitHub.".into(),
        ureq::Error::StatusCode(code) => format!("GitHub answered with an error ({code})."),
        ureq::Error::Timeout(_) => "GitHub took too long to answer. Check the internet connection.".into(),
        ureq::Error::HostNotFound | ureq::Error::ConnectionFailed | ureq::Error::Io(_) => {
            "Couldn't reach GitHub. Check the internet connection.".into()
        }
        other => format!("Couldn't reach GitHub ({other})."),
    }
}

pub fn get_text(url: &str) -> Result<String, String> {
    let mut resp = agent(Some(Duration::from_secs(60)))
        .get(url)
        .header("Accept", "application/vnd.github+json")
        .header("X-GitHub-Api-Version", "2022-11-28")
        .call()
        .map_err(plain)?;
    resp.body_mut().with_config().limit(MAX_TEXT).read_to_string().map_err(plain)
}

/// Downloads `url` into `dest`, calling `progress(bytes so far, expected bytes)` as it goes. Stops if the file
/// grows past `expected` (it is checked against `update.json` afterwards anyway).
pub fn download(url: &str, dest: &Path, expected: u64, mut progress: impl FnMut(u64, u64)) -> Result<(), String> {
    let mut resp = agent(None).get(url).call().map_err(plain)?;
    let mut reader = resp.body_mut().with_config().limit(expected.saturating_add(1)).reader();
    let file = std::fs::File::create(dest).map_err(|e| format!("Couldn't save the download ({e})."))?;
    let mut out = std::io::BufWriter::new(file);
    let mut buf = vec![0u8; 128 * 1024];
    let mut done = 0u64;
    loop {
        let n = match reader.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => n,
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(format!("The download stopped ({e}). Try again.")),
        };
        out.write_all(&buf[..n]).map_err(|e| format!("Couldn't save the download ({e})."))?;
        done += n as u64;
        if done > expected {
            return Err("The download is bigger than expected. Try again.".into());
        }
        progress(done, expected);
    }
    out.flush().map_err(|e| format!("Couldn't save the download ({e})."))?;
    out.into_inner().map_err(|e| format!("Couldn't save the download ({e})."))?.sync_all().ok();
    Ok(())
}
