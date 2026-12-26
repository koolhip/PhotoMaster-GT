use crate::preview_metadata::{InspectionStatus, MediaFormat, MediaInspection, inspect_header};
use serde::{Deserialize, Serialize};
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Take};
#[cfg(target_os = "macos")]
use std::io::{Seek, SeekFrom};
use std::path::Path;
#[cfg(target_os = "macos")]
use std::process::{Command, Stdio};
#[cfg(target_os = "macos")]
use std::thread;
#[cfg(target_os = "macos")]
use std::time::{Duration, Instant};

const MAX_ALLOWED_HEADER_BYTES: usize = 1024 * 1024;
const MAX_ALLOWED_PIXELS: u64 = 250_000_000;
#[cfg(target_os = "macos")]
const MAX_ENCODED_INPUT_BYTES: u64 = 128 * 1024 * 1024;
#[cfg(target_os = "macos")]
const MAX_PREVIEW_OUTPUT_BYTES: usize = 8 * 1024 * 1024;
#[cfg(target_os = "macos")]
const MAX_PREVIEW_STDERR_BYTES: usize = 16 * 1024;
#[cfg(target_os = "macos")]
const PREVIEW_WALL_TIMEOUT: Duration = Duration::from_secs(10);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PreviewLimits {
    pub header_bytes: usize,
    pub max_pixels: u64,
}

impl Default for PreviewLimits {
    fn default() -> Self {
        Self {
            header_bytes: 64 * 1024,
            max_pixels: 100_000_000,
        }
    }
}

impl PreviewLimits {
    pub fn validate(self) -> Result<Self, String> {
        if self.header_bytes == 0
            || self.header_bytes > MAX_ALLOWED_HEADER_BYTES
            || self.max_pixels == 0
            || self.max_pixels > MAX_ALLOWED_PIXELS
        {
            return Err("preview inspection limits exceed hard bounds".into());
        }
        Ok(self)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PreviewState {
    Generated,
    NotGeneratedNoSandboxedDecoder,
    InvalidInput,
    UnsupportedFormat,
    ResourceLimitExceeded,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GeneratedPreview {
    pub report: PreviewReport,
    pub png_bytes: Vec<u8>,
    pub preview_width: u32,
    pub preview_height: u32,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PreviewReport {
    pub schema_version: u32,
    pub original_byte_size: u64,
    pub header_bytes_inspected: u64,
    pub preview_state: PreviewState,
    pub inspection: MediaInspection,
}

/// Render a PNG/JPEG/HEIC through the separately signed, App-Sandboxed macOS helper.
/// The helper receives the already-open source descriptor as stdin; its path is
/// never disclosed and neither process has a source-write code path.
#[cfg(target_os = "macos")]
pub fn render_file_with_helper(
    path: &Path,
    helper_path: &Path,
) -> Result<GeneratedPreview, String> {
    let helper_metadata =
        fs::symlink_metadata(helper_path).map_err(|_| "preview helper unavailable")?;
    if helper_metadata.file_type().is_symlink() || !helper_metadata.is_file() {
        return Err("preview helper must be a regular non-symlink file".into());
    }

    let mut source = open_source_without_following_links(path)?;
    let source_metadata = source.metadata().map_err(|error| error.to_string())?;
    if !source_metadata.is_file() {
        return Err("preview source handle is not a regular file".into());
    }
    if source_metadata.len() > MAX_ENCODED_INPUT_BYTES {
        return Err("preview source exceeds encoded input byte limit".into());
    }
    let filename = path
        .file_name()
        .and_then(|value| value.to_str())
        .ok_or("preview source filename is not UTF-8")?;
    let mut inspection_file = source.try_clone().map_err(|error| error.to_string())?;
    let mut prefix = vec![0_u8; 64 * 1024];
    let prefix_len = inspection_file
        .read(&mut prefix)
        .map_err(|_| "could not read preview source header")?;
    let is_heic = is_heic_brand(&prefix[..prefix_len]);
    inspection_file
        .seek(SeekFrom::Start(0))
        .map_err(|_| "could not rewind preview inspection handle")?;
    let mut report = inspect_open_file(inspection_file, filename, PreviewLimits::default())?;
    let supported_format = matches!(
        report.inspection.format,
        MediaFormat::Jpeg | MediaFormat::Png
    ) || (report.inspection.format == MediaFormat::Heif && is_heic);
    let supported_status = report.inspection.status == InspectionStatus::MetadataOnly
        || (report.inspection.format == MediaFormat::Heif
            && is_heic
            && report.inspection.status == InspectionStatus::Unsupported);
    if !supported_format || !supported_status {
        return Err(format!(
            "preview source inspection blocked: {:?}",
            report.inspection.status
        ));
    }
    source
        .seek(SeekFrom::Start(0))
        .map_err(|_| "could not rewind preview source")?;

    let png_bytes = run_preview_helper_until(helper_path, source, PREVIEW_WALL_TIMEOUT)?;
    let (preview_width, preview_height) = validate_preview_png(&png_bytes)?;
    report.preview_state = PreviewState::Generated;
    Ok(GeneratedPreview {
        report,
        png_bytes,
        preview_width,
        preview_height,
    })
}

#[cfg(target_os = "macos")]
fn is_heic_brand(header: &[u8]) -> bool {
    if header.len() < 16 || &header[4..8] != b"ftyp" {
        return false;
    }
    let box_size = u32::from_be_bytes([header[0], header[1], header[2], header[3]]) as usize;
    if box_size < 12 {
        return false;
    }
    let brand_end = header.len().min(box_size);
    header[8..brand_end]
        .chunks_exact(4)
        .any(|brand| matches!(brand, b"heic" | b"heix" | b"hevc" | b"hevx"))
}

#[cfg(target_os = "macos")]
fn run_preview_helper_until(
    helper_path: &Path,
    source: File,
    timeout: Duration,
) -> Result<Vec<u8>, String> {
    let mut child = Command::new(helper_path)
        .arg("--render-png")
        .stdin(Stdio::from(source))
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|_| "could not start preview helper")?;
    let stdout = child
        .stdout
        .take()
        .ok_or("preview helper stdout unavailable")?;
    let stderr = child
        .stderr
        .take()
        .ok_or("preview helper stderr unavailable")?;
    let output_reader =
        thread::spawn(move || read_preview_output(stdout, MAX_PREVIEW_OUTPUT_BYTES));
    let error_reader = thread::spawn(move || read_preview_error(stderr));
    let deadline = Instant::now() + timeout.min(PREVIEW_WALL_TIMEOUT);
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) if Instant::now() < deadline => thread::sleep(Duration::from_millis(10)),
            Ok(None) => {
                let _ = child.kill();
                let _ = child.wait();
                let _ = output_reader.join();
                let _ = error_reader.join();
                return Err("preview helper exceeded wall-clock timeout".into());
            }
            Err(_) => {
                let _ = child.kill();
                let _ = child.wait();
                let _ = output_reader.join();
                let _ = error_reader.join();
                return Err("could not observe preview helper".into());
            }
        }
    };
    let output = output_reader
        .join()
        .map_err(|_| "preview helper output reader failed")??;
    let error = error_reader
        .join()
        .map_err(|_| "preview helper error reader failed")??;
    if !status.success() {
        return Err(format!(
            "preview helper exited unsuccessfully: {}",
            String::from_utf8_lossy(&error).trim()
        ));
    }
    Ok(output)
}

