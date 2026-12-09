#!/usr/bin/env python3
# Ротация РФ-прокси для Рутуб API.
# Раз в час (systemd timer): валидируем ТЕКУЩИЙ outbound реальным HTTP-запросом к
# Рутуб API (не TCP-пинг!). Если мёртв/медленный — тестируем кандидатов из sing-box
# подписки (RU-страна) и подставляем лучший, рестартуя xray (ffmpeg не затрагиваются —
# их инпуты идут мимо прокси, поэтому смена прокси бесшовна для зрителей).
import base64
import fcntl
import json
import os
import subprocess
import sys
import time
import urllib.parse

BASE = os.path.dirname(os.path.abspath(__file__))  # /home/ubuntu/u-relay/scripts
CFG = "/home/ubuntu/u-relay/xray-config.json"
SUB_URL = os.environ.get("RU_SUB_URL", "https://raw.githubusercontent.com/Au1rxx/free-vpn-subscriptions/refs/heads/main/output/country/RU/singbox-0001.json")
UA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
TEST_PORT = "11119"
MIN_VALID = 2000  # байт валидного API-ответа (blocking_rule ~830)
LOG = "/home/ubuntu/u-relay-state/proxy-rotate.log"


def log(msg):
    line = time.strftime("[%Y-%m-%d %H:%M:%S] ") + msg
    print(line, flush=True)
    try:
        with open(LOG, "a", encoding="utf-8") as f:
            f.write(line + "\n")
    except Exception:
        pass


def singbox_to_xray_outbound(ob):
    """sing-box outbound (vless) -> xray outbound dict. None если не vless."""
    if ob.get("type") != "vless":
        return None
    tls = ob.get("tls") or {}
    r = tls.get("reality") or {}
    utls = tls.get("utls") or {}
    user = {"id": ob.get("uuid", ""), "encryption": "none"}
    if ob.get("flow"):
        user["flow"] = ob["flow"]
    vnext = {"address": ob["server"], "port": int(ob.get("server_port", 443)), "users": [user]}
    stream = {"network": (ob.get("transport") or "tcp").split("/")[0], "security": "tls" if tls.get("enabled") else "none"}
    if tls.get("enabled"):
        t = {"serverName": tls.get("server_name", ob["server"]), "fingerprint": utls.get("fingerprint", "chrome")}
        alpn = tls.get("alpn")
        if alpn:
            t["alpn"] = alpn
        if r.get("enabled"):
            stream["security"] = "reality"
            stream["realitySettings"] = {
                "serverName": t["serverName"], "fingerprint": t["fingerprint"],
                "publicKey": r.get("public_key", ""), "shortId": r.get("short_id", ""),
                "spiderX": r.get("spider_x", "") or "/",
            }
        else:
            stream["tlsSettings"] = t
    tr = ob.get("transport")
    if tr and tr.get("type") == "ws":
        stream["network"] = "ws"
        ws = {"path": tr.get("path", "/")}
        if tr.get("headers", {}).get("Host"):
            ws["headers"] = {"Host": tr["headers"]["Host"]}
        stream["wsSettings"] = ws
    return {"protocol": "vless", "settings": {"vnext": [vnext]}, "streamSettings": stream}


def candidate_from_uri(uri, tag):
    """vless:// URI -> xray outbound (для вручную добавленных линий, как vpnjantit)."""
    p = urllib.parse.urlparse(uri)
    qs = urllib.parse.parse_qs(p.query)
    user = {"id": p.username, "encryption": qs.get("encryption", ["none"])[0]}
    if qs.get("flow", [""])[0]:
        user["flow"] = qs["flow"][0]
    sec = qs.get("security", ["tls"])[0]
    net = qs.get("type", ["tcp"])[0]
    stream = {"network": net, "security": sec}
    if sec == "reality":
        stream["realitySettings"] = {
            "serverName": qs.get("sni", [p.hostname])[0],
            "fingerprint": qs.get("fp", ["chrome"])[0],
            "publicKey": qs.get("pbk", [""])[0],
            "shortId": qs.get("sid", [""])[0],
            "spiderX": qs.get("spx", [""])[0],
        }
    elif sec == "tls":
        stream["tlsSettings"] = {"serverName": qs.get("sni", [p.hostname])[0], "fingerprint": qs.get("fp", ["chrome"])[0]}
    return {"protocol": "vless", "settings": {"vnext": [{"address": p.hostname, "port": p.port or 443, "users": [user]}]}, "streamSettings": stream, "_tag": tag}


def remap_ports(obj):
    """Рекурсивно заменяет хардкод-порты на тестовые (без строковой замены по всему JSON)."""
    if isinstance(obj, dict):
        return {k: remap_ports(v) for k, v in obj.items()}
    if isinstance(obj, list):
        return [remap_ports(v) for v in obj]
    if obj == 10808:
        return 11118
    if obj == 10809:
        return TEST_PORT
    return obj


