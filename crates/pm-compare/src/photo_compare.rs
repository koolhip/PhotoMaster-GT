//! Informational photo relationships only; no storage product dependencies.
use crate::folder_compare::{organizer_paths, paths};
use crate::photo_pixels::{self, Features, Index};
use crate::photo_worker::Worker;
use pm_source_fs::{
    RevalidationResult, Snapshot, SourceRootHandle, revalidate_snapshot_anchored,
    snapshot_unit_anchored,
};
use serde::Serialize;
use std::{
    collections::{BTreeMap, HashMap},
    io::Read,
    path::{Path, PathBuf},
};

pub const VERSION: &str = "photo-relations-v1";
const LOCATION_LIMIT: usize = 64;
#[derive(Clone, Debug, Serialize)]
pub struct Match {
    pub path: String,
    pub sha256: String,
    pub reason: String,
    pub detail: Option<photo_pixels::Detail>,
}
#[derive(Clone, Debug, Serialize)]
pub struct Item {
    pub event: String,
    pub copy_index: usize,
    pub origin_path: String,
    pub origin_sha256: String,
    pub relation: String,
    pub matches: Vec<Match>,
    pub locations_total: usize,
    pub reason: String,
}
#[derive(Default, Serialize)]
pub struct Counts {
    pub exact: usize,
    pub transformed: usize,
    pub review: usize,
    pub absent: usize,
}
#[derive(Serialize)]
pub struct Summary {
    pub event: String,
    pub schema_version: u32,
    pub algorithm_version: String,
    pub source_files: usize,
    pub source_bytes: String,
    pub copies: Vec<Counts>,
    pub preprocessing_version: String,
    pub cache_hits: usize,
    pub decoded_images: usize,
}
fn name(path: &Path) -> Result<String, String> {
    path.to_str()
        .map(str::to_owned)
        .ok_or_else(|| "comparison requires UTF-8 relative paths".into())
}
fn equal_bytes(
    a: &SourceRootHandle,
    ap: &Path,
    b: &SourceRootHandle,
    bp: &Path,
) -> Result<bool, String> {
    let mut a = a.open_file(ap)?;
    let mut b = b.open_file(bp)?;
    let mut aa = [0u8; 64 * 1024];
    let mut bb = [0u8; 64 * 1024];
    loop {
        // Fill chunks to make comparison independent of short reads.
        let fill = |f: &mut std::fs::File, buf: &mut [u8]| -> Result<usize, String> {
            let mut n = 0;
            while n < buf.len() {
                let k = f.read(&mut buf[n..]).map_err(|e| e.to_string())?;
                if k == 0 {
                    break;
                }
                n += k;
            }
            Ok(n)
        };
        let an = fill(&mut a, &mut aa)?;
        let bn = fill(&mut b, &mut bb)?;
        if an != bn || aa[..an] != bb[..bn] {
            return Ok(false);
        }
        if an == 0 {
            return Ok(true);
        }
    }
}
fn image_name(path: &Path) -> bool {
    matches!(
        path.extension()
            .and_then(|x| x.to_str())
            .unwrap_or("")
            .to_ascii_lowercase()
            .as_str(),
        "jpg" | "jpeg" | "png" | "heic" | "heif"
    )
}

