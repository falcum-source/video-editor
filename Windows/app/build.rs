//! Gives DestinovaStudio.exe what Windows shows in its Properties → Details: the product name, a description, the
//! file version (with the GitHub build number as its last part) and the app's icon if there is one in assets/.
//! Only when building for Windows on Windows: Linux builds of the app (tests, trying it out) need none of it.

fn main() {
    println!("cargo:rerun-if-env-changed=DESTINOVA_BUILD");
    println!("cargo:rerun-if-changed=assets/icon.ico");
    let for_windows = std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("windows");
    if !for_windows || !cfg!(windows) {
        return;
    }
    // The number GitHub gave the build (see .github/workflows/windows.yml); a build on someone's own computer is 0.
    let build: u64 = std::env::var("DESTINOVA_BUILD").ok().and_then(|b| b.trim().parse().ok()).unwrap_or(0);
    let version = std::env::var("CARGO_PKG_VERSION").unwrap_or_else(|_| "0.0.0".into());
    let part = |name: &str| std::env::var(name).ok().and_then(|v| v.parse::<u64>().ok()).unwrap_or(0).min(0xFFFF);
    let packed = part("CARGO_PKG_VERSION_MAJOR") << 48
        | part("CARGO_PKG_VERSION_MINOR") << 32
        | part("CARGO_PKG_VERSION_PATCH") << 16
        | build.min(0xFFFF);
    let shown = if build > 0 { format!("{version}.{build}") } else { format!("{version} (dev)") };

    let mut res = winresource::WindowsResource::new();
    res.set("ProductName", "Destinova Studio")
        .set("FileDescription", "Destinova Studio")
        .set("CompanyName", "Destinova Studio")
        .set("OriginalFilename", "DestinovaStudio.exe")
        .set("InternalName", "DestinovaStudio")
        .set("FileVersion", &shown)
        .set("ProductVersion", &shown)
        .set_version_info(winresource::VersionInfo::FILEVERSION, packed)
        .set_version_info(winresource::VersionInfo::PRODUCTVERSION, packed);
    if std::path::Path::new("assets/icon.ico").exists() {
        res.set_icon("assets/icon.ico");
    }
    if let Err(e) = res.compile() {
        // Without the resource compiler the app still builds; it just has no version details or icon.
        println!("cargo:warning=Couldn't add the version details and icon to the exe: {e}");
    }
}
