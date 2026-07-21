use serde::Serialize;
use std::fs::OpenOptions;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use tauri::{AppHandle, Emitter};

#[derive(Debug, Clone, Serialize, specta::Type)]
/// Build-time availability of the guarded updater used by local custom builds.
pub struct CustomUpdateInfo {
    /// True only when this binary embeds a valid persistent source checkout.
    pub enabled: bool,
}

fn valid_release_version(version: &str) -> bool {
    let version = version.strip_prefix('v').unwrap_or(version);
    let mut parts = version.split('.');
    let valid_number = |part: &str| !part.is_empty() && part.chars().all(|ch| ch.is_ascii_digit());

    matches!(
        (parts.next(), parts.next(), parts.next(), parts.next()),
        (Some(major), Some(minor), Some(patch), None)
            if valid_number(major) && valid_number(minor) && valid_number(patch)
    )
}

fn custom_source_repo() -> Result<PathBuf, String> {
    if option_env!("HANDY_CUSTOM_BUILD") != Some("1") {
        return Err("This is not a guarded local build".to_string());
    }

    let source = option_env!("HANDY_SOURCE_REPO")
        .map(PathBuf::from)
        .ok_or_else(|| "The local source checkout was not embedded in this build".to_string())?;
    let canonical = source
        .canonicalize()
        .map_err(|error| format!("The local source checkout is unavailable: {error}"))?;

    if !canonical.join(".git").exists()
        || !canonical
            .join("scripts/integrate-upstream-release.sh")
            .is_file()
    {
        return Err("The embedded source checkout is not a valid Handy repository".to_string());
    }

    Ok(canonical)
}

#[tauri::command]
#[specta::specta]
pub fn get_custom_update_info() -> CustomUpdateInfo {
    CustomUpdateInfo {
        enabled: custom_source_repo().is_ok(),
    }
}

/// Launch the guarded source-integration pipeline in the background. The script owns
/// all validation and only replaces /Applications/Handy.app after a clean merge,
/// tests, signed build, and designated-requirement comparison have succeeded.
#[tauri::command]
#[specta::specta]
pub fn launch_custom_update(app: AppHandle, version: String) -> Result<(), String> {
    if !cfg!(target_os = "macos") {
        return Err("Guarded local updates are available only on macOS".to_string());
    }
    if !valid_release_version(&version) {
        return Err("The release version is invalid".to_string());
    }

    let source = custom_source_repo()?;
    let script = source.join("scripts/integrate-upstream-release.sh");
    let tag = format!("v{}", version.trim_start_matches('v'));
    let log_dir = crate::portable::app_log_dir(&app)
        .map_err(|error| format!("Could not resolve the Handy log directory: {error}"))?;
    std::fs::create_dir_all(&log_dir)
        .map_err(|error| format!("Could not create the Handy log directory: {error}"))?;
    let log_path = log_dir.join(format!("guarded-update-{tag}.log"));
    let stdout = OpenOptions::new()
        .create(true)
        .truncate(true)
        .write(true)
        .open(&log_path)
        .map_err(|error| format!("Could not create the update log: {error}"))?;
    let stderr = stdout
        .try_clone()
        .map_err(|error| format!("Could not prepare the update log: {error}"))?;

    let mut child = Command::new("/bin/zsh")
        .arg(&script)
        .arg(&tag)
        .current_dir(&source)
        .stdin(Stdio::null())
        .stdout(Stdio::from(stdout))
        .stderr(Stdio::from(stderr))
        .spawn()
        .map_err(|error| format!("Could not launch the guarded updater: {error}"))?;

    std::thread::spawn(move || match child.wait() {
        Ok(status) if status.success() => {}
        Ok(status) => {
            log::error!(
                "Guarded updater stopped with {status}; log={}",
                log_path.display()
            );
            let _ = app.emit(
                "custom-update-failed",
                log_path.to_string_lossy().to_string(),
            );
        }
        Err(error) => {
            log::error!("Guarded updater could not be monitored: {error}");
            let _ = app.emit(
                "custom-update-failed",
                log_path.to_string_lossy().to_string(),
            );
        }
    });

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::valid_release_version;

    #[test]
    fn accepts_only_stable_three_part_release_versions() {
        for valid in ["0.9.5", "v1.0.0", "12.34.567"] {
            assert!(valid_release_version(valid), "expected {valid} to be valid");
        }
        for invalid in ["", "0.9", "0.9.5-beta", "v0.9.5.1", "../0.9.5"] {
            assert!(
                !valid_release_version(invalid),
                "expected {invalid} to be invalid"
            );
        }
    }
}
