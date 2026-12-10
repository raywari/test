#!/usr/bin/env python3
"""Publish delayed MPEG-TS HLS by its recorded media clock, not by ingest progress."""
import argparse
import math
import os
import re
import stat
import tempfile
import time
from pathlib import Path
from typing import NamedTuple

WINDOW = 20
DELAY = 7200
NAME = re.compile(r'seg_([0-9]{1,16})\.ts')
DURATION = re.compile(r'#EXTINF:([0-9]+(?:\.[0-9]+)?),[^\r\n]*')


class Segment(NamedTuple):
    name: str
    seconds: float
    extinf: str
    disc: bool


def parse(text, prefix=''):
    if not text.startswith('#EXTM3U\n') or len(text) > 2_000_000:
        raise ValueError('invalid HLS header/size')
    entries = {}; duration = None; disc = False; base = 0; target = 0; last = -1
    for line in text.splitlines():
        if line.startswith('#EXT-X-DISCONTINUITY-SEQUENCE:'):
            base = int(line.split(':')[1]); continue
        if line.startswith('#EXT-X-TARGETDURATION:'):
            target = int(line.split(':')[1]); continue
        if line == '#EXT-X-DISCONTINUITY':
            disc = True; continue
        if line.startswith('#EXTINF:'):
            m = DURATION.fullmatch(line)
            if not m or not 0 < float(m[1]) <= 120: raise ValueError('invalid duration')
            duration = float(m[1]), line; continue
        if not line or line.startswith('#'): continue
        m = NAME.fullmatch(line[len(prefix):]) if line.startswith(prefix) else None
        if not m or duration is None or int(m[1]) <= last: raise ValueError('invalid segment')
        last = int(m[1]); entries[last] = Segment(m[0], *duration, disc); disc = False; duration = None
    if not entries or duration is not None or base < 0 or target < 0: raise ValueError('incomplete HLS')
    return entries, base, target


def atomic(path, text):
    fd, tmp = tempfile.mkstemp(prefix='.next-', dir=path.parent)
    try:
        with os.fdopen(fd, 'w', encoding='ascii') as f:
            f.write(text); os.fchmod(f.fileno(), 0o644)
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp): os.unlink(tmp)


class Channel:
    def __init__(self, live, name):
        if name not in ('s2', 's3'): raise ValueError('unknown channel')
        self.name = name; self.raw_dir = live / (name+'_720_raw'); self.raw_index = self.raw_dir / 'index.m3u8'
        self.out = live / '.playout' / (name+'.m3u8'); self.prefix = '../'+name+'_720_raw/'
        self.data = {}; self.sig = None; self.window = {}; self.base = 0; self.target = 8
        self.edge = None; self.due = 0.0; self.status = 'starting'
        for file in (self.out, live / (name+'_720') / 'index.m3u8'):
            try: self.window, self.base, self.target = parse(file.read_text(), self.prefix); break
            except (OSError, ValueError): pass

    def refresh(self):
        # ffmpeg renames immutable index snapshots. Retain the last valid snapshot during reconnects.
        try:
            with self.raw_index.open() as f:
                s = os.fstat(f.fileno()); sig = s.st_ino, s.st_mtime_ns, s.st_size
                if sig == self.sig or s.st_size > 2_000_000: return
                data, _, target = parse(f.read(2_000_001))
            if self.data and next(reversed(data)) < next(reversed(self.data)): return
            self.data, self.sig, self.target = data, sig, max(self.target, target)
        except (OSError, ValueError): pass

    def seed(self):
        # Only initialization needs a delay target. Once playing, ingest is NEVER the clock.
        lo = next(iter(self.data)); hi = next(reversed(self.data)); clipped = min(hi,lo+WINDOW-1)
        last = next(reversed(self.window), None)
        if last is not None and last >= lo: return last if last <= hi else None
        seconds = 0.0
        for i in reversed(self.data):
            if seconds >= DELAY and i >= clipped: return i
            seconds += self.data[i].seconds
        return clipped

    def emit(self, edge, forced=False):
        first = max(next(iter(self.data)), edge-WINDOW+1); selected = {}
        for i in range(first,edge+1):
            seg = self.data.get(i)
            if not seg: return False
            try:
                with (self.raw_dir/seg.name).open('rb') as f:
                    st = os.fstat(f.fileno())
                    if not stat.S_ISREG(st.st_mode) or st.st_size < 188 or f.read(1) != b'G': return False
            except OSError: return False
            if (forced and i==first) or (i in self.window and self.window[i].disc): seg = seg._replace(disc=True)
            selected[i] = seg
        base = self.base + sum(s.disc for i,s in self.window.items() if i < first)
        target = max(8, self.target, math.ceil(max(s.seconds for s in selected.values())))
        lines = ['#EXTM3U','#EXT-X-VERSION:3',f'#EXT-X-TARGETDURATION:{target}',f'#EXT-X-MEDIA-SEQUENCE:{first}',f'#EXT-X-DISCONTINUITY-SEQUENCE:{base}']
        for seg in selected.values():
            if seg.disc: lines.append('#EXT-X-DISCONTINUITY')
            lines.extend((seg.extinf, self.prefix+seg.name))
        atomic(self.out,'\n'.join(lines)+'\n'); self.base, self.target, self.window = base, target, selected
        return True

    def step(self, now):
        self.refresh()
        if not self.data: self.status='waiting for raw index'; return self.edge
        first = next(iter(self.data)); reseed = self.edge is None or self.edge < first
        if not reseed and now < self.due: return self.edge
        nxt = self.seed() if reseed else self.edge+1
        if nxt is None or nxt not in self.data: self.status='waiting for recorded segment'; return self.edge
        old = next(reversed(self.window), None)
        if not self.emit(nxt, old is not None and old < first-1): self.status='waiting for complete window'; return self.edge
        # Don't release a burst after an outage or machine suspend. Normal jitter does not cause drift.
        anchor = now if reseed or now-self.due > 1.5 else self.due
        self.edge = nxt; self.due = anchor + self.data[nxt].seconds; self.status='playing'
        return self.edge


def main():
    ap = argparse.ArgumentParser(description=__doc__); ap.add_argument('--live', type=Path, required=True); args=ap.parse_args()
    (args.live/'.playout').mkdir(exist_ok=True)
    channels = [Channel(args.live,p) for p in ('s2','s3')]; reported = {}
    while True:
        for c in channels:
            try: c.step(time.monotonic())
            except (ValueError,OSError) as e: c.status='cannot publish: '+type(e).__name__
            if reported.get(c.name) != c.status:
                print(f'{c.name}: {c.status}; edge={c.edge}',flush=True); reported[c.name]=c.status
        time.sleep(0.5)


if __name__=='__main__': main()