#[cfg(target_os = "macos")]
fn read_preview_output(mut reader: impl Read, maximum: usize) -> Result<Vec<u8>, String> {
    let mut output = Vec::with_capacity(maximum.min(64 * 1024));
    let mut buffer = [0_u8; 8192];
    loop {
        let count = reader
            .read(&mut buffer)
            .map_err(|_| "preview output read failed")?;
        if count == 0 {
            return Ok(output);
        }
        if output.len().saturating_add(count) > maximum {
            return Err("preview helper output exceeds byte limit".into());
        }
        output.extend_from_slice(&buffer[..count]);
    }
}

#[cfg(target_os = "macos")]
fn read_preview_error(mut reader: impl Read) -> Result<Vec<u8>, String> {
    let mut retained = Vec::with_capacity(MAX_PREVIEW_STDERR_BYTES);
    let mut buffer = [0_u8; 4096];
    loop {
        let count = reader
            .read(&mut buffer)
            .map_err(|_| "preview error read failed")?;
        if count == 0 {
            return Ok(retained);
        }
        let keep = count.min(MAX_PREVIEW_STDERR_BYTES.saturating_sub(retained.len()));
        retained.extend_from_slice(&buffer[..keep]);
    }
}

#[cfg(target_os = "macos")]
fn validate_preview_png(bytes: &[u8]) -> Result<(u32, u32), String> {
    const SIGNATURE: &[u8; 8] = b"\x89PNG\r\n\x1a\n";
    if bytes.len() < 24
        || bytes.len() > MAX_PREVIEW_OUTPUT_BYTES
        || &bytes[..8] != SIGNATURE
        || &bytes[12..16] != b"IHDR"
    {
        return Err("preview helper returned an invalid PNG".into());
    }
    let width = u32::from_be_bytes(
        bytes[16..20]
            .try_into()
            .map_err(|_| "invalid preview width")?,
    );
    let height = u32::from_be_bytes(
        bytes[20..24]
            .try_into()
            .map_err(|_| "invalid preview height")?,
    );
    if width == 0 || height == 0 || width > 512 || height > 512 {
        return Err("preview helper returned dimensions outside the output limit".into());
    }
    Ok((width, height))
}