pub(crate) fn image_file(root: &SourceRootHandle, snapshot: &Snapshot) -> Result<bool, String> {
    if image_name(&snapshot.relative_path) {
        return Ok(true);
    }
    let ext = snapshot
        .relative_path
        .extension()
        .and_then(|x| x.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    if [
        "dng", "cr2", "cr3", "nef", "arw", "raf", "rw2", "orf", "srw", "avif", "tiff", "tif",
        "gif", "bmp", "webp",
    ]
    .contains(&ext.as_str())
    {
        return Ok(true);
    }
    let mut f = root.open_file(&snapshot.relative_path)?;
    let mut h = [0; 32];
    let n = f.read(&mut h).map_err(|e| e.to_string())?;
    let h = &h[..n];
    Ok(h.starts_with(b"\x89PNG\r\n\x1a\n")
        || h.starts_with(b"\xff\xd8")
        || h.starts_with(b"GIF8")
        || h.starts_with(b"II*\0")
        || h.starts_with(b"MM\0*")
        || (h.len() >= 12
            && &h[4..8] == b"ftyp"
            && h.windows(4)
                .any(|b| [b"heic".as_slice(), b"heix", b"avif"].contains(&b))))
}

fn managed_duplicate_folder(root: &SourceRootHandle) -> bool {
    let mut marker = Vec::new();
    root.open_file(Path::new("중복사진/.photomaster-duplicates"))
        .and_then(|file| {
            file.take(128)
                .read_to_end(&mut marker)
                .map_err(|e| e.to_string())
        })
        .is_ok()
        && marker == b"PhotoMaster duplicate folder v1\n"
}

#[allow(dead_code)]
pub fn run(
    origin: &Path,
    first: &Path,
    second: &Path,
    helper: Option<&Path>,
    cache: Option<&Path>,
    progress: &mut impl FnMut(&str, usize, usize),
    emit: &mut impl FnMut(&serde_json::Value) -> Result<(), String>,
) -> Result<(), String> {
    run_with_options(origin, first, second, helper, cache, false, progress, emit)
}

#[allow(clippy::too_many_arguments)]
pub fn run_with_options(
    origin: &Path,
    first: &Path,
    second: &Path,
    helper: Option<&Path>,
    cache: Option<&Path>,
    exclude_system: bool,
    progress: &mut impl FnMut(&str, usize, usize),
    emit: &mut impl FnMut(&serde_json::Value) -> Result<(), String>,
) -> Result<(), String> {
    run_roots_with_options(
        &[origin, first, second],
        false,
        exclude_system,
        helper,
        cache,
        progress,
        emit,
        || {},
    )
}

// The extra argument is a source-mutation fault injection checkpoint.
#[allow(dead_code)]
#[allow(clippy::too_many_arguments)]
fn run_with_checkpoint(
    origin: &Path,
    first: &Path,
    second: &Path,
    helper: Option<&Path>,
    cache: Option<&Path>,
    progress: &mut impl FnMut(&str, usize, usize),
    emit: &mut impl FnMut(&serde_json::Value) -> Result<(), String>,
    checkpoint: impl FnOnce(),
) -> Result<(), String> {
    run_roots_with_options(
        &[origin, first, second],
        false,
        false,
        helper,
        cache,
        progress,
        emit,
        checkpoint,
    )
}

#[allow(dead_code)]
pub fn duplicates(
    origin: &Path,
    helper: Option<&Path>,
    cache: Option<&Path>,
    progress: &mut impl FnMut(&str, usize, usize),
    emit: &mut impl FnMut(&serde_json::Value) -> Result<(), String>,
) -> Result<(), String> {
    duplicates_with_options(origin, helper, cache, false, progress, emit)
}

pub fn duplicates_with_options(
    origin: &Path,
    helper: Option<&Path>,
    cache: Option<&Path>,
    exclude_system: bool,
    progress: &mut impl FnMut(&str, usize, usize),
    emit: &mut impl FnMut(&serde_json::Value) -> Result<(), String>,
) -> Result<(), String> {
    run_roots_with_options(
        &[origin],
        false,
        exclude_system,
        helper,
        cache,
        progress,
        emit,
        || {},
    )
}

/// Candidate review for the organizer: exact groups are handled separately.
/// Skip byte-identical candidates so a duplicate group cannot hide a variant.
pub fn visual_candidates(
    inputs: &[&Path],
    helper: Option<&Path>,
    cache: Option<&Path>,
    progress: &mut impl FnMut(&str, usize, usize),
    emit: &mut impl FnMut(&serde_json::Value) -> Result<(), String>,
) -> Result<(), String> {
    run_roots_with_options(inputs, true, true, helper, cache, progress, emit, || {})
}

#[allow(dead_code)]
#[allow(clippy::too_many_arguments)]
fn run_roots(
    inputs: &[&Path],
    visual_only: bool,
    helper: Option<&Path>,
    cache: Option<&Path>,
    progress: &mut impl FnMut(&str, usize, usize),
    emit: &mut impl FnMut(&serde_json::Value) -> Result<(), String>,
    checkpoint: impl FnOnce(),
) -> Result<(), String> {
    run_roots_with_options(
        inputs,
        visual_only,
        false,
        helper,
        cache,
        progress,
        emit,
        checkpoint,
    )
}

#[allow(clippy::too_many_arguments)]
fn run_roots_with_options(
    inputs: &[&Path],
    visual_only: bool,
    exclude_system: bool,
    helper: Option<&Path>,
    cache: Option<&Path>,
    progress: &mut impl FnMut(&str, usize, usize),
    emit: &mut impl FnMut(&serde_json::Value) -> Result<(), String>,
    checkpoint: impl FnOnce(),
) -> Result<(), String> {
    let single = inputs.len() == 1;
    let copies = if single { 1 } else { 2 };
    let roots = inputs
        .iter()
        .map(|path| SourceRootHandle::open(path))
        .collect::<Result<Vec<_>, _>>()?;
    for i in 0..roots.len() {
        for j in i + 1..roots.len() {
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
    let mut worker = Worker::new(helper, cache, &roots)?;
    let listing_paths = if visual_only || exclude_system {
        organizer_paths
    } else {
        paths
    };
    progress("Reading files", 0, 0);
    let mut listings = Vec::new();
    for root in &roots {
        let mut listing = Vec::new();
        listing_paths(root.root(), Path::new(""), &mut listing)?;
        if visual_only {
            // Match the organizer's managed output exclusion; ordinary compare
            // and duplicate commands retain their existing full-folder contract.
            if managed_duplicate_folder(root) {
                listing.retain(|p| !p.starts_with("중복사진"));
            }
        }
        listing.sort();
        for p in &listing {
            name(p)?;
        }
        listings.push(listing);
    }
    if listings[0].is_empty() {
        return Err("origin folder contains no regular files".into());
    }
    let total = listings.iter().map(Vec::len).sum();
    let mut inventories = Vec::new();
    let mut current = 0;
    for (root, listing) in roots.iter().zip(&listings) {
        let mut items = BTreeMap::new();
        for path in listing {
            items.insert(path.clone(), snapshot_unit_anchored(root, path)?);
            current += 1;
            progress("Reading files", current, total);
        }
        inventories.push(items);
    }
    let mut photo_paths = Vec::new();
    for (root, inventory) in roots.iter().zip(&inventories) {
        let mut paths = std::collections::BTreeSet::new();
        for snapshot in inventory.values() {
            if image_file(root, snapshot)? {
                paths.insert(snapshot.relative_path.clone());
            }
        }
        photo_paths.push(paths);
    }
    let total_images = photo_paths.iter().map(|p| p.len()).sum();
    progress("Analyzing photos", 0, total_images);
    let mut features: HashMap<(u64, String), Result<Features, String>> = HashMap::new();
    let mut done_images = 0;
    for (i, (root, inventory)) in roots.iter().zip(&inventories).enumerate() {
        for snapshot in inventory
            .values()
            .filter(|s| photo_paths[i].contains(&s.relative_path))
        {
            let key = (snapshot.byte_size, snapshot.sha256.clone());
            features
                .entry(key)
                .or_insert_with(|| worker.load(root, snapshot).map(|f| f.features()));
            done_images += 1;
            progress("Analyzing photos", done_images, total_images);
        }
    }
    let location_limit = (200_000 / (inventories[0].len() * 2)).clamp(1, LOCATION_LIMIT);
    let mut evidence_count = 0usize;
    let mut counts: Vec<_> = (0..copies).map(|_| Counts::default()).collect();
    let mut done = 0;
    let total = inventories[0].len() * copies;
    progress("Checking candidates", 0, total);
    for (ci, count) in counts.iter_mut().enumerate() {
        let target = if single { 0 } else { ci + 1 };
        let mut index: HashMap<(u64, String), Vec<&Snapshot>> = HashMap::new();
        for item in inventories[target].values().filter(|_| !visual_only) {
            index
                .entry((item.byte_size, item.sha256.clone()))
                .or_default()
                .push(item);
        }
        let mut visual = Index::default();
        let mut visual_items = Vec::new();
        let mut copy_incomplete = false;
        let mut visual_digests = std::collections::HashSet::new();
        for candidate in inventories[target]
            .values()
            .filter(|s| photo_paths[target].contains(&s.relative_path))
        {
            if visual_only
                && !visual_digests.insert((candidate.byte_size, candidate.sha256.clone()))
            {
                continue;
            }
            match features.get(&(candidate.byte_size, candidate.sha256.clone())) {
                Some(Ok(f)) if f.distinctive => {
                    visual.insert(f, visual_items.len());
                    visual_items.push(candidate);
                }
                _ => copy_incomplete = true,
            }
        }
        let mut verified: HashMap<(u64, String), (PathBuf, Vec<Match>, usize)> = HashMap::new();
        for original in inventories[0].values() {
            let key = (original.byte_size, original.sha256.clone());
            let mut item = Item {
                event: "item".into(),
                copy_index: ci,
                origin_path: name(&original.relative_path)?,
                origin_sha256: original.sha256.clone(),
                relation: "absent".into(),
                matches: vec![],
                locations_total: 0,
                reason: "no_matching_file".into(),
            };
            if let Some((representative, matches, count)) = verified.get(&key) {
                // In a single folder, every member was already byte-compared
                // with the representative when this group was first visited.
                if !single
                    && !equal_bytes(
                        &roots[0],
                        &original.relative_path,
                        &roots[0],
                        representative,
                    )?
                {
                    return Err("hash group byte mismatch; comparison aborted".into());
                }
                item.matches = matches.clone();
                item.locations_total = *count;
            } else if let Some(candidates) =
                index.get(&key).filter(|group| !single || group.len() > 1)
            {
                for candidate in candidates {
                    // Keep the representative in the shared list for other
                    // members, but never open a file twice to compare it to itself.
                    let is_self = single && candidate.relative_path == original.relative_path;
                    if !is_self
                        && !equal_bytes(
                            &roots[0],
                            &original.relative_path,
                            &roots[target],
                            &candidate.relative_path,
                        )?
                    {
                        return Err("hash group byte mismatch; comparison aborted".into());
                    }
                    item.locations_total += 1;
                    if item.matches.len() < location_limit + usize::from(single) {
                        item.matches.push(Match {
                            path: name(&candidate.relative_path)?,
                            sha256: candidate.sha256.clone(),
                            reason: "full_bytes_equal".into(),
                            detail: None,
                        });
                    }
                }
                verified.insert(
                    key,
                    (
                        original.relative_path.clone(),
                        item.matches.clone(),
                        item.locations_total,
                    ),
                );
            }
            if single {
                item.locations_total = item.locations_total.saturating_sub(1);
                item.matches.retain(|m| m.path != item.origin_path);
                item.matches.truncate(location_limit);
            }
            if item.locations_total > 0 {
                item.relation = "exact".into();
                item.reason = "full_bytes_equal".into();
                count.exact += 1;
            } else if photo_paths[0].contains(&original.relative_path) {
                match features.get(&(original.byte_size, original.sha256.clone())) {
                    Some(Ok(f)) if f.distinctive => {
                        let query = visual.query(f, 8192, 64);
                        let mut ambiguous = query.limited || copy_incomplete;
                        let original_frame = worker.load(&roots[0], original)?;
                        let mut memoized_detail: HashMap<(u64, String), photo_pixels::Detail> =
                            HashMap::new();
                        for id in query.ids {
                            let candidate = visual_items[id];
                            if (single && candidate.relative_path == original.relative_path)
                                || (visual_only
                                    && candidate.byte_size == original.byte_size
                                    && candidate.sha256 == original.sha256)
                            {
                                continue;
                            }
                            let cand_key = (candidate.byte_size, candidate.sha256.clone());
                            let detail = if let Some(d) = memoized_detail.get(&cand_key) {
                                d.clone()
                            } else {
                                let candidate_frame = worker.load(&roots[target], candidate)?;
                                let d = photo_pixels::detail(&original_frame, &candidate_frame);
                                memoized_detail.insert(cand_key, d.clone());
                                d
                            };
                            if detail.ssim < 0. {
                                continue;
                            }
                            let accepted = detail.accepted;
                            if !accepted {
                                ambiguous = true;
                            }
                            item.matches.push(Match {
                                path: name(&candidate.relative_path)?,
                                sha256: candidate.sha256.clone(),
                                reason: if accepted {
                                    "aligned_visual_candidate"
                                } else {
                                    "local_or_color_difference"
                                }
                                .into(),
                                detail: Some(detail),
                            });
                        }
                        item.locations_total = item.matches.len();
                        // Search truncation always wins over a possible match.
                        if !query.limited
                            && item
                                .matches
                                .iter()
                                .any(|m| m.detail.as_ref().is_some_and(|d| d.accepted))
                        {
                            item.relation = "transformed".into();
                            item.reason = "visual_candidate_not_identity".into();
                            count.transformed += 1;
                        } else if ambiguous || !item.matches.is_empty() {
                            item.relation = "review".into();
                            item.reason = if query.limited {
                                "candidate_search_limit"
                            } else if copy_incomplete {
                                "comparison_analysis_incomplete"
                            } else {
                                "local_or_color_difference"
                            }
                            .into();
                            count.review += 1;
                        } else {
                            item.reason = "no_visual_candidate".into();
                            count.absent += 1;
                        }
                    }
                    other => {
                        item.relation = "review".into();
                        item.reason = match other {
                            Some(Err(reason)) => reason.clone(),
                            _ => "insufficient_image_features".into(),
                        };
                        count.review += 1;
                    }
                }
            } else {
                count.absent += 1;
            }
            evidence_count += item.matches.len();
            if evidence_count > 1_000_000 {
                return Err(
                    "comparison evidence display limit exceeded; select fewer files".into(),
                );
            }
            emit(&serde_json::to_value(item).map_err(|e| e.to_string())?)?;
            done += 1;
            progress("Checking candidates", done, total);
        }
    }
    checkpoint();
    let total = inventories.iter().map(BTreeMap::len).sum();
    let mut done = 0;
    progress("Revalidating comparison", 0, total);
    for (i, root) in roots.iter().enumerate() {
        for item in inventories[i].values() {
            if revalidate_snapshot_anchored(root, item) != RevalidationResult::Unchanged {
                return Err("files changed during comparison; run again".into());
            }
            done += 1;
            progress("Revalidating comparison", done, total);
        }
        let mut after = Vec::new();
        listing_paths(root.root(), Path::new(""), &mut after)?;
        if visual_only && managed_duplicate_folder(root) {
            after.retain(|p| !p.starts_with("중복사진"));
        }
        after.sort();
        if after != listings[i] {
            return Err("folder contents changed during comparison".into());
        }
        root.check_root()?;
    }
    let bytes = inventories[0].values().try_fold(0u64, |s, x| {
        s.checked_add(x.byte_size).ok_or("byte count overflow")
    })?;
    emit(
        &serde_json::to_value(Summary {
            event: "complete".into(),
            schema_version: 1,
            algorithm_version: if single {
                "photo-duplicates-v1"
            } else {
                VERSION
            }
            .into(),
            source_files: inventories[0].len(),
            source_bytes: bytes.to_string(),
            copies: counts,
            preprocessing_version: worker.version().into(),
            cache_hits: worker.cache_hits,
            decoded_images: worker.decoded,
        })
        .map_err(|e| e.to_string())?,
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn single_folder_group_excludes_self_and_keeps_singletons_absent() {
        let base = tempfile::tempdir().unwrap();
        for path in ["a", "b", "c"] {
            std::fs::write(base.path().join(path), b"same").unwrap();
        }
        std::fs::write(base.path().join("d"), b"unique").unwrap();
        let mut events = Vec::new();
        run_roots(
            &[base.path()],
            false,
            None,
            None,
            &mut |_, _, _| {},
            &mut |x| {
                events.push(x.clone());
                Ok(())
            },
            || {},
        )
        .unwrap();
        for event in &events[..3] {
            assert_eq!(event["relation"], "exact");
            assert_eq!(event["locations_total"], 2);
            let paths = event["matches"].as_array().unwrap();
            assert_eq!(paths.len(), 2);
            assert!(paths.iter().all(|m| m["path"] != event["origin_path"]));
            assert_ne!(paths[0]["path"], paths[1]["path"]);
        }
        assert_eq!(events[3]["relation"], "absent");
        assert_eq!(events[3]["locations_total"], 0);
        assert_eq!(events[4]["event"], "complete");
    }
    #[test]
    fn single_folder_mutation_never_completes() {
        let base = tempfile::tempdir().unwrap();
        std::fs::write(base.path().join("a"), b"same").unwrap();
        std::fs::write(base.path().join("b"), b"same").unwrap();
        let mut complete = false;
        let result = run_roots(
            &[base.path()],
            false,
            None,
            None,
            &mut |_, _, _| {},
            &mut |record| {
                complete |= record["event"] == "complete";
                Ok(())
            },
            || {
                std::fs::write(base.path().join("b"), b"changed").unwrap();
            },
        );
        assert!(result.is_err());
        assert!(!complete);
    }
    #[test]
    fn mutation_never_emits_completion() {
        for fault in 0..4 {
            let base = tempfile::tempdir().unwrap();
            let roots: Vec<_> = ["origin", "one", "two"]
                .map(|p| {
                    let p = base.path().join(p);
                    std::fs::create_dir(&p).unwrap();
                    std::fs::write(p.join("file"), b"before").unwrap();
                    p
                })
                .into_iter()
                .collect();
            let mut events = Vec::new();
            let result = run_with_checkpoint(
                &roots[0],
                &roots[1],
                &roots[2],
                None,
                None,
                &mut |_, _, _| {},
                &mut |x| {
                    events.push(x.clone());
                    Ok(())
                },
                || match fault {
                    0 => std::fs::write(roots[0].join("file"), b"after!").unwrap(),
                    1 => std::fs::write(roots[1].join("added"), b"new").unwrap(),
                    2 => std::fs::remove_file(roots[2].join("file")).unwrap(),
                    _ => {
                        std::fs::rename(&roots[2], base.path().join("old")).unwrap();
                        std::fs::create_dir(&roots[2]).unwrap();
                        std::fs::write(roots[2].join("file"), b"before").unwrap();
                    }
                },
            );
            assert!(result.is_err());
            assert!(events.iter().all(|x| x["event"] != "complete"));
        }
    }
}
