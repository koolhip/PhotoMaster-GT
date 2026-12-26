//! Read-only duplicate analysis over the app's versioned, content-hashed inventory.
//! Metadata is checked here; the app revalidates content before publishing and
//! before any mutation. This command never hashes source payloads or mutates them.
use crate::{photo_compare, photo_pixels, photo_worker::Worker};
use pm_source_fs::{Snapshot, SourceRootHandle, identity::FileIdentity};
use serde::Deserialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashSet};
use std::fs::OpenOptions;
use std::io::Read;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};

#[derive(Deserialize)]
struct RootID {
    device: i64,
    inode: u64,
}
#[derive(Deserialize)]
struct Stamp {
    seconds: i64,
    nanos: i64,
}
#[derive(Deserialize)]
struct Entry {
    root: usize,
    path: String,
    digest: String,
    size: i64,
    device: i64,
    inode: u64,
    modified: Stamp,
    changed: Stamp,
}
#[derive(Deserialize)]
struct Inventory {
    schema_version: u32,
    session_id: String,
    roots: Vec<PathBuf>,
    root_ids: Vec<RootID>,
    files: Vec<Entry>,
}
fn device(value: i64) -> u64 {
    value as u32 as u64
}
impl Entry {
    fn snapshot(&self) -> Result<Snapshot, String> {
        if self.size < 0
            || self.digest.len() != 64
            || !self
                .digest
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
            || self
                .path
                .split('/')
                .any(|p| p.is_empty() || p == "." || p == ".." || p.contains('\0'))
            || !(0..1_000_000_000).contains(&self.modified.nanos)
            || !(0..1_000_000_000).contains(&self.changed.nanos)
        {
            return Err("invalid organization file snapshot".into());
        }
        Ok(Snapshot {
            relative_path: PathBuf::from(&self.path),
            identity: FileIdentity::Unix {
                device: device(self.device),
                inode: self.inode,
            },
            byte_size: self.size as u64,
            modified_ns: i128::from(self.modified.seconds) * 1_000_000_000
                + i128::from(self.modified.nanos),
            sha256: self.digest.clone(),
        })
    }
    fn check(&self, root: &SourceRootHandle) -> Result<(), String> {
        let file = root.open_file(Path::new(&self.path))?;
        let meta = file.metadata().map_err(|e| e.to_string())?;
        if meta.dev() != device(self.device)
            || meta.ino() != self.inode
            || meta.len() != self.size as u64
            || meta.mtime() != self.modified.seconds
            || meta.mtime_nsec() != self.modified.nanos
            || meta.ctime() != self.changed.seconds
            || meta.ctime_nsec() != self.changed.nanos
        {
            return Err("organization source changed; scan again".into());
        }
        Ok(())
    }
    fn id(&self) -> String {
        format!("{}:{}", self.root, self.path)
    }
}

