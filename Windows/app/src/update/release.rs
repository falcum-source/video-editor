//! What GitHub says about the published builds: picking the newest `windows-build-<n>` release from the list the
//! API gives, and reading the `update.json` attached to it.

use serde::{Deserialize, Serialize};

/// Releases made by `.github/workflows/windows.yml` are tagged `windows-build-<run number>`.
pub const TAG_PREFIX: &str = "windows-build-";
/// The app, zipped: a folder with DestinovaStudio.exe and what it needs.
pub const ZIP_NAME: &str = "DestinovaStudio-windows-x64.zip";
/// The small description of the zip: its build, size and SHA-256.
pub const MANIFEST_NAME: &str = "update.json";
/// Release notes longer than this are cut, so a long list of changes can't fill the screen.
const MAX_NOTES: usize = 4000;

/// A build that can be installed, as found on GitHub.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Release {
    pub build: u64,
    pub tag: String,
    /// What changed, in plain words (the release's description).
    pub notes: String,
    /// The release's page on GitHub, for people who download it by hand.
    pub page_url: String,
    pub zip_url: String,
    pub manifest_url: String,
    /// Filled in once `update.json` has been read.
    #[serde(default)]
    pub manifest: Option<Manifest>,
}

/// `update.json`, as the workflow writes it.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Manifest {
    pub build: u64,
    #[serde(default)]
    pub version: String,
    pub sha256: String,
    pub size: u64,
    #[serde(default)]
    pub date: String,
}

#[derive(Deserialize)]
struct ApiRelease {
    tag_name: String,
    #[serde(default)]
    body: Option<String>,
    #[serde(default)]
    draft: bool,
    #[serde(default)]
    prerelease: bool,
    #[serde(default)]
    html_url: String,
    #[serde(default)]
    assets: Vec<ApiAsset>,
}

#[derive(Deserialize)]
struct ApiAsset {
    name: String,
    browser_download_url: String,
}

/// The build number in a tag such as `windows-build-42`; `None` for any other tag.
pub fn build_of_tag(tag: &str) -> Option<u64> {
    let n = tag.strip_prefix(TAG_PREFIX)?;
    if n.is_empty() || !n.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    n.parse().ok()
}

/// The newest finished Windows build in the API's list of releases (`GET /repos/{owner}/{repo}/releases`), or
/// `None` if there is none. Drafts, pre-releases, other tags and releases missing the zip or `update.json` are
/// skipped.
pub fn pick_newest(api_json: &str) -> Result<Option<Release>, String> {
    let releases: Vec<ApiRelease> =
        serde_json::from_str(api_json).map_err(|e| format!("GitHub's answer couldn't be read ({e})."))?;
    let newest = releases
        .into_iter()
        .filter(|r| !r.draft && !r.prerelease)
        .filter_map(|r| {
            let build = build_of_tag(&r.tag_name)?;
            let asset = |name: &str| r.assets.iter().find(|a| a.name == name).map(|a| a.browser_download_url.clone());
            let zip_url = asset(ZIP_NAME)?;
            let manifest_url = asset(MANIFEST_NAME)?;
            Some(Release {
                build,
                notes: clean_notes(r.body.as_deref().unwrap_or("")),
                tag: r.tag_name,
                page_url: r.html_url,
                zip_url,
                manifest_url,
                manifest: None,
            })
        })
        .max_by_key(|r| r.build);
    Ok(newest)
}

/// Reads `update.json` and checks it belongs to `release` and describes a real file.
pub fn parse_manifest(json: &str, release: &Release) -> Result<Manifest, String> {
    let m: Manifest =
        serde_json::from_str(json).map_err(|e| format!("The update's description couldn't be read ({e})."))?;
    if m.build != release.build {
        return Err(format!("The update's description is for build {}, not build {}.", m.build, release.build));
    }
    if m.sha256.len() != 64 || !m.sha256.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err("The update's description has no valid checksum.".into());
    }
    if m.size == 0 {
        return Err("The update's description gives no size.".into());
    }
    Ok(m)
}

