use pm_source_fs::{
    RevalidationResult, Snapshot, SourceRootHandle, revalidate_snapshot_anchored,
    snapshot_unit_anchored,
};
use serde::Serialize;
use std::{
    collections::BTreeMap,
    fs,
    path::{Path, PathBuf},
};

#[derive(Serialize)]
pub struct CopyResult {
    pub matched: usize,
    pub missing: usize,
    pub changed: usize,
    pub extra: usize,
}
#[derive(Serialize)]
pub struct Report {
    pub schema_version: u32,
    pub source_files: usize,
    pub source_bytes: String,
    pub copies: [CopyResult; 2],
}

pub(crate) fn paths(root: &Path, relative: &Path, result: &mut Vec<PathBuf>) -> Result<(), String> {
    paths_with_limit(root, relative, result, 400_000, false)
}

pub(crate) fn organizer_paths(
    root: &Path,
    relative: &Path,
    result: &mut Vec<PathBuf>,
) -> Result<(), String> {
    paths_with_limit(root, relative, result, 400_000, true)
}

// Keep in sync with PhotoFolderOrganizer.excludesSystemEntry. This policy is
// used by the organizer's visual pass and opt-in system file exclusion.
fn excludes_system_entry(name: &std::ffi::OsStr) -> bool {
    let Some(name) = name.to_str() else {
        return false;
    };
    name.starts_with("._")
        || matches!(
            name.to_ascii_lowercase().as_str(),
            ".ds_store"
                | ".spotlight-v100"
                | ".trashes"
                | ".fseventsd"
                | ".temporaryitems"
                | ".documentrevisions-v100"
                | ".apdisk"
                | ".volumeicon.icns"
                | "desktop.ini"
                | "thumbs.db"
        )
}

fn check_file_count(count: usize) -> Result<(), String> {
    if count > 200_000 {
        return Err("comparison exceeds 200000 files".into());
    }
    Ok(())
}

fn paths_with_limit(
    root: &Path,
    relative: &Path,
    result: &mut Vec<PathBuf>,
    limit: usize,
    skip_system_entries: bool,
) -> Result<(), String> {
    fn walk(
        root: &Path,
        relative: &Path,
        result: &mut Vec<PathBuf>,
        remaining: &mut usize,
        skip_system_entries: bool,
    ) -> Result<(), String> {
        if relative.components().count() > 256 {
            return Err("comparison folder nesting exceeds limit".into());
        }
        for entry in fs::read_dir(root.join(relative)).map_err(|e| e.to_string())? {
            *remaining = remaining
                .checked_sub(1)
                .ok_or("comparison exceeds directory-entry budget")?;
            let entry = entry.map_err(|e| e.to_string())?;
            let name = entry.file_name();
            if skip_system_entries && excludes_system_entry(&name) {
                continue;
            }
            let kind = entry.file_type().map_err(|e| e.to_string())?;
            if skip_system_entries
                && kind.is_dir()
                && name
                    .to_str()
                    .is_some_and(|name| name.to_ascii_lowercase().ends_with(".photoslibrary"))
            {
                continue;
            }
            let path = relative.join(name);
            if kind.is_dir() {
                walk(root, &path, result, remaining, skip_system_entries)?;
            } else if kind.is_file() {
                result.push(path);
            } else if skip_system_entries {
                continue;
            } else {
                return Err("comparison contains a link or unsupported file".into());
            }
            check_file_count(result.len())?;
        }
        Ok(())
    }
    let mut remaining = limit;
    walk(root, relative, result, &mut remaining, skip_system_entries)
}

fn collect(
    root: &SourceRootHandle,
    skip_system_entries: bool,
) -> Result<BTreeMap<PathBuf, Snapshot>, String> {
    let mut names = Vec::new();
    if skip_system_entries {
        organizer_paths(root.root(), Path::new(""), &mut names)?;
    } else {
        paths(root.root(), Path::new(""), &mut names)?;
    }
    names
        .into_iter()
        .map(|name| snapshot_unit_anchored(root, &name).map(|snapshot| (name, snapshot)))
        .collect()
}