pub fn run(
    path: &Path,
    expected: &str,
    helper: Option<&Path>,
    cache: Option<&Path>,
    progress: &mut impl FnMut(&str, usize, usize),
    emit: &mut impl FnMut(&Value) -> Result<(), String>,
) -> Result<(), String> {
    let mut input = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC | libc::O_NONBLOCK)
        .open(path)
        .map_err(|e| e.to_string())?;
    let metadata = input.metadata().map_err(|e| e.to_string())?;
    // SAFETY: geteuid has no arguments or memory side effects.
    if !metadata.is_file()
        || metadata.uid() != unsafe { libc::geteuid() }
        || metadata.mode() & 0o077 != 0
        || metadata.len() > 256 * 1024 * 1024
    {
        return Err("inventory must be a bounded owner-private regular file".into());
    }
    let mut bytes = Vec::new();
    Read::by_ref(&mut input)
        .take(256 * 1024 * 1024 + 1)
        .read_to_end(&mut bytes)
        .map_err(|e| e.to_string())?;
    if format!("{:x}", Sha256::digest(&bytes)) != expected {
        return Err("inventory checksum mismatch".into());
    }
    let inventory: Inventory = serde_json::from_slice(&bytes).map_err(|e| e.to_string())?;
    if inventory.schema_version != 1
        || inventory.roots.is_empty()
        || inventory.root_ids.len() != inventory.roots.len()
        || inventory.files.len() > 400_000
        || inventory.session_id.is_empty()
        || inventory.session_id.len() > 128
    {
        return Err("unsupported organization inventory version or limits".into());
    }
    let roots = inventory
        .roots
        .iter()
        .map(|p| SourceRootHandle::open(p))
        .collect::<Result<Vec<_>, _>>()?;
    for (root, id) in roots.iter().zip(&inventory.root_ids) {
        if root.identity()
            != &(FileIdentity::Unix {
                device: device(id.device),
                inode: id.inode,
            })
        {
            return Err("organization root changed".into());
        }
    }
    for (i, root) in roots.iter().enumerate() {
        for other in &roots[..i] {
            if root.identity() == other.identity()
                || root.root().starts_with(other.root())
                || other.root().starts_with(root.root())
            {
                return Err("organization roots overlap".into());
            }
        }
    }
    let mut counts = vec![0usize; roots.len()];
    let mut ids = HashSet::new();
    let mut representatives = BTreeMap::new();
    let mut snapshots = Vec::with_capacity(inventory.files.len());
    for (i, file) in inventory.files.iter().enumerate() {
        let root = roots
            .get(file.root)
            .ok_or("invalid organization root slot")?;
        counts[file.root] += 1;
        if counts[file.root] > 200_000 || !ids.insert(file.id()) {
            return Err("organization file limit or duplicate path".into());
        }
        let snapshot = file.snapshot()?;
        file.check(root)?;
        representatives
            .entry((snapshot.byte_size, snapshot.sha256.clone()))
            .or_insert(i);
        snapshots.push(snapshot);
    }
    let session = &inventory.session_id;
    emit(
        &json!({"event":"begin","schema_version":1,"session_id":session,"source_files":inventory.files.len()}),
    )?;
    let mut worker = Worker::new(helper, cache, &roots)?;
    let mut index = photo_pixels::Index::default();
    let mut pairs = 0usize;
    let total = representatives.len();
    let mut done = 0usize;
    for &i in representatives.values() {
        let file = &inventory.files[i];
        let root = &roots[file.root];
        let snapshot = &snapshots[i];
        file.check(root)?;
        if !photo_compare::image_file(root, snapshot)? {
            done += 1;
            progress("Analyzing photos", done, total);
            continue;
        }
        let frame = match worker.load(root, snapshot) {
            Ok(value) => value,
            Err(error) => {
                let kind = if worker.last_exit_code == Some(61)
                    || error == "encoded_image_limit"
                    || error == "image_analysis_unavailable"
                {
                    "visualUnsupported"
                } else if error == "comparison_scratch_limit" {
                    "searchLimited"
                } else {
                    "previewFailed"
                };
                emit(
                    &json!({"event":"issue","schema_version":1,"session_id":session,"root":file.root,"path":file.path,"kind":kind,"detail":error}),
                )?;
                done += 1;
                progress("Analyzing photos", done, total);
                continue;
            }
        };
        let features = frame.features();
        let query = index.query(&features, 256, 64);
        if query.limited || !features.distinctive {
            emit(
                &json!({"event":"issue","schema_version":1,"session_id":session,"root":file.root,"path":file.path,"kind":"searchLimited","detail":"유사 판정 정보 또는 후보 비교 범위가 제한되었습니다."}),
            )?;
        }
        for candidate in query.ids {
            if pairs >= 10_000 {
                emit(
                    &json!({"event":"issue","schema_version":1,"session_id":session,"root":file.root,"path":file.path,"kind":"searchLimited","detail":"유사 후보 10,000쌍까지 표시합니다."}),
                )?;
                break;
            }
            let other = &inventory.files[candidate];
            other.check(&roots[other.root])?;
            let other_frame = worker.load(&roots[other.root], &snapshots[candidate])?;
            if photo_pixels::detail(&frame, &other_frame).accepted {
                emit(
                    &json!({"event":"candidate","schema_version":1,"session_id":session,"first":other.id(),"second":file.id(),"reason":"회전·축소·재압축한 사진일 수 있습니다. 직접 비교한 뒤 사본 처리를 선택하세요."}),
                )?;
                pairs += 1;
            }
        }
        index.insert(&features, i);
        file.check(root)?;
        done += 1;
        progress("Analyzing photos", done, total);
    }
    progress("Checking changes", 0, inventory.files.len());
    for (i, file) in inventory.files.iter().enumerate() {
        file.check(&roots[file.root])?;
        progress("Checking changes", i + 1, inventory.files.len());
    }
    for root in &roots {
        root.check_root()?;
    }
    emit(
        &json!({"event":"complete","schema_version":1,"session_id":session,"source_files":inventory.files.len(),
                "candidate_pairs":pairs,"decoded_images":worker.decoded,"cache_hits":worker.cache_hits,"source_hash_reads":0}),
    )?;
    Ok(())
}