fn inspect_open_file(
    file: File,
    filename: &str,
    limits: PreviewLimits,
) -> Result<PreviewReport, String> {
    let limits = limits.validate()?;
    let opened_metadata = file.metadata().map_err(|error| error.to_string())?;
    if !opened_metadata.is_file() {
        return Err("preview source handle is not a regular file".into());
    }
    let mut reader: Take<File> = file.take(limits.header_bytes as u64);
    let mut header = Vec::with_capacity(limits.header_bytes.min(64 * 1024));
    reader
        .read_to_end(&mut header)
        .map_err(|error| error.to_string())?;
    let inspection = inspect_header(filename, &header, limits.header_bytes, limits.max_pixels)?;
    let preview_state = if inspection.format == MediaFormat::Xmp {
        PreviewState::UnsupportedFormat
    } else {
        match inspection.status {
            InspectionStatus::MetadataOnly => PreviewState::NotGeneratedNoSandboxedDecoder,
            InspectionStatus::InvalidHeader => PreviewState::InvalidInput,
            InspectionStatus::Unsupported => PreviewState::UnsupportedFormat,
            InspectionStatus::PixelLimitExceeded | InspectionStatus::HeaderLimitExceeded => {
                PreviewState::ResourceLimitExceeded
            }
        }
    };
    Ok(PreviewReport {
        schema_version: 1,
        original_byte_size: opened_metadata.len(),
        header_bytes_inspected: header.len() as u64,
        preview_state,
        inspection,
    })
}

