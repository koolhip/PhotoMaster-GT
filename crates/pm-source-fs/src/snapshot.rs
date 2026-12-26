use crate::filesystem_time::system_time_to_ns;
#[cfg(not(unix))]
use crate::identity::file_identity_for_path;
use crate::identity::{
    FileIdentity, file_identity_for_file, identity_supported, is_link_or_reparse_point,
};
#[cfg(unix)]
use crate::identity::{ensure_same_unix_device, file_identity};
use sha2::{Digest, Sha256};
#[cfg(unix)]
use std::ffi::CString;
use std::fs::{self, File};
use std::io::Read;
#[cfg(unix)]
use std::os::fd::{AsRawFd, FromRawFd};
#[cfg(unix)]
use std::os::unix::ffi::OsStrExt;
use std::path::{Component, Path, PathBuf};

pub struct SourceRootHandle {
    root: PathBuf,
    identity: FileIdentity,
    #[cfg(unix)]
    directory: File,
}

impl SourceRootHandle {
    pub fn open(root: &Path) -> Result<Self, String> {
        let root = root.canonicalize().map_err(|e| e.to_string())?;
        if !fs::metadata(&root).map_err(|e| e.to_string())?.is_dir() {
            return Err("source root is not a directory".into());
        }
        #[cfg(unix)]
        let directory = File::open(&root).map_err(|e| e.to_string())?;
        #[cfg(unix)]
        let identity = file_identity_for_file(&directory)?;
        #[cfg(not(unix))]
        let identity = file_identity_for_path(&root)?;
        if !identity_supported(&identity) {
            return Err("stable source root identity unavailable".into());
        }
        let result = Self {
            root,
            identity,
            #[cfg(unix)]
            directory,
        };
        result.check_root()?;
        Ok(result)
    }

