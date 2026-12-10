import io
import json
import os
from pathlib import Path
import tempfile
import unittest
from playout_check import check, merge_health

class Result(io.BytesIO):
    def __init__(self,url,body,status): super().__init__(body); self.url=url; self.status=status
    def geturl(self): return self.url

class HealthTest(unittest.TestCase):
    def setUp(self):
        t=tempfile.TemporaryDirectory(); self.addCleanup(t.cleanup); self.p=Path(t.name); (self.p/'.playout').mkdir(); self.file=self.p/'.playout/s3.m3u8'
        self.body='#EXTM3U\n#EXT-X-TARGETDURATION:8\n#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-DISCONTINUITY-SEQUENCE:0\n'+''.join(f'#EXTINF:6.0,\n../s3_720_raw/seg_{i:05}.ts\n' for i in range(20)); self.file.write_text(self.body); os.utime(self.file,(100,100)); self.pkt=b'G'+bytes(187)
    def get(self,req,timeout):
        self.assertEqual(timeout,3); url=req.full_url
        if url.endswith('.ts'): self.assertEqual(req.get_header('Range'),'bytes=0-187'); return Result(url,self.pkt,206)
        return Result(url,self.body.encode(),200)
    def test_no_false_green_on_old_http200(self): self.assertEqual(check(self.p,'s3',self.get,lambda:160)['status'],'stale')
    def test_valid_packets(self): self.assertEqual(check(self.p,'s3',self.get,lambda:104)['status'],'ok')
    def test_legacy_publication_is_not_the_clock(self):
        self.body=self.body.replace('#EXT-X-DISCONTINUITY-SEQUENCE:0\n',''); self.assertEqual(check(self.p,'s3',self.get,lambda:104)['status'],'fallback')
    def test_bad_transport(self):
        self.pkt=b'X'+bytes(187); self.assertEqual(check(self.p,'s3',self.get,lambda:104)['status'],'invalid_ts')
    def test_merge_preserves_existing_health_without_inventing_success(self):
        path=self.p/'health.json'; path.write_text('{"segment":"200","ts":"old"}')
        section={'ok':False,'s3':{'status':'stale'}}; merge_health(path,section)
        self.assertEqual(json.loads(path.read_text()),{'segment':'200','ts':'old','playout':section})
        self.assertEqual(path.stat().st_mode & 0o777,0o644)

if __name__=='__main__': unittest.main()
