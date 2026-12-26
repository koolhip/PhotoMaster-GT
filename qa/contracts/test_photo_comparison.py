"""Photo relationships are local read-only information, never cleanup evidence."""
import json
import os
import shutil
import sys
import pytest
import subprocess
from qa.harness import runner_path

pytestmark = pytest.mark.skipif(os.name != "posix", reason="photo comparison currently macOS/Unix only")


def compare(roots, *options):
    return subprocess.run([str(runner_path()), 'compare-photos',
        '--origin', str(roots[0]), '--copy-one', str(roots[1]), '--copy-two', str(roots[2]),
        *options], capture_output=True, text=True, timeout=30)


def test_renames_duplicate_locations_and_nonphotos_are_byte_compared(tmp_path):
    roots = [tmp_path / n for n in ('origin', 'one', 'two')]
    for root in roots:
        root.mkdir()
    (roots[0] / 'a.xmp').write_bytes(b'original metadata')
    (roots[0] / 'photo.jpg').write_bytes(b'not a valid image')
    (roots[1] / 'nested').mkdir()
    (roots[1] / 'nested' / 'renamed.xmp').write_bytes(b'original metadata')
    (roots[1] / 'duplicate.xmp').write_bytes(b'original metadata')
    (roots[1] / 'photo.jpg').write_bytes(b'different invalid image')
    before = {p: p.read_bytes() for root in roots for p in root.rglob('*') if p.is_file()}
    result = compare(roots)
    assert result.returncode == 0, result.stderr
    records = [json.loads(line) for line in result.stdout.splitlines()]
    items = [r for r in records if r['event'] == 'item']
    summary = records[-1]
    assert summary['event'] == 'complete'
    assert summary['copies'][0] == {'exact': 1, 'transformed': 0, 'review': 1, 'absent': 0}
    exact = next(r for r in items if r['copy_index'] == 0 and r['origin_path'] == 'a.xmp')
    assert sorted(m['path'] for m in exact['matches']) == ['duplicate.xmp', 'nested/renamed.xmp']
    assert summary['copies'][1]['absent'] == 1
    assert summary['copies'][1]['review'] == 1
    assert all(p.read_bytes() == data for p, data in before.items())
    progress = [json.loads(line) for line in result.stderr.splitlines() if line.startswith('{')]
    assert {p['phase'] for p in progress} >= {'Reading files', 'Analyzing photos', 'Checking candidates', 'Revalidating comparison'}


def test_photo_comparison_rejects_overlap_without_complete_record(tmp_path):
    (tmp_path / 'file').write_bytes(b'data')
    result = compare([tmp_path, tmp_path, tmp_path])
    assert result.returncode != 0
    assert '"event":"complete"' not in result.stdout



@pytest.fixture(scope="module")
def image_template(tmp_path_factory):
    helper = os.environ.get('PM_COMPARISON_HELPER')
    generator = os.environ.get('PM_PHOTO_FIXTURE_GENERATOR')
    if sys.platform != 'darwin' or not helper or not generator:
        pytest.skip('signed macOS comparison helper and compiled fixture generator required')
    template = tmp_path_factory.mktemp('image-lineages')
    subprocess.run([generator, str(template), '24'], check=True, timeout=30)
    return template, helper


@pytest.fixture
def images(tmp_path, image_template):
    # Several tests rename or rewrite inputs. Only the generated template is shared.
    template, helper = image_template
    shutil.copytree(template, tmp_path, dirs_exist_ok=True)
    return [tmp_path / n for n in ('origin', 'one', 'two')], helper


def records(result):
    assert result.returncode == 0, result.stderr
    return [json.loads(line) for line in result.stdout.splitlines()]


