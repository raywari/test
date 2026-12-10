import tempfile
import unittest
from pathlib import Path
from playout import Channel


def make_raw(folder, last, bad=None, drop_at=()):
    lines = ['#EXTM3U', '#EXT-X-TARGETDURATION:8', '#EXT-X-MEDIA-SEQUENCE:0']
    for i in range(last+1):
        name = f'seg_{i:05}.ts'
        if i in drop_at: lines.append('#EXT-X-DISCONTINUITY')
        lines.extend([f'#EXTINF:{8 if i % 4 == 0 else 6}.000000,', name]); p=folder/name
        if i != bad and not p.exists(): p.write_bytes(b'G' + bytes(187))
    (folder/'index.m3u8').write_text('\n'.join(lines)+'\n')


class ClockTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        self.root=Path(self.tmp.name); self.raw=self.root/'s3_720_raw'; self.raw.mkdir(); self.pub=self.root/'s3_720'; self.pub.mkdir(); (self.root/'.playout').mkdir()
        make_raw(self.raw, 140, drop_at=(25,42)); self.out=self.root/'.playout/s3.m3u8'
        lines=['#EXTM3U','#EXT-X-TARGETDURATION:8','#EXT-X-MEDIA-SEQUENCE:1']
        for i in range(1,21): lines.extend(['#EXTINF:6.000000,',f'../s3_720_raw/seg_{i:05}.ts'])
        (self.pub/'index.m3u8').write_text('\n'.join(lines)+'\n')

    def test_frozen_ingest_245s(self):
        c=Channel(self.root,'s3'); self.assertEqual(c.step(0),20)
        order=[c.step(t) for t in range(1,246)]
        self.assertEqual(sorted(set(order)),list(range(20,58)))
        self.assertTrue(all(b-a in (0,1) for a,b in zip(order,order[1:])))
        self.assertIn('#EXT-X-MEDIA-SEQUENCE:38\n',self.out.read_text())
        self.assertIn('#EXT-X-DISCONTINUITY-SEQUENCE:1\n',self.out.read_text())

    def test_false_resume_burst_and_restart(self):
        c=Channel(self.root,'s3'); c.step(0)
        for t in range(1,81): c.step(t)
        old=c.edge; make_raw(self.raw, 199, drop_at=(25,42)); self.assertIn(c.step(81),(old,old+1))
        fresh=Channel(self.root,'s3'); self.assertEqual(fresh.step(5000),c.edge)
        self.assertEqual(fresh.step(5001),c.edge)

    def test_exhaustion_missing_and_temporarily_unreadable_index(self):
        c=Channel(self.root,'s3'); c.step(0); (self.raw/'seg_00021.ts').unlink(); saved=self.out.read_bytes()
        self.assertEqual(c.step(8),20); self.assertEqual(self.out.read_bytes(),saved)
        (self.raw/'seg_00021.ts').write_bytes(b'G'*188); (self.raw/'index.m3u8').unlink()
        self.assertEqual(c.step(9),21)  # frozen last valid raw snapshot still usable
        self.assertEqual(c.step(10),21)

    def test_initial_duration_and_tags(self):
        c=Channel(self.root,'s3'); self.assertEqual(c.step(0),20); self.assertEqual(c.step(7),20); self.assertEqual(c.step(8),21)
        self.assertIn('#EXT-X-TARGETDURATION:8\n',self.out.read_text()); self.assertEqual(self.out.stat().st_mode & 0o777,0o644)

if __name__=='__main__': unittest.main()
