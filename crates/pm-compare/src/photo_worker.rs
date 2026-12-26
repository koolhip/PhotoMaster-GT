//! Read-only descriptor decoder input and bounded local content/version-addressed cache.
use crate::photo_pixels::{Frame, RECIPE};
use pm_source_fs::{Snapshot, SourceRootHandle};
use sha2::{Digest, Sha256};
use std::os::unix::io::AsRawFd;
use std::{
    collections::VecDeque,
    fs::{self, File},
    io::{Read, Write},
    path::{Path, PathBuf},
    process::{Command, Stdio},
    time::{Duration, Instant},
};
const MAX_FRAME: usize = 16 + 128 * 128 * 3;
const CACHE_LIMIT: u64 = 512 * 1024 * 1024;

pub struct Worker {
    helper: Option<PathBuf>,
    version: String,
    scratch: tempfile::TempDir,
    cache: Option<SourceRootHandle>,
    cache_bytes: u64,
    recent: VecDeque<(String, Frame)>,
    scratch_bytes: u64,
    pub cache_hits: usize,
    pub decoded: usize,
    pub last_exit_code: Option<i32>,
}
impl Worker {
    pub fn new(
        helper: Option<&Path>,
        cache: Option<&Path>,
        roots: &[SourceRootHandle],
    ) -> Result<Self, String> {
        let temp_base = std::env::var_os("PM_COMPARISON_SESSION")
            .map(PathBuf::from)
            .unwrap_or_else(std::env::temp_dir)
            .canonicalize()
            .map_err(|e| e.to_string())?;
        if roots.iter().any(|r| temp_base.starts_with(r.root())) {
            return Err("temporary comparison storage must be outside selected folders".into());
        }
        let scratch = tempfile::Builder::new()
            .prefix("photo-comparison-")
            .tempdir_in(&temp_base)
            .map_err(|e| e.to_string())?;
        let mut version = RECIPE.to_owned();
        if let Some(helper) = helper {
            let m = fs::symlink_metadata(helper).map_err(|_| "comparison helper unavailable")?;
            if !m.is_file() || m.file_type().is_symlink() {
                return Err("comparison helper must be a regular executable".into());
            }
            #[cfg(target_os = "macos")]
            {
                let verify = Command::new("/usr/bin/codesign")
                    .args(["--verify", "--strict"])
                    .arg(helper)
                    .output()
                    .map_err(|_| "helper signature check unavailable")?;
                let ent = Command::new("/usr/bin/codesign")
                    .args(["-d", "--entitlements", ":-"])
                    .arg(helper)
                    .output()
                    .map_err(|_| "helper sandbox check unavailable")?;
                let text = String::from_utf8_lossy(&ent.stdout);
                if !verify.status.success()
                    || !ent.status.success()
                    || !text.contains("<key>com.apple.security.app-sandbox</key>")
                    || !text.contains("<true/>")
                    || text.matches("<key>").count() != 1
                {
                    return Err("comparison helper requires a signed restricted App Sandbox".into());
                }
            }
            let bytes = fs::read(helper).map_err(|_| "comparison helper unavailable")?;
            version.push_str(&format!("-{:x}", Sha256::digest(bytes)));
            // ImageIO is an OS framework; OS updates must invalidate cached decoding.
            let release = Command::new("/usr/bin/uname")
                .arg("-r")
                .output()
                .map_err(|_| "decoder version unavailable")?;
            if !release.status.success() {
                return Err("decoder version unavailable".into());
            }
            version.push_str(String::from_utf8_lossy(&release.stdout).trim());
        }
        let mut cache_root = None;
        let mut cache_bytes: u64 = 0;
        if let Some(path) = cache {
            // Validate an existing parent before creating the cache directory.
            let parent = path
                .parent()
                .ok_or("invalid comparison cache")?
                .canonicalize()
                .map_err(|_| "comparison cache parent unavailable")?;
            let location = parent.join(path.file_name().ok_or("invalid comparison cache")?);
            if roots
                .iter()
                .any(|r| location.starts_with(r.root()) || r.root().starts_with(&location))
            {
                return Err("comparison cache overlaps selected folders".into());
            }
            if !location.exists() {
                fs::create_dir(&location).map_err(|e| e.to_string())?;
            }
            let meta = fs::symlink_metadata(&location).map_err(|e| e.to_string())?;
            if !meta.is_dir() || meta.file_type().is_symlink() {
                return Err("comparison cache must not be a symlink".into());
            }
            let root = SourceRootHandle::open(&location)?;
            if roots
                .iter()
                .any(|r| root.root().starts_with(r.root()) || r.root().starts_with(root.root()))
            {
                return Err("comparison cache overlaps selected folders".into());
            }
            let directory = root.open_directory(Path::new(""))?;
            if unsafe { libc::fchmod(directory.as_raw_fd(), 0o700) } != 0 {
                return Err("comparison cache permissions unavailable".into());
            }
            for entry in fs::read_dir(&location).map_err(|e| e.to_string())? {
                let entry = entry.map_err(|e| e.to_string())?;
                let meta = fs::symlink_metadata(entry.path()).map_err(|e| e.to_string())?;
                cache_bytes = cache_bytes.saturating_add(meta.len());
            }
            cache_root = Some(root);
        }
        Ok(Self {
            helper: helper.map(Path::to_path_buf),
            version,
            scratch,
            cache: cache_root,
            cache_bytes,
            recent: VecDeque::new(),
            scratch_bytes: 0,
            cache_hits: 0,
            decoded: 0,
            last_exit_code: None,
        })
    }
    pub fn version(&self) -> &str {
        &self.version
    }
    fn key(&self, snapshot: &Snapshot) -> String {
        format!(
            "{:x}",
            Sha256::digest(
                format!(
                    "{}:{}:{}",
                    self.version, snapshot.sha256, snapshot.byte_size
                )
                .as_bytes()
            )
        )
    }
    pub fn load(&mut self, root: &SourceRootHandle, snapshot: &Snapshot) -> Result<Frame, String> {
        self.last_exit_code = None;
        let key = self.key(snapshot);
        if let Some((_, frame)) = self.recent.iter().find(|(k, _)| k == &key) {
            return Ok(frame.clone());
        }
        let disk = self.scratch.path().join(&key);
        let local = fs::read(&disk).ok().and_then(|b| Frame::parse(&b).ok());
        let cached = local.or_else(|| {
            self.cache.as_ref().and_then(|cache| {
                let mut f = cache.open_file(Path::new(&format!("{key}.frame"))).ok()?;
                let mut bytes = Vec::new();
                Read::by_ref(&mut f)
                    .take((MAX_FRAME + 33) as u64)
                    .read_to_end(&mut bytes)
                    .ok()?;
                if bytes.len() != MAX_FRAME + 32
                    || Sha256::digest(&bytes[32..]).as_slice() != &bytes[..32]
                {
                    return None;
                }
                let frame = Frame::parse(&bytes[32..]).ok()?;
                self.cache_hits += 1;
                Some(frame)
            })
        });
        let frame = if let Some(frame) = cached {
            frame
        } else {
            let helper = self.helper.as_ref().ok_or("image_analysis_unavailable")?;
            if snapshot.byte_size > 128 * 1024 * 1024 {
                return Err("encoded_image_limit".into());
            }
            let input = root.open_file(&snapshot.relative_path)?;
            let bytes = decode_with_timeout_status(
                helper,
                input,
                Duration::from_secs(10),
                &mut self.last_exit_code,
            )?;
            let frame = Frame::parse(&bytes)?;
            self.decoded += 1;
            self.store(&key, &bytes)?;
            frame
        };
        if !disk.exists() {
            if self.scratch_bytes + MAX_FRAME as u64 > 2 * 1024 * 1024 * 1024 {
                return Err("comparison_scratch_limit".into());
            }
            self.scratch_bytes += MAX_FRAME as u64;
            fs::write(&disk, frame.encode()).map_err(|e| e.to_string())?;
        }
        self.recent.push_back((key, frame.clone()));
        if self.recent.len() > 512 {
            self.recent.pop_front();
        }
        Ok(frame)
    }
    fn store(&mut self, key: &str, bytes: &[u8]) -> Result<(), String> {
        let Some(cache) = &self.cache else {
            return Ok(());
        };
        if self.cache_bytes + bytes.len() as u64 + 32 > CACHE_LIMIT {
            return Ok(());
        }
        cache.check_root()?;
        let dir = cache.open_directory(Path::new(""))?;
        let final_name = std::ffi::CString::new(format!("{key}.frame")).unwrap();
        let file = std::ffi::CString::new(format!("{key}-{}.tmp", uuid::Uuid::new_v4())).unwrap();
        // Create through an anchored directory descriptor: a swapped cache path
        // cannot redirect a cache write into an original folder.
        let fd = unsafe {
            libc::openat(
                dir.as_raw_fd(),
                file.as_ptr(),
                libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL | libc::O_NOFOLLOW | libc::O_CLOEXEC,
                0o600,
            )
        };
        if fd < 0 {
            return Ok(());
        }
        use std::os::fd::FromRawFd;
        let temp_name = file;
        let mut file = unsafe { File::from_raw_fd(fd) };
        file.write_all(&Sha256::digest(bytes))
            .and_then(|_| file.write_all(bytes))
            .map_err(|e| e.to_string())?;
        // Atomic publication also repairs a corrupt previous cache entry.
        file.sync_all().map_err(|e| e.to_string())?;
        if unsafe {
            libc::renameat(
                dir.as_raw_fd(),
                temp_name.as_ptr(),
                dir.as_raw_fd(),
                final_name.as_ptr(),
            )
        } != 0
        {
            return Err("comparison cache publish failed".into());
        }
        self.cache_bytes += bytes.len() as u64 + 32;
        Ok(())
    }
}