def load_json_file(path):
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def atomic_write_json(path, data):
    import tempfile
    d = os.path.dirname(path) or "."
    fd, tmp = tempfile.mkstemp(dir=d, prefix=os.path.basename(path) + ".", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(data, f, indent=2)
            f.write("\n")
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def test_outbound(ob, tag):
    """Поднимает temp-xray с этим outbound, меряет время и валидность Рутуб API.
    Возвращает (ok, seconds, country)."""
    try:
        with open(CFG, encoding="utf-8") as f:
            cfg = json.load(f)
    except Exception as e:
        raise RuntimeError(f"не удалось прочитать {CFG}: {e}")
    cfg["outbounds"] = [json.loads(json.dumps(ob))]
    cfg["log"] = {"loglevel": "error"}
    cfg = remap_ports(cfg)
    path = "/tmp/xray_rot_test.json"
    with open(path, "w", encoding="utf-8") as f:
        json.dump(cfg, f)
    pr = subprocess.Popen(["/usr/local/bin/xray", "run", "-c", path],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    time.sleep(1.5)
    ok, secs, country = False, 999.0, "?"
    try:
        t0 = time.time()
        r = subprocess.run(["curl", "-s", "--connect-timeout", "5", "-m", "20", "-x", f"http://127.0.0.1:{TEST_PORT}", "-A", UA,
                            "-H", "Referer: https://rutube.ru/",
                            "https://rutube.ru/api/play/options/5c9327074e25ca86f3111d4085cbbb65/?format=json"],
                           capture_output=True, text=True, timeout=25)
        secs = time.time() - t0
        body = r.stdout or ""
        try:
            b = json.loads(body)
            if "detail" not in b and len(body) >= MIN_VALID:
                ok = True
        except Exception:
            pass
        r2 = subprocess.run(["curl", "-s", "--connect-timeout", "5", "-m", "10", "-x", f"http://127.0.0.1:{TEST_PORT}", "https://ipinfo.io/json"],
                            capture_output=True, text=True, timeout=12)
        try:
            country = json.loads(r2.stdout).get("country", "?")
        except Exception:
            pass
    finally:
        pr.terminate()
        try:
            pr.wait(timeout=3)
        except Exception:
            pr.kill()
    return ok, secs, country


def apply_outbound(ob):
    try:
        with open(CFG, encoding="utf-8") as f:
            cfg = json.load(f)
    except Exception as e:
        raise RuntimeError(f"не удалось прочитать {CFG}: {e}")
    clean = {k: v for k, v in ob.items() if not k.startswith("_")}
    cfg["outbounds"] = [clean]
    atomic_write_json(CFG, cfg)
    subprocess.run(["sudo", "-n", "systemctl", "restart", "xray"], check=False)
    time.sleep(3)


def main():
    log("=== proxy-rotate: старт ===")
    cur = load_json_file(CFG)["outbounds"][0]
    cur_tag = "vpnjantit(текущий)"
    cur_ok, cur_secs, cur_country = test_outbound(cur, cur_tag)
    log(f"текущий ({cur_tag}): ok={cur_ok}, {cur_secs:.1f}s, страна={cur_country}")
    if cur_ok and cur_secs <= 6.0:
        log("текущий прокси здоров и быстр — ротация не требуется")
        return 0

    # кандидаты: sing-box подписка (RU) + явно вручную добавленный vpnjantit URI (если есть файл)
    cands = []
    try:
        raw = subprocess.run(["curl", "-s", "--connect-timeout", "5", "-m", "30", SUB_URL], capture_output=True, timeout=35).stdout
        sb = json.loads(raw)
        for ob in (sb.get("outbounds") or []):
            x = singbox_to_xray_outbound(ob)
            if x:
                x["_tag"] = "singbox:" + ob.get("tag", "?")[:24]
                cands.append(x)
    except Exception as e:
        log(f"подписка sing-box недоступна: {e}")
    uri_file = "/home/ubuntu/u-relay-state/extra-rf.uri"
    if os.path.exists(uri_file):
        try:
            line = open(uri_file, encoding="utf-8").read().strip()
            cands.append(candidate_from_uri(line, "extra-uri"))
        except Exception:
            pass

    log(f"кандидатов на тест: {len(cands)}")
    best = None
    for ob in cands:
        tag = ob.get("_tag", "?")
        try:
            ok, secs, country = test_outbound(ob, tag)
        except Exception as e:
            log(f"{tag}: ошибка теста {e}")
            continue
        log(f"{tag}: ok={ok}, {secs:.1f}s, страна={country}")
        if ok and (best is None or secs < best[2]):
            best = (ob, tag, secs)
    if not best:
        log("ни один кандидат не валиден — оставляю текущий (как есть), повтор через час")
        return 1
    ob, tag, secs = best
    if cur_ok and cur_secs <= secs + 1.0:
        log(f"текущий ({cur_secs:.1f}s) не хуже лучшего кандидата ({tag}, {secs:.1f}s) — ротация не требуется")
        return 0
    log(f"переключаюсь на {tag} ({secs:.1f}s)")
    apply_outbound(ob)
    ok2, s2_, c2 = test_outbound(load_json_file(CFG)["outbounds"][0], "после-переключения")
    log(f"постпроверка: ok={ok2}, {s2_:.1f}s, страна={c2}")
    return 0 if ok2 else 1


if __name__ == "__main__":
    import fcntl
    lock_path = "/tmp/proxy_rotate.lock"
    lock_fd = open(lock_path, "w")
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        print("proxy_rotate: уже запущен (flock)", flush=True)
        sys.exit(0)
    sys.exit(main())