def test_real_imageio_rotation_resize_recompression_and_local_edits(images):
    roots, helper = images
    data = records(compare(roots, '--helper', helper))
    positives = [r for r in data if r.get('copy_index') == 0 and r['origin_path'][0].isdigit()]
    negatives = [r for r in data if r.get('copy_index') == 1 and r['origin_path'][0].isdigit()]
    assert len(positives) == len(negatives) == 24
    assert sum(r['relation'] == 'transformed' for r in positives) >= 22
    assert not any(r['relation'] in ('exact', 'transformed') for r in negatives)
    for r in positives:
        if r['relation'] == 'transformed':
            accepted = [m for m in r['matches'] if m['detail']['accepted']]
            assert accepted
            assert all(m['path'].startswith(r['origin_path'][:5]) for m in accepted)
    flat = next(r for r in data if r.get('copy_index') == 0 and r['origin_path'] == 'flat.png')
    assert flat['relation'] == 'review'
    assert data[-1]['decoded_images'] > 0


def test_cache_reuses_content_repairs_corruption_and_invalidates_changes(images, tmp_path):
    roots, helper = images
    cache = tmp_path / 'cache'
    first = records(compare(roots, '--helper', helper, '--cache', str(cache)))[-1]
    second = records(compare(roots, '--helper', helper, '--cache', str(cache)))[-1]
    assert first['decoded_images'] > 0
    assert second['decoded_images'] == 0
    assert second['cache_hits'] == first['decoded_images']
    entry = next(cache.glob('*.frame'))
    entry.write_bytes(b'corrupted cache')
    repaired = records(compare(roots, '--helper', helper, '--cache', str(cache)))[-1]
    assert repaired['decoded_images'] == 1
    assert entry.stat().st_size == 32 + 16 + 128*128*3
    (roots[0] / '00000.png').write_bytes((roots[0] / '00001.png').read_bytes())
    # Changed original bytes must produce new relationships, despite the old path cache.
    changed = records(compare(roots, '--helper', helper, '--cache', str(cache)))
    original = next(r for r in changed if r.get('copy_index') == 0 and r['origin_path'] == '00000.png')
    assert any(m['path'].startswith('00001') for m in original['matches'])


def test_cache_is_never_written_inside_inputs(tmp_path):
    roots = [tmp_path / n for n in ('origin', 'one', 'two')]
    for root in roots:
        root.mkdir()
        (root / 'photo.bin').write_bytes(b'original')
    result = compare(roots, '--cache', str(roots[0] / 'cache'))
    assert result.returncode != 0
    assert not (roots[0] / 'cache').exists()


def test_renamed_extensionless_image_uses_its_real_header(images):
    roots, helper = images
    (roots[0] / '00000.png').rename(roots[0] / 'renamed-without-extension')
    result = records(compare(roots, '--helper', helper))
    item = next(r for r in result if r.get('copy_index') == 0 and r['origin_path'] == 'renamed-without-extension')
    assert item['relation'] == 'transformed'
    assert any(m['path'].startswith('00000') for m in item['matches'])


@pytest.mark.parametrize('fault', ['empty', 'missing', 'symlink', 'fifo'])
def test_photo_comparison_faults_never_complete(tmp_path, fault):
    roots = [tmp_path / n for n in ('origin', 'one', 'two')]
    for root in roots:
        root.mkdir()
        (root / 'file.bin').write_bytes(b'original')
    if fault == 'empty':
        (roots[0] / 'file.bin').unlink()
    elif fault == 'missing':
        roots[2] = tmp_path / 'disconnected'
    elif fault == 'symlink':
        (roots[1] / 'link').symlink_to(roots[0] / 'file.bin')
    else:
        os.mkfifo(roots[1] / 'pipe')
    result = compare(roots)
    assert result.returncode != 0
    assert '"event":"complete"' not in result.stdout


