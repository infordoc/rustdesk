//! Update channel of a custom client, configured by its signed custom.txt: `update-repo` names the
//! GitHub repository (`owner/repo`) whose releases carry the client, and `update-key` the base64
//! Ed25519 key that signs each release's `<app>-update.json`.
//!
//! Releases are tagged `X.Y.Z-N`: the upstream version and the custom client's revision of it.

use super::artifact::{current_update_artifact_query, fetch_update_sidecar_bytes};
use crate::update_metadata::{
    UpdateArtifactQuery, UpdateMetadataRequirements, VerifiedUpdateArtifact,
};
use hbb_common::{bail, config, log, ResultType};

const OPTION_UPDATE_REPO: &str = "update-repo";
const OPTION_UPDATE_KEY: &str = "update-key";
// Shipped in the release package beside the executable; names the release it came from.
const RELEASE_FILE: &str = "release.txt";

pub(crate) struct Channel {
    repo: String,
    key: [u8; 32],
}

pub(crate) fn channel() -> Option<Channel> {
    if !crate::is_custom_client() {
        return None;
    }
    let (repo, key) = {
        let settings = config::HARD_SETTINGS.read().unwrap();
        (
            settings.get(OPTION_UPDATE_REPO)?.trim().to_owned(),
            settings.get(OPTION_UPDATE_KEY)?.trim().to_owned(),
        )
    };
    if !is_valid_repo(&repo) {
        log::error!("Invalid {OPTION_UPDATE_REPO} in custom client config: {repo}");
        return None;
    }
    let Some(key) = crate::decode64(&key)
        .ok()
        .and_then(|key| <[u8; 32]>::try_from(key).ok())
    else {
        log::error!("Invalid {OPTION_UPDATE_KEY} in custom client config");
        return None;
    };
    Some(Channel { repo, key })
}

fn is_valid_repo(repo: &str) -> bool {
    let mut parts = repo.split('/');
    let (Some(owner), Some(name), None) = (parts.next(), parts.next(), parts.next()) else {
        return false;
    };
    [owner, name].iter().all(|part| {
        !part.is_empty()
            && *part != "."
            && *part != ".."
            && part
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
    })
}

pub(crate) fn is_channel_repo(owner: &str, repo: &str) -> bool {
    channel().map_or(false, |channel| channel.repo == format!("{owner}/{repo}"))
}

fn package_id() -> String {
    crate::get_app_name().to_lowercase()
}

fn metadata_file_name() -> String {
    format!("{}-update.json", package_id())
}

fn download_prefix(channel: &Channel, release_id: &str) -> String {
    format!(
        "https://github.com/{}/releases/download/{release_id}/",
        channel.repo
    )
}

fn release_page_url(channel: &Channel, release_id: &str) -> String {
    format!(
        "https://github.com/{}/releases/tag/{release_id}",
        channel.repo
    )
}

/// Splits `X.Y.Z` or `X.Y.Z-N` into the version and the revision, 0 when absent.
fn parse_release_id(release_id: &str) -> Option<(&str, u32)> {
    let (version, revision) = match release_id.split_once('-') {
        Some((version, revision)) => {
            if revision.is_empty() || !revision.bytes().all(|b| b.is_ascii_digit()) {
                return None;
            }
            (version, revision.parse().ok()?)
        }
        None => (release_id, 0),
    };
    let segments = version.split('.').collect::<Vec<_>>();
    if segments.len() != 3
        || segments.iter().any(|segment| {
            segment.is_empty()
                || !segment.bytes().all(|b| b.is_ascii_digit())
                || segment.parse::<u16>().is_err()
        })
    {
        return None;
    }
    Some((version, revision))
}

fn installed_revision() -> u32 {
    std::env::current_exe()
        .ok()
        .and_then(|exe| exe.parent().map(|dir| dir.join(RELEASE_FILE)))
        .and_then(|path| std::fs::read_to_string(path).ok())
        .and_then(|release_id| {
            parse_release_id(release_id.trim())
                .filter(|(version, _)| *version == crate::VERSION)
                .map(|(_, revision)| revision)
        })
        .unwrap_or(0)
}