    pub fn identity(&self) -> &FileIdentity {
        &self.identity
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    pub fn check_root(&self) -> Result<(), String> {
        let metadata = fs::symlink_metadata(&self.root)
            .map_err(|_| "source root is unavailable or changed".to_owned())?;
        if !metadata.is_dir() || is_link_or_reparse_point(&metadata) {
            return Err("source root is unavailable or changed".into());
        }
        // Check the same object whose type we just validated. Unlike a
        // second metadata(path) call this never follows a replacement link.
        #[cfg(unix)]
        let identity = file_identity(&metadata);
        #[cfg(not(unix))]
        let identity = file_identity_for_path(&self.root)?;
        if identity != self.identity {
            return Err("source root changed".into());
        }
        Ok(())
    }

    pub fn open_file(&self, relative: &Path) -> Result<File, String> {
        validate_relative(relative)?;
        self.check_root()?;
        #[cfg(unix)]
        let file = self.open_file_unix(relative)?;
        #[cfg(not(unix))]
        let file = File::open(checked_path(&self.root, relative)?).map_err(|e| e.to_string())?;
        if !file.metadata().map_err(|e| e.to_string())?.is_file() {
            return Err("resource is not a regular file".into());
        }
        self.check_root()?;
        Ok(file)
    }

    #[cfg(unix)]
    pub fn open_directory(&self, relative: &Path) -> Result<File, String> {
        self.check_root()?;
        if relative.as_os_str().is_empty() {
            return self.directory.try_clone().map_err(|e| e.to_string());
        }
        validate_relative(relative)?;
        let directory = self.open_relative_unix(relative, true)?;
        self.check_root()?;
        Ok(directory)
    }

    #[cfg(unix)]
    fn open_file_unix(&self, relative: &Path) -> Result<File, String> {
        self.open_relative_unix(relative, false)
    }

    #[cfg(unix)]
    fn open_relative_unix(&self, relative: &Path, final_directory: bool) -> Result<File, String> {
        let mut parts = relative.components().peekable();
        let mut parent: Option<File> = None;
        while let Some(part) = parts.next() {
            let Component::Normal(name) = part else {
                return Err("invalid relative resource path".into());
            };
            let name = CString::new(name.as_bytes()).map_err(|e| e.to_string())?;
            let last = parts.peek().is_none();
            let flags = libc::O_RDONLY
                | libc::O_CLOEXEC
                | libc::O_NOFOLLOW
                | if last && !final_directory {
                    libc::O_NONBLOCK
                } else {
                    libc::O_DIRECTORY
                };
            let current = parent.as_ref().unwrap_or(&self.directory);
            // SAFETY: The name is NUL-terminated and the directory descriptor
            // remains open for this call. A successful descriptor is owned by File.
            let fd = unsafe { libc::openat(current.as_raw_fd(), name.as_ptr(), flags) };
            if fd < 0 {
                return Err(std::io::Error::last_os_error().to_string());
            }
            // SAFETY: openat returned a new owned descriptor.
            let child = unsafe { File::from_raw_fd(fd) };
            ensure_same_unix_device(
                &child.metadata().map_err(|e| e.to_string())?,
                &self.identity,
            )?;
            parent = Some(child);
        }
        parent.ok_or_else(|| "invalid relative resource path".to_owned())
    }
}

#[derive(Debug, Clone)]
pub struct Snapshot {
    pub relative_path: PathBuf,
    pub identity: FileIdentity,
    pub byte_size: u64,
    pub modified_ns: i128,
    pub sha256: String,
}

#[derive(Debug, PartialEq, Eq)]
pub enum RevalidationResult {
    Unchanged,
    Changed,
    Inaccessible,
}

pub fn snapshot_unit(root: &Path, relative: &Path) -> Result<Snapshot, String> {
    snapshot_unit_anchored(&SourceRootHandle::open(root)?, relative)
}

pub fn snapshot_unit_anchored(
    source: &SourceRootHandle,
    relative: &Path,
) -> Result<Snapshot, String> {
    let mut file = source.open_file(relative)?;
    let before = file.metadata().map_err(|e| e.to_string())?;
    if !before.is_file() {
        return Err("resource is not a regular file".into());
    }
    #[cfg(unix)]
    let identity = file_identity(&before);
    #[cfg(not(unix))]
    let identity = file_identity_for_file(&file)?;
    if !identity_supported(&identity) {
        return Err("stable file identity unavailable".into());
    }
    let mut hash = Sha256::new();
    let buf_size = (before.len() as usize).clamp(8 * 1024, 1024 * 1024);
    let mut buffer = vec![0u8; buf_size];
    loop {
        let count = file.read(&mut buffer).map_err(|e| e.to_string())?;
        if count == 0 {
            break;
        }
        hash.update(&buffer[..count]);
    }
    let after = file.metadata().map_err(|e| e.to_string())?;
    let now_file = source.open_file(relative)?;
    let now = now_file.metadata().map_err(|e| e.to_string())?;
    #[cfg(unix)]
    let identity_changed = file_identity(&after) != identity || file_identity(&now) != identity;
    #[cfg(not(unix))]
    let identity_changed = file_identity_for_file(&file)? != identity
        || file_identity_for_file(&now_file)? != identity;
    if identity_changed
        || after.len() != before.len()
        || now.len() != before.len()
        || modified_ns(&after)? != modified_ns(&before)?
        || modified_ns(&now)? != modified_ns(&before)?
    {
        return Err("source changed during read".into());
    }
    Ok(Snapshot {
        relative_path: relative.to_path_buf(),
        identity,
        byte_size: before.len(),
        modified_ns: modified_ns(&before)?,
        sha256: format!("{:x}", hash.finalize()),
    })
}

pub fn revalidate_snapshot(root: &Path, snapshot: &Snapshot) -> RevalidationResult {
    match SourceRootHandle::open(root) {
        Ok(source) => revalidate_snapshot_anchored(&source, snapshot),
        Err(_) => RevalidationResult::Inaccessible,
    }
}

pub fn revalidate_snapshot_anchored(
    source: &SourceRootHandle,
    snapshot: &Snapshot,
) -> RevalidationResult {
    match snapshot_unit_anchored(source, &snapshot.relative_path) {
        Ok(now)
            if now.identity == snapshot.identity
                && now.byte_size == snapshot.byte_size
                && now.modified_ns == snapshot.modified_ns
                && now.sha256 == snapshot.sha256 =>
        {
            RevalidationResult::Unchanged
        }
        Ok(_) => RevalidationResult::Changed,
        Err(_) => RevalidationResult::Inaccessible,
    }
}

fn validate_relative(relative: &Path) -> Result<(), String> {
    if relative.as_os_str().is_empty()
        || relative.is_absolute()
        || relative
            .components()
            .any(|part| !matches!(part, Component::Normal(_)))
    {
        return Err("invalid relative resource path".into());
    }
    Ok(())
}

#[cfg(not(unix))]
fn checked_path(root: &Path, relative: &Path) -> Result<PathBuf, String> {
    validate_relative(relative)?;
    let mut path = root.to_path_buf();
    for component in relative.components() {
        let Component::Normal(name) = component else {
            return Err("invalid relative resource path".into());
        };
        path.push(name);
        let metadata = fs::symlink_metadata(&path).map_err(|e| e.to_string())?;
        if is_link_or_reparse_point(&metadata) {
            return Err("symbolic link or reparse point resource rejected".into());
        }
    }
    let canonical = path.canonicalize().map_err(|e| e.to_string())?;
    if !canonical.starts_with(root) {
        return Err("resource escaped approved source".into());
    }
    Ok(canonical)
}

fn modified_ns(metadata: &fs::Metadata) -> Result<i128, String> {
    system_time_to_ns(metadata.modified().map_err(|e| e.to_string())?)
}

#[cfg(all(test, unix))]
mod tests {
    use super::{RevalidationResult, SourceRootHandle, revalidate_snapshot, snapshot_unit};
    use std::fs;
    use std::io::Read;
    use std::path::Path;
    use std::sync::atomic::{AtomicU64, Ordering};

