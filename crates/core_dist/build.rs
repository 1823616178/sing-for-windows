use serde::Deserialize;
use std::env;
use std::fs;
use std::path::PathBuf;

#[derive(Deserialize)]
struct ManifestFile {
    version: String,
    allowed_files: Vec<String>,
    required_files: Vec<String>,
    linux_allowed_files: Vec<String>,
    linux_required_files: Vec<String>,
    required_build_tags: Vec<String>,
    amd64: ArchRelease,
    arm64: ArchRelease,
    windows_386: ArchRelease,
    linux_amd64: ArchRelease,
    linux_arm64: ArchRelease,
}

#[derive(Deserialize)]
struct ArchRelease {
    arch: String,
    zip_name: String,
    download_url: String,
    zip_size_bytes: u64,
    zip_sha256: String,
    exe_sha256: Option<String>,
}

fn is_sha256_hex(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

fn validate_semver(ver: &str) {
    let parts: Vec<&str> = ver.split('.').collect();
    assert!(
        parts.len() == 3
            && parts
                .iter()
                .all(|p| !p.is_empty() && p.bytes().all(|b| b.is_ascii_digit())),
        "core-manifest.json: invalid semantic version `{ver}`"
    );
}

fn validate_arch(version: &str, os: &str, ext: &str, expected_arch: &str, r: &ArchRelease) {
    assert_eq!(
        r.arch, expected_arch,
        "core-manifest.json: arch field mismatch"
    );
    let expected_archive = format!("sing-box-{version}-{os}-{expected_arch}.{ext}");
    assert_eq!(
        r.zip_name, expected_archive,
        "core-manifest.json: zip_name `{}` must match `{expected_archive}`",
        r.zip_name
    );
    assert!(
        r.download_url.starts_with("https://") && r.download_url.ends_with(&expected_archive),
        "core-manifest.json: invalid download_url `{}`",
        r.download_url
    );
    assert!(
        is_sha256_hex(&r.zip_sha256),
        "core-manifest.json: invalid lowercase zip_sha256 for {os}/{expected_arch}"
    );
    if let Some(ref exe_sha) = r.exe_sha256 {
        assert!(
            is_sha256_hex(exe_sha),
            "core-manifest.json: invalid lowercase exe_sha256 for {os}/{expected_arch}"
        );
    }
}

fn format_slice(items: &[String]) -> String {
    let inner = items
        .iter()
        .map(|s| format!("{s:?}"))
        .collect::<Vec<_>>()
        .join(", ");
    format!("&[{inner}]")
}

#[allow(clippy::too_many_arguments)]
fn emit_release(
    const_name: &str,
    version: &str,
    os: &str,
    binary_name: &str,
    allowed_files: &[String],
    required_files: &[String],
    required_build_tags: &[String],
    r: &ArchRelease,
) -> String {
    let exe_sha = match &r.exe_sha256 {
        Some(s) => format!("Some({s:?})"),
        None => "None".to_string(),
    };
    format!(
        "pub const {const_name}: TrustedCoreRelease = TrustedCoreRelease {{\n\
         \x20   version: {version:?},\n\
         \x20   os: {os:?},\n\
         \x20   arch: {arch:?},\n\
         \x20   binary_name: {binary_name:?},\n\
         \x20   zip_name: {zip_name:?},\n\
         \x20   download_url: {download_url:?},\n\
         \x20   zip_size_bytes: {zip_size_bytes},\n\
         \x20   zip_sha256: {zip_sha256:?},\n\
         \x20   exe_sha256: {exe_sha},\n\
         \x20   allowed_files: {allowed_files},\n\
         \x20   required_files: {required_files},\n\
         \x20   required_build_tags: {required_build_tags},\n\
         }};\n",
        arch = r.arch,
        zip_name = r.zip_name,
        download_url = r.download_url,
        zip_size_bytes = r.zip_size_bytes,
        zip_sha256 = r.zip_sha256,
        allowed_files = format_slice(allowed_files),
        required_files = format_slice(required_files),
        required_build_tags = format_slice(required_build_tags),
    )
}

fn main() {
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap());
    let manifest_path = manifest_dir.join("core-manifest.json");
    println!("cargo:rerun-if-changed={}", manifest_path.display());

    let raw = fs::read_to_string(&manifest_path)
        .expect("failed to read crates/core_dist/core-manifest.json");
    let parsed: ManifestFile =
        serde_json::from_str(&raw).expect("failed to parse crates/core_dist/core-manifest.json");

    validate_semver(&parsed.version);
    assert!(
        !parsed.allowed_files.is_empty()
            && !parsed.required_files.is_empty()
            && !parsed.linux_allowed_files.is_empty()
            && !parsed.linux_required_files.is_empty(),
        "core-manifest.json: allowed_files and required_files must not be empty"
    );
    validate_arch(&parsed.version, "windows", "zip", "amd64", &parsed.amd64);
    validate_arch(&parsed.version, "windows", "zip", "arm64", &parsed.arm64);
    validate_arch(
        &parsed.version,
        "windows",
        "zip",
        "386",
        &parsed.windows_386,
    );
    validate_arch(
        &parsed.version,
        "linux",
        "tar.gz",
        "amd64",
        &parsed.linux_amd64,
    );
    validate_arch(
        &parsed.version,
        "linux",
        "tar.gz",
        "arm64",
        &parsed.linux_arm64,
    );

    let mut out = String::new();
    out.push_str("// @generated by crates/core_dist/build.rs from core-manifest.json.\n");
    out.push_str(&emit_release(
        "CURRENT_WINDOWS_AMD64",
        &parsed.version,
        "windows",
        "sing-box.exe",
        &parsed.allowed_files,
        &parsed.required_files,
        &parsed.required_build_tags,
        &parsed.amd64,
    ));
    out.push('\n');
    out.push_str(&emit_release(
        "CURRENT_WINDOWS_ARM64",
        &parsed.version,
        "windows",
        "sing-box.exe",
        &parsed.allowed_files,
        &parsed.required_files,
        &parsed.required_build_tags,
        &parsed.arm64,
    ));
    out.push('\n');
    out.push_str(&emit_release(
        "CURRENT_WINDOWS_386",
        &parsed.version,
        "windows",
        "sing-box.exe",
        &parsed.allowed_files,
        &parsed.required_files,
        &parsed.required_build_tags,
        &parsed.windows_386,
    ));
    out.push('\n');
    out.push_str(&emit_release(
        "CURRENT_LINUX_AMD64",
        &parsed.version,
        "linux",
        "sing-box",
        &parsed.linux_allowed_files,
        &parsed.linux_required_files,
        &parsed.required_build_tags,
        &parsed.linux_amd64,
    ));
    out.push('\n');
    out.push_str(&emit_release(
        "CURRENT_LINUX_ARM64",
        &parsed.version,
        "linux",
        "sing-box",
        &parsed.linux_allowed_files,
        &parsed.linux_required_files,
        &parsed.required_build_tags,
        &parsed.linux_arm64,
    ));

    let out_dir = PathBuf::from(env::var("OUT_DIR").unwrap());
    fs::write(out_dir.join("core_manifest.rs"), out)
        .expect("failed to write generated core_manifest.rs");
}