fn is_newer(version: &str, revision: u32) -> bool {
    let latest = hbb_common::get_version_number(version);
    let current = hbb_common::get_version_number(crate::VERSION);
    latest > current || (latest == current && revision > installed_revision())
}

fn verify(
    channel: &Channel,
    release_id: &str,
    metadata: &[u8],
    signature: &[u8],
    query: &UpdateArtifactQuery<'_>,
) -> ResultType<VerifiedUpdateArtifact> {
    let Some((version, _)) = parse_release_id(release_id) else {
        bail!("Invalid custom client release id: {release_id}");
    };
    let prefix = download_prefix(channel, release_id);
    crate::update_metadata::verify_custom_update_metadata(
        metadata,
        signature,
        UpdateMetadataRequirements {
            expected_version: version,
            expected_release_id: release_id,
            expected_artifact_url_prefix: &prefix,
            artifact: *query,
        },
        &package_id(),
        channel.key,
    )
}

/// Records the release page of the newest release in `SOFTWARE_UPDATE_URL`, or clears it.
/// A custom client without a channel never offers an update: an upstream build would not
/// accept its custom.txt.
pub(crate) fn check() -> ResultType<()> {
    let mut update_url = String::new();
    let result = check_(&mut update_url);
    *crate::common::SOFTWARE_UPDATE_URL.lock().unwrap() = update_url;
    result
}

fn check_(update_url: &mut String) -> ResultType<()> {
    let Some(channel) = channel() else {
        return Ok(());
    };
    let latest = format!(
        "https://github.com/{}/releases/latest/download/{}",
        channel.repo,
        metadata_file_name()
    );
    let metadata = fetch_update_sidecar_bytes(&latest)?;
    let signature = fetch_update_sidecar_bytes(&format!("{latest}.sig"))?;
    let release_id = crate::update_metadata::metadata_release_id(&metadata)?;
    let artifact = verify(
        &channel,
        &release_id,
        &metadata,
        &signature,
        &current_update_artifact_query(false),
    )?;
    let Some((_, revision)) = parse_release_id(&release_id) else {
        bail!("Invalid custom client release id: {release_id}");
    };
    if is_newer(&artifact.version, revision) {
        log::info!("Custom client update available: {release_id}");
        *update_url = release_page_url(&channel, &release_id);
    }
    Ok(())
}

/// The artifact of the release behind `update_url`, a page `check` recorded.
pub(super) fn verified_artifact(
    channel: &Channel,
    update_url: &str,
    query: &UpdateArtifactQuery<'_>,
) -> ResultType<VerifiedUpdateArtifact> {
    let Some(release_id) = update_url.strip_prefix(&release_page_url(channel, "")) else {
        bail!(
            "Update URL is not a release of {}: {update_url}",
            channel.repo
        );
    };
    if parse_release_id(release_id).is_none() {
        bail!("Invalid custom client release id: {release_id}");
    }
    let metadata_url = format!(
        "{}{}",
        download_prefix(channel, release_id),
        metadata_file_name()
    );
    let metadata = fetch_update_sidecar_bytes(&metadata_url)?;
    let signature = fetch_update_sidecar_bytes(&format!("{metadata_url}.sig"))?;
    verify(channel, release_id, &metadata, &signature, query)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_upstream_versions_with_a_revision() {
        assert_eq!(parse_release_id("1.5.5"), Some(("1.5.5", 0)));
        assert_eq!(parse_release_id("1.5.5-2"), Some(("1.5.5", 2)));
        for release_id in [
            "1.5",
            "1.5.5-",
            "1.5.5-+1",
            "1.5.5-rc1",
            "v1.5.5",
            "1.5.5/x",
            "../1",
        ] {
            assert_eq!(parse_release_id(release_id), None, "{release_id}");
        }
    }

    #[test]
    fn accepts_only_owner_and_repo() {
        assert!(is_valid_repo("infordoc/rustdesk"));
        for repo in [
            "infordoc",
            "infordoc/rustdesk/x",
            "../rustdesk",
            "infordoc/",
            "a b/c",
        ] {
            assert!(!is_valid_repo(repo), "{repo}");
        }
    }
}
