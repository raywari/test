#!/bin/bash
# Публикация relay-playlist.m3u в GitHub при смене URL туннеля.
# Вызывается selfcheck.sh. Коды выхода:
#   0 — опубликовано или уже актуально (selfcheck запишет published-url.txt)
#   1 — временная ошибка (нет gh-авторизации, fetch failed и т.п.) — selfcheck повторит
set -u
BASE="$HOME/u-relay"
URL=$(tail -1 "$BASE/current-url.txt" 2>/dev/null | tr -d '[:space:]')
[ -z "$URL" ] && { echo "no tunnel url"; exit 0; }
if ! gh auth status -h github.com >/dev/null 2>&1; then echo "gh not authed - skip (run: gh auth login)"; exit 1; fi
cd "$BASE" || exit 1
git fetch -q origin main || { echo "fetch failed"; exit 1; }
git reset -q --hard origin/main
gh auth setup-git >/dev/null 2>&1 || true
python3 scripts/update_relay_playlist.py "$URL" || { echo "generator failed"; exit 1; }
if git diff --quiet -- relay-playlist.m3u; then echo "no change"; exit 0; fi
git add relay-playlist.m3u
git -c user.name="oracle-relay" -c user.email="oracle-relay@users.noreply.github.com" commit -q -m "relay-playlist: tunnel URL -> $URL"
git push -q origin main && echo "pushed: $URL"