fn clean_notes(body: &str) -> String {
    let body = body.replace("\r\n", "\n");
    let body = body.trim();
    if body.chars().count() <= MAX_NOTES {
        return body.to_string();
    }
    let cut: String = body.chars().take(MAX_NOTES).collect();
    format!("{}\n…", cut.trim_end())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Shaped like GitHub's answer (fields trimmed): a newer draft, a newer pre-release, a tag of another kind, a
    /// build without its zip, and the two real builds 41 and 40, in no particular order.
    const SAMPLE: &str = r#"[
      {"tag_name": "windows-build-50", "draft": true, "prerelease": false, "body": "draft", "html_url": "https://github.com/o/r/releases/50",
       "assets": [{"name": "DestinovaStudio-windows-x64.zip", "browser_download_url": "https://x/50.zip", "size": 10},
                  {"name": "update.json", "browser_download_url": "https://x/50.json", "size": 1}]},
      {"tag_name": "windows-build-49", "draft": false, "prerelease": true, "body": "pre", "html_url": "",
       "assets": [{"name": "DestinovaStudio-windows-x64.zip", "browser_download_url": "https://x/49.zip", "size": 10},
                  {"name": "update.json", "browser_download_url": "https://x/49.json", "size": 1}]},
      {"tag_name": "v9.9.9", "draft": false, "prerelease": false, "body": "", "html_url": "", "assets": []},
      {"tag_name": "windows-build-48", "draft": false, "prerelease": false, "body": "no zip", "html_url": "",
       "assets": [{"name": "update.json", "browser_download_url": "https://x/48.json", "size": 1}]},
      {"tag_name": "windows-build-40", "draft": false, "prerelease": false, "body": "Older", "html_url": "https://github.com/o/r/releases/40",
       "assets": [{"name": "DestinovaStudio-windows-x64.zip", "browser_download_url": "https://x/40.zip", "size": 10},
                  {"name": "update.json", "browser_download_url": "https://x/40.json", "size": 1}]},
      {"tag_name": "windows-build-41", "draft": false, "prerelease": false, "body": "- Faster timeline\r\n- Fixed export\r\n",
       "html_url": "https://github.com/o/r/releases/41", "unknown_field": {"a": 1},
       "assets": [{"name": "update.json", "browser_download_url": "https://x/41.json", "size": 1},
                  {"name": "DestinovaStudio-windows-x64.zip", "browser_download_url": "https://x/41.zip", "size": 10}]}
    ]"#;

    #[test]
    fn tags() {
        assert_eq!(build_of_tag("windows-build-7"), Some(7));
        assert_eq!(build_of_tag("windows-build-123456"), Some(123_456));
        assert_eq!(build_of_tag("windows-build-"), None);
        assert_eq!(build_of_tag("windows-build-7a"), None);
        assert_eq!(build_of_tag("windows-build--7"), None);
        assert_eq!(build_of_tag("windows-build-+7"), None);
        assert_eq!(build_of_tag("v7"), None);
    }

    #[test]
    fn picks_the_newest_finished_build() {
        let r = pick_newest(SAMPLE).unwrap().unwrap();
        assert_eq!(r.build, 41);
        assert_eq!(r.tag, "windows-build-41");
        assert_eq!(r.zip_url, "https://x/41.zip");
        assert_eq!(r.manifest_url, "https://x/41.json");
        assert_eq!(r.page_url, "https://github.com/o/r/releases/41");
        assert_eq!(r.notes, "- Faster timeline\n- Fixed export");
        assert!(r.manifest.is_none());
    }

    #[test]
    fn no_build_or_bad_answer() {
        assert_eq!(pick_newest("[]").unwrap(), None);
        assert_eq!(pick_newest(r#"[{"tag_name": "v1", "assets": []}]"#).unwrap(), None);
        assert!(pick_newest(r#"{"message": "API rate limit exceeded"}"#).is_err());
        assert!(pick_newest("not json").is_err());
    }

    #[test]
    fn manifests() {
        let r = pick_newest(SAMPLE).unwrap().unwrap();
        let sha = "ab".repeat(32);
        let ok = format!(r#"{{"build": 41, "version": "0.1.0", "sha256": "{sha}", "size": 1234, "date": "2026-12-15T10:00:00Z"}}"#);
        let m = parse_manifest(&ok, &r).unwrap();
        assert_eq!((m.build, m.size, m.version.as_str()), (41, 1234, "0.1.0"));
        let wrong_build = ok.replace("\"build\": 41", "\"build\": 40");
        assert!(parse_manifest(&wrong_build, &r).is_err());
        let bad_sha = ok.replace(&sha, "xyz");
        assert!(parse_manifest(&bad_sha, &r).is_err());
        let no_size = ok.replace("1234", "0");
        assert!(parse_manifest(&no_size, &r).is_err());
    }

    #[test]
    fn long_notes_are_cut() {
        let long = "a".repeat(MAX_NOTES + 100);
        let cut = clean_notes(&long);
        assert!(cut.ends_with('…'));
        assert!(cut.chars().count() <= MAX_NOTES + 2);
    }
}