def test_real_sdr_heic_and_unsupported_alpha_high_depth_multiframe(images, tmp_path):
    import struct
    import zlib
    roots, helper = images
    (roots[1] / '00000-variant.jpg').unlink()
    shutil.copy2(tmp_path / 'samples/sdr.heic', roots[1] / '00000-variant.heic')
    data = records(compare(roots, '--helper', helper))
    item = next(r for r in data if r.get('copy_index') == 0 and r['origin_path'] == '00000.png')
    assert item['relation'] == 'transformed'
    assert any(m['path'] == '00000-variant.heic' and m['detail']['accepted'] for m in item['matches'])
    def chunk(kind, data):
        return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind+data))
    for kind in ('alpha', 'depth16', 'multiframe'):
        depth = 16 if kind == 'depth16' else 8
        color = 6 if kind == 'alpha' else 2
        row = bytes([80] * (64 * (4 if color == 6 else 3) * (depth//8)))
        compressed = zlib.compress((b'\0'+row)*64)
        png = b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR', struct.pack('>IIBBBBB', 64, 64, depth, color, 0, 0, 0))
        if kind == 'multiframe':
            png += chunk(b'acTL', struct.pack('>II', 2, 0))
            png += chunk(b'fcTL', struct.pack('>IIIIIHHBB', 0, 64, 64, 0, 0, 1, 10, 0, 0))
        png += chunk(b'IDAT', compressed)
        if kind == 'multiframe':
            png += chunk(b'fcTL', struct.pack('>IIIIIHHBB', 1, 64, 64, 0, 0, 1, 10, 0, 0))
            png += chunk(b'fdAT', struct.pack('>I', 2)+compressed)
        png += chunk(b'IEND', b'')
        path = tmp_path / (kind+'.png')
        path.write_bytes(png)
        with path.open('rb') as source:
            result = subprocess.run([helper, '--compare-rgb'], stdin=source, capture_output=True, timeout=15)
        assert result.returncode != 0, kind
        assert not result.stdout, kind
        assert path.read_bytes() == png


def duplicates(root, *options):
    return subprocess.run([str(runner_path()), 'find-duplicates',
        '--origin', str(root), *options], capture_output=True, text=True, timeout=30)


def test_single_folder_duplicates_exclude_self_and_keep_all_locations(tmp_path):
    (tmp_path / 'nested').mkdir()
    for path in ['a.bin', 'b.bin', 'nested/c.bin']:
        (tmp_path / path).write_bytes(b'identical original')
    (tmp_path / 'unique.bin').write_bytes(b'unique')
    before = {p: p.read_bytes() for p in tmp_path.rglob('*') if p.is_file()}
    result = duplicates(tmp_path)
    assert result.returncode == 0, result.stderr
    rows = [json.loads(line) for line in result.stdout.splitlines()]
    assert rows[-1]['algorithm_version'] == 'photo-duplicates-v1'
    assert rows[-1]['copies'] == [{'exact': 3, 'transformed': 0, 'review': 0, 'absent': 1}]
    for item in rows[:-1]:
        assert all(m['path'] != item['origin_path'] for m in item['matches'])
        if item['relation'] == 'exact':
            assert item['locations_total'] == 2
            assert len(item['matches']) == 2
    assert all(p.read_bytes() == value for p, value in before.items())


def test_single_file_is_not_its_own_duplicate(tmp_path):
    (tmp_path / 'only.bin').write_bytes(b'only file')
    result = duplicates(tmp_path)
    assert result.returncode == 0, result.stderr
    summary = json.loads(result.stdout.splitlines()[-1])
    assert summary['copies'][0]['absent'] == 1
    assert summary['copies'][0]['exact'] == 0


def test_single_folder_transformed_candidates_are_not_clustered(images, tmp_path):
    roots, helper = images
    folder = tmp_path / 'single'
    folder.mkdir()
    for prefix, root in [('original', roots[0]), ('version', roots[1])]:
        for path in root.iterdir():
            if path.is_file():
                shutil.copyfile(path, folder / (prefix + '-' + path.name))
    result = duplicates(folder, '--helper', helper)
    assert result.returncode == 0, result.stderr
    rows = [json.loads(line) for line in result.stdout.splitlines()]
    assert rows[-1]['copies'][0]['transformed'] > 0
    assert all(m['path'] != row['origin_path'] for row in rows[:-1] for m in row['matches'])


def test_single_folder_large_exact_group_has_bounded_details(tmp_path):
    for i in range(70):
        (tmp_path / f'{i:03}.bin').write_bytes(b'same original')
    rows = records(duplicates(tmp_path))
    assert rows[-1]['copies'][0]['exact'] == 70
    for item in rows[:-1]:
        assert item['locations_total'] == 69
        assert len(item['matches']) == 64
        assert all(match['path'] != item['origin_path'] for match in item['matches'])


@pytest.mark.parametrize('symlink', [False, True])
def test_single_folder_empty_or_symlink_does_not_complete(tmp_path, symlink):
    if symlink:
        (tmp_path / 'original').write_bytes(b'original')
        (tmp_path / 'link').symlink_to(tmp_path / 'original')
    result = duplicates(tmp_path)
    assert result.returncode != 0
    assert '"event":"complete"' not in result.stdout


def test_visual_review_does_not_stop_at_an_exact_group(images):
    roots, helper = images
    # Keep an exact group beside a re-encoded variant in the same folder.
    original = roots[0] / '00000.png'
    (roots[0] / 'exact-copy.png').write_bytes(original.read_bytes())
    (roots[0] / 'variant.jpg').write_bytes((roots[1] / '00000-variant.jpg').read_bytes())
    result = subprocess.run([str(runner_path()), 'find-duplicates',
        '--origin', str(roots[0]), '--helper', helper, '--visual-only', 'YES'],
        capture_output=True, text=True, timeout=30)
    data = records(result)
    for path in ['00000.png', 'exact-copy.png']:
        item = next(r for r in data if r.get('origin_path') == path)
        assert item['relation'] == 'transformed'
        assert any(m['path'] == 'variant.jpg' and m['detail']['accepted'] for m in item['matches'])
        assert all(m['sha256'] != item['origin_sha256'] for m in item['matches'])
    assert data[-1]['copies'][0]['exact'] == 0


def test_visual_review_excludes_only_marked_duplicate_output(tmp_path):
    (tmp_path / 'original.bin').write_bytes(b'same')
    output = tmp_path / '중복사진'
    output.mkdir()
    (output / 'duplicate.bin').write_bytes(b'same')
    cli = str(runner_path())
    before = records(subprocess.run([cli, 'find-duplicates', '--origin', str(tmp_path), '--visual-only', 'YES'],
        capture_output=True, text=True, timeout=30))
    assert before[-1]['source_files'] == 2  # user folder without marker is scanned
    (output / '.photomaster-duplicates').write_bytes(b'PhotoMaster duplicate folder v1\n')
    after = records(subprocess.run([cli, 'find-duplicates', '--origin', str(tmp_path), '--visual-only', 'YES'],
        capture_output=True, text=True, timeout=30))
    assert after[-1]['source_files'] == 1
    legacy = records(subprocess.run([cli, 'find-duplicates', '--origin', str(tmp_path)],
        capture_output=True, text=True, timeout=30))
    assert legacy[-1]['source_files'] == 3  # old informational command remains unchanged


@pytest.mark.parametrize('single_folder', [False, True])
def test_organizer_visual_review_skips_unreadable_system_folders(single_folder, tmp_path):
    roots = [tmp_path / name for name in ('origin', 'one', 'two')]
    protected = []
    for root in roots:
        root.mkdir()
        (root / 'photo.jpg').write_bytes(b'photo')
        (root / '.hidden').mkdir()
        (root / '.hidden' / 'kept.jpg').write_bytes(b'hidden photo')
        (root / '._photo.jpg').write_bytes(b'AppleDouble')
        (root / '.DS_Store').write_bytes(b'Finder')
        for name in ('.Spotlight-V100', '.Trashes', '.fseventsd', 'System.photoslibrary'):
            directory = root / name
            directory.mkdir()
            (directory / 'system.jpg').write_bytes(b'not photo input')
            protected.append(directory)
            directory.chmod(0)
    try:
        result = (duplicates(roots[0], '--visual-only', 'YES') if single_folder else
                  compare(roots, '--visual-only', 'YES'))
        data = records(result)
        assert data[-1]['source_files'] == 2
        assert {row['origin_path'] for row in data if row['event'] == 'item'} == {
            'photo.jpg', '.hidden/kept.jpg'}
    finally:
        for directory in protected:
            directory.chmod(0o700)
    assert (roots[0] / 'photo.jpg').read_bytes() == b'photo'
    assert (roots[0] / '.Spotlight-V100' / 'system.jpg').read_bytes() == b'not photo input'