#[allow(dead_code)]
pub fn compare(origin: &Path, first: &Path, second: &Path) -> Result<Report, String> {
    compare_with_filter(origin, first, second, false)
}

pub fn compare_with_filter(
    origin: &Path,
    first: &Path,
    second: &Path,
    skip_system_entries: bool,
) -> Result<Report, String> {
    compare_with_checkpoint_and_filter(origin, first, second, skip_system_entries, || {})
}

#[allow(dead_code)]
fn compare_with_checkpoint(
    origin: &Path,
    first: &Path,
    second: &Path,
    checkpoint: impl FnOnce(),
) -> Result<Report, String> {
    compare_with_checkpoint_and_filter(origin, first, second, false, checkpoint)
}

fn compare_with_checkpoint_and_filter(
    origin: &Path,
    first: &Path,
    second: &Path,
    skip_system_entries: bool,
    checkpoint: impl FnOnce(),
) -> Result<Report, String> {
    let roots = [
        SourceRootHandle::open(origin)?,
        SourceRootHandle::open(first)?,
        SourceRootHandle::open(second)?,
    ];
    for i in 0..3 {
        for j in i + 1..3 {
            if roots[i].identity() == roots[j].identity()
                || roots[i].root().starts_with(roots[j].root())
                || roots[j].root().starts_with(roots[i].root())
            {
                return Err(
                    "comparison folders must be separate and must not contain one another".into(),
                );
            }
        }
    }
    let inventories = [
        collect(&roots[0], skip_system_entries)?,
        collect(&roots[1], skip_system_entries)?,
        collect(&roots[2], skip_system_entries)?,
    ];
    let source = &inventories[0];
    if source.is_empty() {
        return Err("origin folder contains no regular files".into());
    }
    let compare_copy = |copy: &BTreeMap<PathBuf, Snapshot>| {
        let mut result = CopyResult {
            matched: 0,
            missing: 0,
            changed: 0,
            extra: 0,
        };
        for (name, original) in source {
            match copy.get(name) {
                None => result.missing += 1,
                Some(item)
                    if item.byte_size == original.byte_size && item.sha256 == original.sha256 =>
                {
                    result.matched += 1
                }
                Some(_) => result.changed += 1,
            }
        }
        result.extra = copy
            .keys()
            .filter(|name| !source.contains_key(*name))
            .count();
        result
    };
    let copies = [compare_copy(&inventories[1]), compare_copy(&inventories[2])];
    checkpoint();
    for (root, items) in roots.iter().zip(&inventories) {
        for item in items.values() {
            if revalidate_snapshot_anchored(root, item) != RevalidationResult::Unchanged {
                return Err("files changed during comparison; run again".into());
            }
        }
        let mut names = Vec::new();
        if skip_system_entries {
            organizer_paths(root.root(), Path::new(""), &mut names)?;
        } else {
            paths(root.root(), Path::new(""), &mut names)?;
        }
        names.sort();
        if names != items.keys().cloned().collect::<Vec<_>>() {
            return Err("folder contents changed during comparison".into());
        }
        root.check_root()?;
    }
    let bytes = source.values().try_fold(0u64, |sum, item| {
        sum.checked_add(item.byte_size).ok_or("byte count overflow")
    })?;
    Ok(Report {
        schema_version: 1,
        source_files: source.len(),
        source_bytes: bytes.to_string(),
        copies,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn organizer_excludes_system_entries_but_full_folder_verification_keeps_them() {
        let root = tempfile::tempdir().unwrap();
        let names = [
            ".Spotlight-V100",
            ".Trashes",
            ".fseventsd",
            ".TemporaryItems",
            ".DocumentRevisions-V100",
        ];
        for name in names {
            fs::create_dir(root.path().join(name)).unwrap();
            fs::write(root.path().join(name).join("system.jpg"), b"system").unwrap();
        }
        fs::create_dir(root.path().join(".hidden")).unwrap();
        fs::write(root.path().join(".hidden/kept.jpg"), b"hidden photo").unwrap();
        fs::write(root.path().join("photo.jpg"), b"photo").unwrap();
        fs::write(root.path().join("._photo.jpg"), b"AppleDouble").unwrap();
        fs::write(root.path().join(".DS_Store"), b"Finder").unwrap();
        fs::create_dir(root.path().join("System.photoslibrary")).unwrap();
        fs::write(
            root.path().join("System.photoslibrary/resource.jpg"),
            b"Photos resource",
        )
        .unwrap();
        let mut full = Vec::new();
        paths(root.path(), Path::new(""), &mut full).unwrap();
        assert_eq!(full.len(), 10);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            for name in names {
                fs::set_permissions(root.path().join(name), fs::Permissions::from_mode(0o0))
                    .unwrap();
            }
            fs::set_permissions(
                root.path().join("System.photoslibrary"),
                fs::Permissions::from_mode(0o0),
            )
            .unwrap();
        }
        let mut photos = Vec::new();
        let result = organizer_paths(root.path(), Path::new(""), &mut photos);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            for name in names {
                fs::set_permissions(root.path().join(name), fs::Permissions::from_mode(0o700))
                    .unwrap();
            }
            fs::set_permissions(
                root.path().join("System.photoslibrary"),
                fs::Permissions::from_mode(0o700),
            )
            .unwrap();
        }
        result.unwrap();
        photos.sort();
        assert_eq!(
            photos,
            vec![
                PathBuf::from(".hidden/kept.jpg"),
                PathBuf::from("photo.jpg")
            ]
        );
    }
    #[cfg(unix)]
    #[test]
    fn organizer_rejects_unreadable_photo_folders_and_skips_symlinks() {
        use std::os::unix::fs::PermissionsExt;
        let root = tempfile::tempdir().unwrap();
        let photos = root.path().join("Photos");
        fs::create_dir(&photos).unwrap();
        fs::write(photos.join("photo.jpg"), b"photo").unwrap();
        fs::set_permissions(&photos, fs::Permissions::from_mode(0o0)).unwrap();
        let result = organizer_paths(root.path(), Path::new(""), &mut Vec::new());
        fs::set_permissions(&photos, fs::Permissions::from_mode(0o700)).unwrap();
        assert!(result.is_err());
        std::os::unix::fs::symlink(photos.join("photo.jpg"), root.path().join("link.jpg")).unwrap();
        let mut paths = Vec::new();
        assert!(organizer_paths(root.path(), Path::new(""), &mut paths).is_ok());
        assert_eq!(paths, vec![PathBuf::from("Photos/photo.jpg")]);
    }
    #[test]
    fn file_limit_accepts_200000_and_rejects_next_file() {
        assert!(check_file_count(200_000).is_ok());
        assert_eq!(
            check_file_count(200_001).unwrap_err(),
            "comparison exceeds 200000 files"
        );
    }

    #[test]
    fn rejects_changed_bytes_added_paths_and_replaced_roots_before_reporting() {
        for fault in 0..4 {
            let base = tempfile::tempdir().unwrap();
            let folders: Vec<_> = ["origin", "first", "second"]
                .iter()
                .map(|name| {
                    let p = base.path().join(name);
                    fs::create_dir(&p).unwrap();
                    fs::write(p.join("photo.bin"), b"before").unwrap();
                    p
                })
                .collect();
            let result =
                compare_with_checkpoint(&folders[0], &folders[1], &folders[2], || match fault {
                    0 => fs::write(folders[0].join("photo.bin"), b"after!").unwrap(),
                    1 => fs::write(folders[1].join("new.bin"), b"new").unwrap(),
                    2 => fs::remove_file(folders[2].join("photo.bin")).unwrap(),
                    _ => {
                        fs::rename(&folders[2], base.path().join("previous")).unwrap();
                        fs::create_dir(&folders[2]).unwrap();
                        fs::write(folders[2].join("photo.bin"), b"before").unwrap();
                    }
                });
            assert!(
                result.is_err(),
                "fault {fault} must not publish comparison results"
            );
        }
    }

    #[test]
    fn empty_directories_are_included_in_the_enumeration_budget() {
        let root = tempfile::tempdir().unwrap();
        for number in 0..4 {
            fs::create_dir(root.path().join(format!("empty-{number}"))).unwrap();
        }
        let mut names = Vec::new();
        assert!(paths_with_limit(root.path(), Path::new(""), &mut names, 3, false).is_err());
        assert!(paths_with_limit(root.path(), Path::new(""), &mut names, 4, false).is_ok());
        assert!(names.is_empty());
    }
    #[test]
    fn compares_bytes_and_reports_missing_changed_extra_without_writes() {
        let base = tempfile::tempdir().unwrap();
        let folders: Vec<_> = ["origin", "first", "second"]
            .iter()
            .map(|name| {
                let p = base.path().join(name);
                fs::create_dir(&p).unwrap();
                p
            })
            .collect();
        for p in &folders {
            fs::write(p.join("same.jpg"), b"same bytes").unwrap();
        }
        fs::write(folders[0].join("missing.jpg"), b"missing").unwrap();
        fs::write(folders[0].join("changed.jpg"), b"old").unwrap();
        fs::write(folders[1].join("changed.jpg"), b"new").unwrap();
        fs::write(folders[1].join("extra.jpg"), b"extra").unwrap();
        let report = compare(&folders[0], &folders[1], &folders[2]).unwrap();
        assert_eq!(
            (
                report.copies[0].matched,
                report.copies[0].missing,
                report.copies[0].changed,
                report.copies[0].extra
            ),
            (1, 1, 1, 1)
        );
        assert_eq!(report.copies[1].missing, 2);
        assert_eq!(fs::read(folders[0].join("changed.jpg")).unwrap(), b"old");
        assert!(compare(&folders[0], &folders[0], &folders[2]).is_err());
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(folders[0].join("same.jpg"), folders[2].join("linked.jpg"))
                .unwrap();
            assert!(compare(&folders[0], &folders[1], &folders[2]).is_err());
        }
    }

    #[test]
    fn compare_with_filter_ignores_system_metadata_files() {
        let base = tempfile::tempdir().unwrap();
        let folders: Vec<_> = ["origin", "first", "second"]
            .iter()
            .map(|name| {
                let p = base.path().join(name);
                fs::create_dir(&p).unwrap();
                p
            })
            .collect();
        for p in &folders {
            fs::write(p.join("photo.jpg"), b"photo content").unwrap();
        }
        fs::write(folders[0].join(".DS_Store"), b"Finder origin").unwrap();
        fs::write(folders[1].join(".DS_Store"), b"Finder first modified").unwrap();
        fs::write(folders[2].join("desktop.ini"), b"[ViewState]").unwrap();

        let raw = compare(&folders[0], &folders[1], &folders[2]).unwrap();
        assert_eq!(raw.copies[0].matched, 1);
        assert_eq!(raw.copies[0].changed, 1);

        let filtered = compare_with_filter(&folders[0], &folders[1], &folders[2], true).unwrap();
        assert_eq!(filtered.source_files, 1);
        assert_eq!(filtered.copies[0].matched, 1);
        assert_eq!(filtered.copies[0].changed, 0);
        assert_eq!(filtered.copies[0].missing, 0);
        assert_eq!(filtered.copies[0].extra, 0);
        assert_eq!(filtered.copies[1].matched, 1);
        assert_eq!(filtered.copies[1].changed, 0);
        assert_eq!(filtered.copies[1].missing, 0);
        assert_eq!(filtered.copies[1].extra, 0);
    }
}
