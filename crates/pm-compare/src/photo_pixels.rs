//! Versioned, bounded visual candidate search. Never pixel identity or deletion evidence.
use serde::Serialize;
use std::collections::{BTreeSet, HashMap, HashSet};
use std::sync::LazyLock;
pub const SIDE: usize = 128;
pub const RECIPE: &str = "imageio-srgb512-grid128-phash64-d4-ssim8-v1";
pub const HAMMING: u32 = 8;
#[derive(Clone)]
pub struct Frame {
    pub width: u32,
    pub height: u32,
    pub rgb: Vec<u8>,
}
#[derive(Clone)]
pub struct Features {
    pub hashes: [u64; 8],
    pub distinctive: bool,
}
impl Frame {
    pub fn parse(bytes: &[u8]) -> Result<Self, String> {
        if bytes.len() != 16 + SIDE * SIDE * 3 || &bytes[..8] != b"PMRGB001" {
            return Err("invalid comparison worker output".into());
        }
        let width = u32::from_be_bytes(bytes[8..12].try_into().unwrap());
        let height = u32::from_be_bytes(bytes[12..16].try_into().unwrap());
        if width == 0 || height == 0 || u64::from(width) * u64::from(height) > 100_000_000 {
            return Err("invalid comparison dimensions".into());
        }
        Ok(Self {
            width,
            height,
            rgb: bytes[16..].to_vec(),
        })
    }
    pub fn encode(&self) -> Vec<u8> {
        let mut b = b"PMRGB001".to_vec();
        b.extend(self.width.to_be_bytes());
        b.extend(self.height.to_be_bytes());
        b.extend(&self.rgb);
        b
    }
    #[cfg(test)]
    pub fn transformed(&self, t: usize) -> Self {
        let mut rgb = vec![0; self.rgb.len()];
        for y in 0..SIDE {
            for x in 0..SIDE {
                let (mut xx, mut yy) = (x, y);
                if t >= 4 {
                    xx = SIDE - 1 - xx;
                }
                for _ in 0..(t % 4) {
                    (xx, yy) = (SIDE - 1 - yy, xx);
                }
                rgb[(yy * SIDE + xx) * 3..(yy * SIDE + xx) * 3 + 3]
                    .copy_from_slice(&self.rgb[(y * SIDE + x) * 3..(y * SIDE + x) * 3 + 3]);
            }
        }
        Self {
            width: if t % 2 == 1 { self.height } else { self.width },
            height: if t % 2 == 1 { self.width } else { self.height },
            rgb,
        }
    }
    fn luma(&self) -> Vec<f64> {
        self.rgb
            .chunks_exact(3)
            .map(|c| 0.299 * c[0] as f64 + 0.587 * c[1] as f64 + 0.114 * c[2] as f64)
            .collect()
    }
    pub fn features(&self) -> Features {
        let l = self.luma();
        let mean = l.iter().sum::<f64>() / l.len() as f64;
        let variance = l.iter().map(|x| (x - mean).powi(2)).sum::<f64>() / l.len() as f64;
        let mut edges = 0.;
        for y in 0..SIDE - 1 {
            for x in 0..SIDE - 1 {
                let i = y * SIDE + x;
                edges += (l[i] - l[i + 1]).abs() + (l[i] - l[i + SIDE]).abs();
            }
        }
        let distinctive = variance >= 64.
            && edges / (2 * (SIDE - 1) * (SIDE - 1)) as f64 >= 1.5
            && self.width.min(self.height) >= 64;
        let hashes = std::array::from_fn(|t| phash(&l, &ORIENTATIONS[t]));
        Features {
            hashes,
            distinctive,
        }
    }
}
// Map each output pixel back to the source. All frames share the same 128²
// sampling grid, so each comparison only has to compute luminance once.
static ORIENTATIONS: LazyLock<[Vec<usize>; 8]> = LazyLock::new(|| {
    std::array::from_fn(|t| {
        let mut source = vec![0; SIDE * SIDE];
        for y in 0..SIDE {
            for x in 0..SIDE {
                let (mut xx, mut yy) = (x, y);
                if t >= 4 {
                    xx = SIDE - 1 - xx;
                }
                for _ in 0..(t % 4) {
                    (xx, yy) = (SIDE - 1 - yy, xx);
                }
                source[yy * SIDE + xx] = y * SIDE + x;
            }
        }
        source
    })
});
static COS: LazyLock<[[f64; 32]; 8]> = LazyLock::new(|| {
    std::array::from_fn(|u| {
        std::array::from_fn(|x| ((2 * x + 1) as f64 * u as f64 * std::f64::consts::PI / 64.).cos())
    })
});
fn phash(l: &[f64], orientation: &[usize]) -> u64 {
    let mut small = [[0.; 32]; 32];
    for (y, row) in small.iter_mut().enumerate() {
        for (x, v) in row.iter_mut().enumerate() {
            for dy in 0..4 {
                for dx in 0..4 {
                    *v += l[orientation[(y * 4 + dy) * SIDE + x * 4 + dx]] / 16.;
                }
            }
        }
    }
    let cos = &*COS;
    let mut temp = [[0.; 8]; 32];
    for y in 0..32 {
        for (u, basis) in cos.iter().enumerate() {
            temp[y][u] = (0..32).map(|x| small[y][x] * basis[x]).sum();
        }
    }
    let mut dct = [0.; 64];
    for v in 0..8 {
        for u in 0..8 {
            dct[v * 8 + u] = (0..32).map(|y| temp[y][u] * cos[v][y]).sum();
        }
    }
    let mut sorted = dct[1..].to_vec();
    sorted.sort_by(f64::total_cmp);
    let median = sorted[31];
    let mut hash = 0;
    for (i, value) in dct.iter().enumerate().skip(1) {
        if *value > median {
            hash |= 1u64 << i;
        }
    }
    hash
}
struct Node {
    hash: u64,
    ids: Vec<usize>,
}
#[derive(Default)]
pub struct Index {
    nodes: Vec<Node>,
    positions: HashMap<u64, usize>,
    bands: [HashMap<u32, Vec<usize>>; 3],
}
pub struct Query {
    pub ids: Vec<usize>,
    pub limited: bool,
}
const BANDS: [(u32, u32); 3] = [(0, 21), (21, 21), (42, 22)];
fn band_key(hash: u64, band: usize) -> u32 {
    let (offset, width) = BANDS[band];
    ((hash >> offset) as u32) & ((1u32 << width) - 1)
}
impl Index {
    pub fn insert(&mut self, features: &Features, id: usize) {
        if !features.distinctive {
            return;
        }
        for hash in features.hashes {
            if let Some(&position) = self.positions.get(&hash) {
                if self.nodes[position].ids.last() != Some(&id) {
                    self.nodes[position].ids.push(id);
                }
                continue;
            }
            let position = self.nodes.len();
            self.positions.insert(hash, position);
            self.nodes.push(Node {
                hash,
                ids: vec![id],
            });
            for (band, buckets) in self.bands.iter_mut().enumerate() {
                buckets
                    .entry(band_key(hash, band))
                    .or_default()
                    .push(position);
            }
        }
    }
    pub fn query(&self, features: &Features, visit_limit: usize, candidate_limit: usize) -> Query {
        let mut found = BTreeSet::new();
        let mut visited = HashSet::new();
        // All D4 orientations are indexed, so only query the origin hash.
        // With <=8 differing bits, at least one of three disjoint bands
        // (21/21/22 bits) differs in <=2 bits: otherwise the sum is >=9.
        // Probe all radius-2 keys, then verify the unchanged FULL hash radius.
        // Wider bands reduce bucket visits for the app's 256-node budget.
        // Exhausting the existing visit/candidate budget still reports limited.
        let hash = features.hashes[0];
        let mut visit = |bucket: Option<&Vec<usize>>| -> bool {
            for &position in bucket.into_iter().flatten() {
                if visited.contains(&position) {
                    continue;
                }
                if visited.len() >= visit_limit {
                    return false;
                }
                visited.insert(position);
                let node = &self.nodes[position];
                if (hash ^ node.hash).count_ones() <= HAMMING {
                    for &id in &node.ids {
                        if !found.contains(&id) && found.len() >= candidate_limit {
                            return false;
                        }
                        found.insert(id);
                    }
                }
            }
            true
        };
        let mut complete = true;
        'bands: for (band, buckets) in self.bands.iter().enumerate() {
            let key = band_key(hash, band);
            if !visit(buckets.get(&key)) {
                complete = false;
                break;
            }
            for first in 0..BANDS[band].1 {
                if !visit(buckets.get(&(key ^ (1 << first)))) {
                    complete = false;
                    break 'bands;
                }
                for second in first + 1..BANDS[band].1 {
                    if !visit(buckets.get(&(key ^ (1 << first) ^ (1 << second)))) {
                        complete = false;
                        break 'bands;
                    }
                }
            }
        }
        Query {
            ids: found.into_iter().collect(),
            limited: !complete,
        }
    }
}
#[derive(Clone, Debug, Serialize)]
pub struct Detail {
    pub accepted: bool,
    pub transform: usize,
    pub hamming: u32,
    pub ssim: f64,
    pub minimum_ssim: f64,
    pub color_error: f64,
    pub maximum_local_error: f64,
}
pub fn detail(a: &Frame, b: &Frame) -> Detail {
    let mut best = Detail {
        accepted: false,
        transform: 0,
        hamming: 64,
        ssim: -1.,
        minimum_ssim: -1.,
        color_error: 1.,
        maximum_local_error: 1.,
    };
    let al = a.luma();
    let ah = phash(&al, &ORIENTATIONS[0]);
    let bl = b.luma();
    for (t, orientation) in ORIENTATIONS.iter().enumerate() {
        let (width, height) = if t % 2 == 1 {
            (b.height, b.width)
        } else {
            (b.width, b.height)
        };
        let ratio = (a.width as f64 / a.height as f64) / (width as f64 / height as f64);
        if !(0.98..=1.02).contains(&ratio) {
            continue;
        }
        let hamming = (ah ^ phash(&bl, orientation)).count_ones();
        if hamming > HAMMING {
            continue;
        }
        let mut sum = 0.;
        let mut minssim: f64 = 1.;
        let mut maxlocal: f64 = 0.;
        let mut color = 0.;
        for by in (0..SIDE).step_by(8) {
            for bx in (0..SIDE).step_by(8) {
                let mut ma = 0.;
                let mut mb = 0.;
                let mut aa = 0.;
                let mut bb = 0.;
                let mut ab = 0.;
                let mut error = 0.;
                for y in by..by + 8 {
                    for x in bx..bx + 8 {
                        let i = y * SIDE + x;
                        let av = al[i];
                        let j = orientation[i];
                        let bv = bl[j];
                        ma += av;
                        mb += bv;
                        aa += av * av;
                        bb += bv * bv;
                        ab += av * bv;
                        for c in 0..3 {
                            error +=
                                (a.rgb[i * 3 + c] as f64 - b.rgb[j * 3 + c] as f64).abs() / 255.;
                        }
                    }
                }
                ma /= 64.;
                mb /= 64.;
                let va = (aa / 64. - ma * ma).max(0.);
                let vb = (bb / 64. - mb * mb).max(0.);
                let cov = ab / 64. - ma * mb;
                let s = ((2. * ma * mb + 6.5025) * (2. * cov + 58.5225))
                    / ((ma * ma + mb * mb + 6.5025) * (va + vb + 58.5225));
                let s = s.clamp(-1., 1.);
                sum += s;
                minssim = minssim.min(s);
                error /= 192.;
                maxlocal = maxlocal.max(error);
                color += error;
            }
        }
        let ssim = sum / 256.;
        let color_error = color / 256.;
        let accepted = ssim >= 0.98 && minssim >= 0.92 && color_error <= 0.025 && maxlocal <= 0.08;
        if ssim > best.ssim {
            best = Detail {
                accepted,
                transform: t,
                hamming,
                ssim,
                minimum_ssim: minssim,
                color_error,
                maximum_local_error: maxlocal,
            };
        }
    }
    best
}
#[cfg(test)]
mod tests {
    use super::*;
    fn scene() -> Frame {
        let mut rgb = vec![0; SIDE * SIDE * 3];
        for y in 0..SIDE {
            for x in 0..SIDE {
                let i = (y * SIDE + x) * 3;
                rgb[i] = ((x * 2 + y / 3) % 256) as u8;
                rgb[i + 1] = ((y * 2 + x / 4) % 256) as u8;
                rgb[i + 2] = if x > 20 && x < 65 && y > 25 && y < 100 {
                    230
                } else {
                    40
                };
            }
        }
        Frame {
            width: 512,
            height: 512,
            rgb,
        }
    }
    #[test]
    fn indexed_luma_preserves_materialized_rotations_and_mirrors() {
        let mut a = scene();
        a.width = 798;
        a.height = 450;
        let identity = (0..SIDE * SIDE).collect::<Vec<_>>();
        let hashes = a.features().hashes;
        for (t, hash) in hashes.into_iter().enumerate() {
            let rotated = a.transformed(t);
            assert_eq!(hash, phash(&rotated.luma(), &identity));
            let matched = detail(&a, &rotated);
            assert!(matched.accepted);
            assert_eq!(matched.hamming, 0);
            assert_eq!(matched.color_error, 0.0);
            assert_eq!(matched.ssim, 1.0);
        }
    }
    #[test]
    fn rotation_is_found_and_local_edit_is_not_a_transformed_candidate() {
        let a = scene();
        let b = a.transformed(1);
        assert!(detail(&a, &b).accepted);
        let mut edited = scene();
        for y in 35..55 {
            for x in 20..50 {
                let i = (y * SIDE + x) * 3;
                edited.rgb[i..i + 3].fill(255);
            }
        }
        assert!(!detail(&a, &edited).accepted);
        assert!(a.features().distinctive);
        let flat = Frame {
            width: 512,
            height: 512,
            rgb: vec![80; SIDE * SIDE * 3],
        };
        assert!(!flat.features().distinctive);
    }
    #[test]
    fn index_retrieves_rotations_and_marks_overflow() {
        let frame = scene();
        let features = frame.features();
        let mut index = Index::default();
        index.insert(&features, 0);
        let found = index.query(&frame.transformed(3).features(), 128, 10);
        assert_eq!(found.ids, vec![0]);
        assert!(!found.limited);
        for i in 1..20 {
            index.insert(&features, i);
        }
        assert!(index.query(&features, 128, 10).limited);
        assert!(index.query(&features, 0, 10).limited);
    }
    #[test]
    fn a_complete_rotation_index_does_not_repeat_the_query_eight_times() {
        let mut rng = 0x123456789abcdefu64;
        let mut random = || {
            rng ^= rng << 13;
            rng ^= rng >> 7;
            rng ^= rng << 17;
            rng
        };
        let mut index = Index::default();
        let mut first = None;
        for id in 0..500 {
            let features = Features {
                hashes: std::array::from_fn(|_| random()),
                distinctive: true,
            };
            if id == 0 {
                first = Some(features.clone());
            }
            index.insert(&features, id);
        }
        let query = index.query(&first.unwrap(), 8192, 64);
        assert!(!query.limited);
        assert!(query.ids.contains(&0));
        let a = scene();
        for transform in 0..8 {
            assert!(detail(&a, &a.transformed(transform)).accepted);
        }
    }

