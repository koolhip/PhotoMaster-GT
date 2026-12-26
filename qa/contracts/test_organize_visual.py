"""Actual CLI contract; source files remain unchanged and no decoder is needed for opaque inputs."""
import hashlib
import json
import os
import subprocess
import tempfile
import unittest
import struct
import zlib
from pathlib import Path


@unittest.skipUnless(os.environ.get('PM_CLI_EXECUTABLE'), 'actual CLI required')
class OrganizeVisualContracts(unittest.TestCase):
    def inventory(self, base):
        roots = [base / 'O', base / 'T']
        for root in roots:
            root.mkdir()
        files = []
        for slot, root in enumerate(roots):
            file = root / f'input-{slot}.txt'
            file.write_bytes(bytes([slot + 1]) * 32)
            stat = file.stat()
            files.append(dict(root=slot, path=file.name, digest=hashlib.sha256(file.read_bytes()).hexdigest(),
                              size=stat.st_size, device=stat.st_dev, inode=stat.st_ino,
                              modified=dict(zip(('seconds', 'nanos'), divmod(stat.st_mtime_ns, 10**9))),
                              changed=dict(zip(('seconds', 'nanos'), divmod(stat.st_ctime_ns, 10**9)))))
        return dict(schema_version=1, session_id='fixture-session', roots=[str(p) for p in roots],
                    root_ids=[dict(device=p.stat().st_dev, inode=p.stat().st_ino) for p in roots], files=files)

    def run_inventory(self, base, inventory, helper=None):
        path = base / 'inventory.json'
        path.write_text(json.dumps(inventory))
        path.chmod(0o600)
        return subprocess.run([os.environ['PM_CLI_EXECUTABLE'], 'organize-visual', '--inventory', str(path),
                               '--inventory-sha256', hashlib.sha256(path.read_bytes()).hexdigest()]
                              + (['--helper', helper] if helper else []),
                              capture_output=True, text=True, timeout=30)

    @unittest.skipUnless(os.environ.get('PM_COMPARISON_HELPER'), 'signed image tools required')
    def test_unsupported_image_and_failed_preview_have_distinct_reasons(self):
        with tempfile.TemporaryDirectory() as temporary:
            base=Path(temporary)
            value=self.inventory(base)
            o=base/'O'
            def chunk(kind,data):
                return struct.pack('>I',len(data))+kind+data+struct.pack('>I',zlib.crc32(kind+data)&0xffffffff)
            png=b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',64,64,8,6,0,0,0))+chunk(b'IDAT',zlib.compress((b'\x00'+bytes([17,29,43,255])*64)*64))+chunk(b'IEND',b'')
            (o/'alpha.png').write_bytes(png)
            (o/'broken.jpg').write_bytes(b'\xff\xd8broken')
            value['files']=[]
            for name in ['alpha.png','broken.jpg']:
                file=o/name; stat=file.stat()
                value['files'].append(dict(root=0,path=name,digest=hashlib.sha256(file.read_bytes()).hexdigest(),size=stat.st_size,device=stat.st_dev,inode=stat.st_ino,modified=dict(zip(('seconds','nanos'),divmod(stat.st_mtime_ns,10**9))),changed=dict(zip(('seconds','nanos'),divmod(stat.st_ctime_ns,10**9)))))
            result=self.run_inventory(base,value,os.environ['PM_COMPARISON_HELPER'])
            self.assertEqual(result.returncode,0,result.stderr)
            issues={record['path']:record['kind'] for record in map(json.loads,result.stdout.splitlines()) if record['event']=='issue'}
            self.assertEqual(issues['alpha.png'],'visualUnsupported')
            self.assertEqual(issues['broken.jpg'],'previewFailed')

    def test_supplied_inventory_finishes_without_hashing_or_decoding_opaque_files(self):
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            value = self.inventory(base)
            result = self.run_inventory(base, value)
            self.assertEqual(result.returncode, 0, result.stderr)
            records = [json.loads(line) for line in result.stdout.splitlines()]
            complete = records[-1]
            self.assertEqual(complete['event'], 'complete')
            self.assertEqual(complete['session_id'], 'fixture-session')
            self.assertEqual(complete['source_files'], 2)
            self.assertEqual(complete['source_hash_reads'], 0)
            self.assertEqual(complete['decoded_images'], 0)
            for file in value['files']:
                actual = Path(value['roots'][file['root']]) / file['path']
                self.assertEqual(hashlib.sha256(actual.read_bytes()).hexdigest(), file['digest'])

    def test_changed_file_and_unknown_version_never_publish_completion(self):
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            value = self.inventory(base)
            (base / 'O/input-0.txt').write_bytes(b'changed')
            result = self.run_inventory(base, value)
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn('"event":"complete"', result.stdout)
            value['schema_version'] = 2
            result = self.run_inventory(base, value)
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn('"event":"complete"', result.stdout)


if __name__ == '__main__':
    unittest.main()