    #[test]
    fn replacement_with_same_bytes_has_a_different_source_identity() {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let root = std::env::temp_dir().join(format!(
            "pm-source-fs-replace-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        fs::create_dir(&root).unwrap();
        let file = root.join("photo.bin");
        fs::write(&file, b"unchanged bytes").unwrap();
        let snapshot = snapshot_unit(&root, Path::new("photo.bin")).unwrap();
        fs::remove_file(&file).unwrap();
        fs::write(&file, b"unchanged bytes").unwrap();
        assert_eq!(
            revalidate_snapshot(&root, &snapshot),
            RevalidationResult::Changed
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn snapshot_rejects_a_symlink_in_any_path_component() {
        use std::os::unix::fs::symlink;

        let root =
            std::env::temp_dir().join(format!("pm-source-fs-nested-link-{}", std::process::id()));
        let outside = root.with_extension("outside");
        fs::create_dir_all(&root).unwrap();
        fs::create_dir_all(&outside).unwrap();
        fs::write(outside.join("photo.jpg"), b"outside").unwrap();
        symlink(&outside, root.join("linked")).unwrap();

        assert!(snapshot_unit(&root, Path::new("linked/photo.jpg")).is_err());

        fs::remove_dir_all(root).unwrap();
        fs::remove_dir_all(outside).unwrap();
    }

    #[test]
    fn anchored_reader_never_reads_a_replacement_root() {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let base = std::env::temp_dir().join(format!(
            "pm-source-fs-anchored-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        let root = base.join("source");
        let moved = base.join("moved");
        fs::create_dir_all(root.join("nested")).unwrap();
        fs::write(root.join("nested/photo.jpg"), b"approved").unwrap();
        let source = SourceRootHandle::open(&root).unwrap();
        fs::rename(&root, &moved).unwrap();
        fs::create_dir_all(root.join("nested")).unwrap();
        fs::write(root.join("nested/photo.jpg"), b"replacement").unwrap();

        assert!(source.open_file(Path::new("nested/photo.jpg")).is_err());

        fs::remove_dir_all(&root).unwrap();
        fs::rename(&moved, &root).unwrap();
        let mut opened = source.open_file(Path::new("nested/photo.jpg")).unwrap();
        let mut bytes = Vec::new();
        opened.read_to_end(&mut bytes).unwrap();
        assert_eq!(bytes, b"approved");
        fs::remove_dir_all(base).unwrap();
    }

    #[test]
    fn anchored_reader_rejects_a_new_link_in_a_parent_component() {
        use std::os::unix::fs::symlink;

        static NEXT: AtomicU64 = AtomicU64::new(0);
        let base = std::env::temp_dir().join(format!(
            "pm-source-fs-anchored-link-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        let root = base.join("source");
        let outside = base.join("outside");
        fs::create_dir_all(root.join("nested")).unwrap();
        fs::create_dir(&outside).unwrap();
        fs::write(root.join("nested/photo.jpg"), b"approved").unwrap();
        fs::write(outside.join("photo.jpg"), b"outside").unwrap();
        let source = SourceRootHandle::open(&root).unwrap();
        fs::rename(root.join("nested"), root.join("moved-nested")).unwrap();
        symlink(&outside, root.join("nested")).unwrap();

        assert!(source.open_file(Path::new("nested/photo.jpg")).is_err());

        fs::remove_dir_all(base).unwrap();
    }
}
