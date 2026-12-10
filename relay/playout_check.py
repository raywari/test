"""Health for what the delayed player actually receives; no restarting services."""
import argparse
import json
import time
from os import fstat
from pathlib import Path
from urllib.request import Request, build_opener, ProxyHandler, HTTPRedirectHandler
from playout import atomic, parse

ORIGIN = 'http://127.0.0.1:8080'


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args): return None


local_open = build_opener(ProxyHandler({}), NoRedirect()).open

def check(live, k, fetch=local_open, now=time.time):
    file = live/'.playout'/(k+'.m3u8'); prefix='../'+k+'_720_raw/'; out={'status':'unavailable'}
    try:
        with file.open('rb') as f:
            age=now()-fstat(f.fileno()).st_mtime; before=parse(f.read(20000).decode(), prefix)[0]
        out['age_s']=round(age,1)
        if not -2<=age<=30: out['status']='stale'; return out
        url=ORIGIN+'/live/'+k+'_720/index.m3u8'
        with fetch(Request(url),timeout=3) as f:
            if f.geturl()!=url or f.status!=200: return out
            text=f.read(20000).decode()
        if '#EXT-X-DISCONTINUITY-SEQUENCE:' not in text: out['status']='fallback'; return out
        items,_,_=parse(text,prefix); edge=next(reversed(items)); out['edge']=edge
        after=parse(file.read_text(),prefix)[0]
        if not next(reversed(before))<=edge<=next(reversed(after)) or list(items)!=list(range(next(iter(items)),edge+1)): out['status']='wrong_window'; return out
        segment=ORIGIN+'/live/'+k+'_720_raw/'+items[edge].name
        with fetch(Request(segment,headers={'Range':'bytes=0-187'}),timeout=3) as f:
            pkt=f.read(188)
            if f.geturl()!=segment or f.status not in (200,206) or len(pkt)!=188 or pkt[0]!=0x47: out['status']='invalid_ts'; return out
        out['status']='ok' if len(items)==20 else 'warming'
    except (OSError,ValueError,StopIteration): pass
    return out


def merge_health(path, result):
    # ExecStartPost runs after the existing service has finished writing its own fields.
    report = json.loads(path.read_text())
    if not isinstance(report, dict): raise ValueError('unexpected health document')
    report['playout'] = result
    atomic(path, json.dumps(report, ensure_ascii=True, separators=(',', ':'))+'\n')

if __name__=='__main__':
    ap=argparse.ArgumentParser(description=__doc__); ap.add_argument('--live',type=Path,required=True); ap.add_argument('--health-file',type=Path); args=ap.parse_args()
    result={k:check(args.live,k) for k in ('s2','s3')}; result['ok']=all(r['status']=='ok' for r in result.values())
    if args.health_file: merge_health(args.health_file,result)
    print(json.dumps(result,separators=(',',':')))
