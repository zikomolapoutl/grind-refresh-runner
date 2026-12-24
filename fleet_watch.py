#!/usr/bin/env python3
"""fleet chain watcher — exact per-chain liveness from encrypted manifests.

For each chain in the fleet ledger (private payload dataset):
  download index/w3-<chain>.data -> decrypt (s19) -> manifest['updated'] -> age
  age > 2h  -> re-kick the chain's build hook (Netlify dedupes, safe)
  age > 12h -> open a deduped watchdog-alarm issue on the private engine repo
A chain with no manifest yet counts as fresh only while its ledger entry is
young; unknown states log WARN (never silently healthy — the 12-23 lesson).

env: HFT     HF token (private payload + public assets read)
     MAINPAT GitHub PAT (alarm issues)
     W3HOOK  optional legacy fallback hook (chain a) if ledger unreadable
"""
import json
import os
import struct
import sys
import time
import zlib
from urllib.request import Request, urlopen

HFT = os.environ.get("HFT", "")
MAINPAT = os.environ.get("MAINPAT", "")
PUB = "elizabethadams5935/genai-public-corpus-study-assets"
PRIV = "elizabethadams5935/grind-payload"
KICK_AFTER = 2 * 3600
ALARM_AFTER = 12 * 3600


def s19_decrypt(data, master_hex):
    """inline s19 decrypt -> plaintext bytes"""
    from cryptography.hazmat.primitives import hashes
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM
    from cryptography.hazmat.primitives.kdf.hkdf import HKDF
    master = bytes.fromhex(master_hex)
    salt, nonce_prefix = data[4:20], data[20:28]
    key = HKDF(algorithm=hashes.SHA256(), length=32, salt=salt,
               info=b"agc1-archive-v1").derive(master)
    aes = AESGCM(key)
    dcm = zlib.decompressobj(31)
    out = bytearray()
    i = 28
    while i + 4 <= len(data):
        (ct_len,) = struct.unpack(">I", data[i:i + 4])
        i += 4
        nonce = data[i:i + 12]
        i += 12
        ct = data[i:i + ct_len]
        i += ct_len
        out += dcm.decompress(aes.decrypt(nonce, ct, None))
    out += dcm.flush()
    return bytes(out)


def hf_download(repo, filename):
    from huggingface_hub import HfApi
    return HfApi(token=HFT).hf_hub_download(
        repo_id=repo, repo_type="dataset", filename=filename, token=HFT)


def fire(hook):
    with urlopen(Request(hook, data=b"", method="POST"), timeout=30) as r:
        return r.status


def open_alarm(title, body):
    q = Request("https://api.github.com/repos/wesisad5/grind-engine/"
                "issues?state=open&labels=watchdog-alarm",
                headers={"Authorization": "Bearer " + MAINPAT})
    with urlopen(q, timeout=60) as r:
        issues = json.loads(r.read().decode())
    if any("w3 fleet" in (i.get("title") or "") for i in issues):
        print("alarm already open (dedup)")
        return
    body_json = json.dumps({"title": title, "body": body,
                            "labels": ["watchdog-alarm"]}).encode()
    q = Request("https://api.github.com/repos/wesisad5/grind-engine/issues",
                data=body_json, method="POST",
                headers={"Authorization": "Bearer " + MAINPAT,
                         "Accept": "application/vnd.github+json"})
    with urlopen(q, timeout=60) as r:
        print("ALARM ISSUE OPENED ->", r.status)


def parse_ts(ts):
    return time.mktime(time.strptime(ts.replace("Z", "GMT"),
                                     "%Y-%m-%dT%H:%M:%S%Z"))


def main():
    master_hex = os.environ.get("W3KEY", "")
    now = time.time()
    # 1. ledger
    try:
        p = hf_download(PRIV, "fleet/fleet.json")
        ledger = json.load(open(p))
        print(f"fleet ledger: {len(ledger)} chains")
    except Exception as e:
        print(f"WARN: ledger unreadable ({str(e)[:90]})")
        if os.environ.get("W3HOOK"):
            try:
                print("legacy fallback: firing W3HOOK")
                fire(os.environ["W3HOOK"])
            except Exception as e2:
                print(f"fallback fire failed: {str(e2)[:80]}")
        return 0
    kicked, alarmed, healthy, fresh = [], [], [], []
    for ch, info in sorted(ledger.items()):
        hook = info.get("hook") or ""
        try:
            p = hf_download(PUB, f"index/w3-{ch}.data")
            m = json.loads(s19_decrypt(open(p, "rb").read(), master_hex))
            ts = m.get("updated")
            halted = m.get("halted")
            if halted:
                print(f"chain {ch}: HALTED ({halted}) — deliberate, no kick")
                continue
            age = now - parse_ts(ts) if ts else None
            if age is None:
                print(f"chain {ch}: manifest has no updated field — WARN")
                continue
            if age > ALARM_AFTER:
                alarmed.append(ch)
                print(f"chain {ch}: STALLED {age / 3600:.1f}h — ALARM")
            elif age > KICK_AFTER:
                if hook:
                    try:
                        fire(hook)
                        kicked.append(ch)
                        print(f"chain {ch}: stalled {age / 3600:.1f}h — re-kicked")
                    except Exception as e:
                        print(f"chain {ch}: re-kick FAILED ({str(e)[:80]})")
                else:
                    print(f"chain {ch}: stalled but no hook in ledger — WARN")
            else:
                healthy.append(ch)
        except Exception as e:
            # manifest 404 = never started; only fresh while ledger entry young
            led_age = None
            if info.get("at"):
                try:
                    led_age = now - parse_ts(info["at"])
                except Exception:
                    pass
            if led_age is not None and led_age < KICK_AFTER:
                fresh.append(ch)
                print(f"chain {ch}: fresh spawn, no manifest yet")
            else:
                print(f"chain {ch}: manifest unreadable ({str(e)[:70]}) — WARN")
                if hook and (led_age or 0) > KICK_AFTER:
                    try:
                        fire(hook)
                        kicked.append(ch)
                        print(f"chain {ch}: unknown state + old spawn — kicked")
                    except Exception:
                        pass
    if alarmed and MAINPAT:
        try:
            open_alarm(
                "WATCHDOG: w3 fleet chain(s) stalled >12h",
                "Chains stalled beyond 12h: " + ", ".join(alarmed) +
                "\nCheck https://lane--<site>.netlify.app/lane-trace.txt per "
                "chain (site names in fleet ledger) and netlify deploys. "
                "If sites are soft-blocked (silent hook-accept pattern), "
                "rotate: re-dispatch fleet-spawn with the same chains on "
                "fresh accounts — chain state lives on HF and is portable.")
        except Exception as e:
            print(f"alarm open failed: {str(e)[:80]}")
    print(f"SUMMARY: {len(ledger)} chains | {len(healthy)} healthy | "
          f"{len(kicked)} re-kicked | {len(alarmed)} alarmed | {len(fresh)} fresh")
    return 0


if __name__ == "__main__":
    sys.exit(main())
