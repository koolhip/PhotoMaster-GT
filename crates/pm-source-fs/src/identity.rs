#[cfg(unix)]
use std::fs;
use std::fs::{File, Metadata};
use std::path::Path;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FileIdentity {
    #[cfg(unix)]
    Unix {
        device: u64,
        inode: u64,
    },
    #[cfg(windows)]
    Windows {
        volume_serial: u64,
        file_id: [u8; 16],
    },
    Unsupported,
}

/// Identity available from metadata alone. Windows deliberately returns
/// Unsupported here because stable IDs must come from an open handle.
pub fn file_identity(metadata: &Metadata) -> FileIdentity {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        FileIdentity::Unix {
            device: metadata.dev(),
            inode: metadata.ino(),
        }
    }
    #[cfg(not(unix))]
    {
        let _ = metadata;
        FileIdentity::Unsupported
    }
}

pub fn file_identity_for_file(file: &File) -> Result<FileIdentity, String> {
    #[cfg(unix)]
    {
        Ok(file_identity(&file.metadata().map_err(|e| e.to_string())?))
    }
    #[cfg(windows)]
    {
        use std::os::windows::io::AsRawHandle;
        windows_handle_identity(file.as_raw_handle())
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = file;
        Err("stable file identity unavailable on this platform".into())
    }
}

pub fn file_identity_for_path(path: &Path) -> Result<FileIdentity, String> {
    #[cfg(unix)]
    {
        Ok(file_identity(
            &fs::metadata(path).map_err(|e| e.to_string())?,
        ))
    }
    #[cfg(windows)]
    {
        use std::os::windows::{ffi::OsStrExt, io::FromRawHandle};
        use windows_sys::Win32::Foundation::{HANDLE, INVALID_HANDLE_VALUE};
        use windows_sys::Win32::Storage::FileSystem::{
            CreateFileW, FILE_FLAG_BACKUP_SEMANTICS, FILE_READ_ATTRIBUTES, FILE_SHARE_DELETE,
            FILE_SHARE_READ, FILE_SHARE_WRITE, OPEN_EXISTING,
        };
        let wide = path
            .as_os_str()
            .encode_wide()
            .chain(std::iter::once(0))
            .collect::<Vec<_>>();
        // SAFETY: `wide` is NUL-terminated and remains live for the call; a
        // successful handle is immediately transferred to File for RAII close.
        let handle: HANDLE = unsafe {
            CreateFileW(
                wide.as_ptr(),
                FILE_READ_ATTRIBUTES,
                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                std::ptr::null(),
                OPEN_EXISTING,
                FILE_FLAG_BACKUP_SEMANTICS,
                std::ptr::null_mut(),
            )
        };
        if handle == INVALID_HANDLE_VALUE {
            return Err(std::io::Error::last_os_error().to_string());
        }
        // SAFETY: CreateFileW returned a valid owned handle, closed by File.
        let file = unsafe { File::from_raw_handle(handle) };
        file_identity_for_file(&file)
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = path;
        Err("stable path identity unavailable on this platform".into())
    }
}

#[cfg(windows)]
fn windows_handle_identity(
    handle: std::os::windows::io::RawHandle,
) -> Result<FileIdentity, String> {
    use windows_sys::Win32::Storage::FileSystem::{
        FILE_ID_INFO, FileIdInfo, GetFileInformationByHandleEx,
    };
    let mut info: FILE_ID_INFO = unsafe { std::mem::zeroed() };
    // SAFETY: `info` is correctly sized writable storage for FILE_ID_INFO.
    let succeeded = unsafe {
        GetFileInformationByHandleEx(
            handle,
            FileIdInfo,
            (&mut info as *mut FILE_ID_INFO).cast(),
            std::mem::size_of::<FILE_ID_INFO>() as u32,
        )
    };
    if succeeded == 0 {
        return Err(std::io::Error::last_os_error().to_string());
    }
    let file_id = info.FileId.Identifier;
    if file_id == [0; 16] {
        return Err("filesystem does not expose a stable 128-bit file ID".into());
    }
    Ok(FileIdentity::Windows {
        volume_serial: info.VolumeSerialNumber,
        file_id,
    })
}

pub fn identity_supported(identity: &FileIdentity) -> bool {
    !matches!(identity, FileIdentity::Unsupported)
}

#[cfg(unix)]
pub(crate) fn ensure_same_unix_device(
    metadata: &Metadata,
    root_identity: &FileIdentity,
) -> Result<(), String> {
    use std::os::unix::fs::MetadataExt;
    match root_identity {
        FileIdentity::Unix { device, .. } if metadata.dev() == *device => Ok(()),
        FileIdentity::Unix { .. } => Err("resource crosses selected source filesystem".into()),
        _ => Err("stable source filesystem identity unavailable".into()),
    }
}

/// Treat every Windows reparse point like a symbolic link. Directory junctions
/// do not have to report `FileType::is_symlink()`, but traversing them could
/// escape the user's selected source tree.
pub fn is_link_or_reparse_point(metadata: &Metadata) -> bool {
    if metadata.file_type().is_symlink() {
        return true;
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        use windows_sys::Win32::Storage::FileSystem::FILE_ATTRIBUTE_REPARSE_POINT;
        metadata.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0
    }
    #[cfg(not(windows))]
    {
        false
    }
}

#[cfg(all(test, windows))]
mod windows_identity_tests {
    use super::{file_identity_for_file, file_identity_for_path, is_link_or_reparse_point};
    use std::fs::{self, File};
    use std::io::Write;
    use std::process::Command;
    use std::sync::atomic::{AtomicU64, Ordering};

    #[test]
    fn path_and_open_handle_report_the_same_windows_identity() {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let path = std::env::temp_dir().join(format!(
            "pm-windows-file-id-{}-{}.bin",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        let mut file = File::create(&path).unwrap();
        file.write_all(b"identity fixture").unwrap();
        let by_handle = file_identity_for_file(&file).unwrap();
        let by_path = file_identity_for_path(&path).unwrap();
        assert_eq!(by_handle, by_path);
        drop(file);
        fs::remove_file(path).unwrap();
    }

    #[test]
    fn directory_junction_is_classified_as_a_reparse_point() {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let root = std::env::temp_dir().join(format!(
            "pm-windows-junction-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        let target = root.join("target");
        let junction = root.join("junction");
        fs::create_dir_all(&target).unwrap();
        let command = format!(
            "mklink /J \"{}\" \"{}\"",
            junction.display(),
            target.display()
        );
        let status = Command::new("cmd.exe")
            .args(["/C", &command])
            .status()
            .unwrap();
        assert!(status.success(), "failed to create test junction");

        let metadata = fs::symlink_metadata(&junction).unwrap();
        assert!(is_link_or_reparse_point(&metadata));

        fs::remove_dir(&junction).unwrap();
        fs::remove_dir_all(root).unwrap();
    }
}

#[cfg(all(test, unix))]
mod unix_device_boundary_tests {
    use super::{ensure_same_unix_device, file_identity};
    use std::fs;
    use std::os::unix::fs::MetadataExt;

    #[test]
    fn a_foreign_mounted_filesystem_is_not_part_of_the_selected_source() {
        let selected = fs::metadata(std::env::temp_dir()).unwrap();
        let foreign = fs::metadata("/dev").unwrap();
        assert_ne!(selected.dev(), foreign.dev());
        let root_identity = file_identity(&selected);
        ensure_same_unix_device(&selected, &root_identity).unwrap();
        assert!(ensure_same_unix_device(&foreign, &root_identity).is_err());
    }
}