#[cfg(test)]
fn decode_with_timeout(helper: &Path, input: File, timeout: Duration) -> Result<Vec<u8>, String> {
    decode_with_timeout_status(helper, input, timeout, &mut None)
}
fn decode_with_timeout_status(
    helper: &Path,
    input: File,
    timeout: Duration,
    last_exit_code: &mut Option<i32>,
) -> Result<Vec<u8>, String> {
    let output = tempfile::tempfile().map_err(|e| e.to_string())?;
    let mut child = Command::new(helper)
        .arg("--compare-rgb")
        .stdin(Stdio::from(input))
        .stdout(Stdio::from(output.try_clone().map_err(|e| e.to_string())?))
        .stderr(Stdio::null())
        .spawn()
        .map_err(|_| "image_worker_unavailable")?;
    let deadline = Instant::now() + timeout.min(Duration::from_secs(10));
    let mut poll_interval = Duration::from_millis(1);
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) if Instant::now() < deadline => {
                std::thread::sleep(poll_interval);
                if poll_interval < Duration::from_millis(10) {
                    poll_interval += Duration::from_millis(1);
                }
            }
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return Err("image_worker_timeout".into());
            }
        }
    };
    *last_exit_code = status.code();
    if !status.success() {
        return Err("unsupported_or_invalid_image".into());
    }
    use std::io::{Seek, SeekFrom};
    let mut output = output;
    output.seek(SeekFrom::Start(0)).map_err(|e| e.to_string())?;
    let mut bytes = Vec::new();
    output
        .take((MAX_FRAME + 1) as u64)
        .read_to_end(&mut bytes)
        .map_err(|e| e.to_string())?;
    Ok(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn hung_decoder_is_killed_without_waiting_for_pipe_eof() {
        use std::os::unix::fs::PermissionsExt;
        let root = tempfile::tempdir().unwrap();
        let helper = root.path().join("fake-worker");
        fs::write(&helper, b"#!/bin/sh\nexec /bin/sleep 5\n").unwrap();
        fs::set_permissions(&helper, fs::Permissions::from_mode(0o700)).unwrap();
        let input = root.path().join("input");
        fs::write(&input, b"unchanged input").unwrap();
        let start = Instant::now();
        let error = decode_with_timeout(
            &helper,
            File::open(&input).unwrap(),
            Duration::from_millis(30),
        )
        .unwrap_err();
        assert_eq!(error, "image_worker_timeout");
        assert!(start.elapsed() < Duration::from_secs(2));
        assert_eq!(fs::read(input).unwrap(), b"unchanged input");
    }
}