fn open_source_without_following_links(path: &Path) -> Result<File, String> {
    let mut options = OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.custom_flags(libc::O_NOFOLLOW);
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        const FILE_FLAG_OPEN_REPARSE_POINT: u32 = 0x0020_0000;
        options.custom_flags(FILE_FLAG_OPEN_REPARSE_POINT);
    }
    options.open(path).map_err(|error| error.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use uuid::Uuid;

    fn inspect_file(path: &Path, limits: PreviewLimits) -> Result<PreviewReport, String> {
        let limits = limits.validate()?;
        let metadata = fs::symlink_metadata(path).map_err(|error| error.to_string())?;
        if metadata.file_type().is_symlink() || !metadata.is_file() {
            return Err("preview source must be a regular non-symlink file".into());
        }
        let file = open_source_without_following_links(path)?;
        let filename = path
            .file_name()
            .and_then(|value| value.to_str())
            .ok_or("preview source filename is not UTF-8")?;
        inspect_open_file(file, filename, limits)
    }

    fn temporary_root() -> std::path::PathBuf {
        std::env::temp_dir().join(format!("pm-preview-{}", Uuid::new_v4()))
    }

    #[test]
    fn worker_reads_bounded_prefix_and_never_rewrites_original() {
        let root = temporary_root();
        fs::create_dir_all(&root).unwrap();
        let path = root.join("mystery.rawx");
        let original = b"unknown camera bytes remain untouched".to_vec();
        fs::write(&path, &original).unwrap();
        let first = inspect_file(
            &path,
            PreviewLimits {
                header_bytes: 8,
                max_pixels: 100,
            },
        )
        .unwrap();
        let restarted = inspect_file(
            &path,
            PreviewLimits {
                header_bytes: 8,
                max_pixels: 100,
            },
        )
        .unwrap();
        assert_eq!(first, restarted);
        assert_eq!(first.header_bytes_inspected, 8);
        assert_eq!(fs::read(&path).unwrap(), original);
        fs::remove_dir_all(root).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn worker_rejects_symlink_sources() {
        use std::os::unix::fs::symlink;

        let root = temporary_root();
        fs::create_dir_all(&root).unwrap();
        let target = root.join("target.jpg");
        let link = root.join("linked.jpg");
        fs::write(&target, b"\xff\xd8\xff").unwrap();
        symlink(&target, &link).unwrap();
        assert!(inspect_file(&link, PreviewLimits::default()).is_err());
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn report_size_stays_bound_to_the_open_handle_when_path_is_replaced() {
        let root = temporary_root();
        fs::create_dir_all(&root).unwrap();
        let path = root.join("source.rawx");
        let old_path = root.join("source.old");
        let original = b"original-handle";
        fs::write(&path, original).unwrap();
        let opened = open_source_without_following_links(&path).unwrap();
        fs::rename(&path, &old_path).unwrap();
        fs::write(&path, b"replacement is much longer than original").unwrap();

        let report = inspect_open_file(opened, "source.rawx", PreviewLimits::default()).unwrap();
        assert_eq!(report.original_byte_size, original.len() as u64);
        assert_eq!(fs::read(&old_path).unwrap(), original);
        assert_eq!(
            fs::read(&path).unwrap(),
            b"replacement is much longer than original"
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn signed_sandbox_helper_renders_from_an_open_source_descriptor() {
        let (Some(helper), Some(fixture)) = (
            std::env::var_os("PM_PREVIEW_HELPER"),
            std::env::var_os("PM_PREVIEW_SOURCE_FIXTURE"),
        ) else {
            return;
        };
        let root = temporary_root();
        fs::create_dir_all(&root).unwrap();
        let source = root.join("source.png");
        fs::copy(fixture, &source).unwrap();
        let original = fs::read(&source).unwrap();

        let preview = render_file_with_helper(&source, Path::new(&helper)).unwrap();
        assert_eq!(preview.report.preview_state, PreviewState::Generated);
        assert_eq!(preview.report.inspection.format, MediaFormat::Png);
        assert!(preview.png_bytes.starts_with(b"\x89PNG\r\n\x1a\n"));
        assert_eq!(fs::read(&source).unwrap(), original);
        fs::remove_dir_all(root).unwrap();
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn signed_sandbox_helper_renders_heic_from_an_open_source_descriptor() {
        let (Some(helper), Some(fixture)) = (
            std::env::var_os("PM_PREVIEW_HELPER"),
            std::env::var_os("PM_PREVIEW_HEIC_FIXTURE"),
        ) else {
            return;
        };
        let root = temporary_root();
        fs::create_dir_all(&root).unwrap();
        let source = root.join("source.heic");
        fs::copy(fixture, &source).unwrap();
        let original = fs::read(&source).unwrap();

        let preview = render_file_with_helper(&source, Path::new(&helper)).unwrap();
        assert_eq!(preview.report.preview_state, PreviewState::Generated);
        assert_eq!(preview.report.inspection.format, MediaFormat::Heif);
        assert!(preview.png_bytes.starts_with(b"\x89PNG\r\n\x1a\n"));
        assert_eq!(fs::read(&source).unwrap(), original);
        fs::remove_dir_all(root).unwrap();
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn helper_wall_timeout_kills_a_nonresponsive_child() {
        use std::os::unix::fs::PermissionsExt;

        let root = temporary_root();
        fs::create_dir_all(&root).unwrap();
        let helper = root.join("slow-helper");
        fs::write(&helper, b"#!/bin/sh\nexec /bin/sleep 5\n").unwrap();
        fs::set_permissions(&helper, fs::Permissions::from_mode(0o700)).unwrap();
        let result = run_preview_helper_until(
            &helper,
            File::open("/dev/null").unwrap(),
            Duration::from_millis(40),
        );
        assert_eq!(
            result.unwrap_err(),
            "preview helper exceeded wall-clock timeout"
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn helper_output_reader_stops_above_the_byte_limit() {
        use std::os::unix::fs::PermissionsExt;

        let root = temporary_root();
        fs::create_dir_all(&root).unwrap();
        let helper = root.join("noisy-helper");
        fs::write(&helper, b"#!/bin/sh\n/usr/bin/head -c 8388609 /dev/zero\n").unwrap();
        fs::set_permissions(&helper, fs::Permissions::from_mode(0o700)).unwrap();
        let result = run_preview_helper_until(
            &helper,
            File::open("/dev/null").unwrap(),
            Duration::from_secs(2),
        );
        assert_eq!(
            result.unwrap_err(),
            "preview helper output exceeds byte limit"
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn hard_bounds_reject_unbounded_decoder_requests() {
        assert!(
            PreviewLimits {
                header_bytes: MAX_ALLOWED_HEADER_BYTES + 1,
                max_pixels: 100,
            }
            .validate()
            .is_err()
        );
        assert!(
            PreviewLimits {
                header_bytes: 64,
                max_pixels: MAX_ALLOWED_PIXELS + 1,
            }
            .validate()
            .is_err()
        );
    }
}