    #[test]
    fn multi_index_matches_the_full_radius_including_last_band_boundary() {
        let hash = 0x0123456789abcdeeu64;
        let mask = 7u64 | (7u64 << 21) | (3u64 << 42);
        let feature = |value| Features {
            hashes: [value; 8],
            distinctive: true,
        };
        let mut index = Index::default();
        index.insert(&feature(hash), 0);
        index.insert(&feature(hash ^ mask), 1);
        index.insert(&feature(hash ^ mask ^ (1u64 << 63)), 2);
        let result = index.query(&feature(hash), 8192, 64);
        assert!(!result.limited);
        assert_eq!(result.ids, vec![0, 1]);
        assert!(index.query(&feature(hash), 1, 64).limited);
        assert!(index.query(&feature(hash), 8192, 1).limited);
    }

    #[test]
    fn fifty_thousand_balanced_hash_records_match_brute_force_with_original_budgets() {
        let mut state = 0xfeed1234abcdefu64;
        let mut next = || {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            state
        };
        let records: Vec<_> = (0..50_000)
            .map(|_| Features {
                // pHash excludes DC and has 31 of 63 coefficients above median.
                hashes: std::array::from_fn(|_| {
                    let mut hash = 0u64;
                    while hash.count_ones() < 31 {
                        hash |= 1u64 << (1 + next() % 63);
                    }
                    hash
                }),
                distinctive: true,
            })
            .collect();
        let mut index = Index::default();
        for (id, feature) in records.iter().enumerate() {
            index.insert(feature, id);
        }
        for offset in 0..16 {
            let id = offset * 3121;
            let mut query = records[id].clone();
            // Select an indexed rotated orientation, not only hash[0].
            query.hashes[0] = records[id].hashes[offset % 8];
            let found = index.query(&query, 256, 64);
            assert!(!found.limited, "query {id} exhausted the original budgets");
            let expected: Vec<_> = records
                .iter()
                .enumerate()
                .filter_map(|(i, f)| {
                    f.hashes
                        .iter()
                        .any(|hash| (query.hashes[0] ^ hash).count_ones() <= HAMMING)
                        .then_some(i)
                })
                .collect();
            assert_eq!(found.ids, expected);
            assert!(found.ids.contains(&id));
        }
    }

    #[test]
    fn malformed_worker_output_and_cache_corruption_are_rejected() {
        assert!(Frame::parse(b"not a frame").is_err());
        let mut frame = scene().encode();
        frame[8..12].fill(0);
        assert!(Frame::parse(&frame).is_err());
    }
}
