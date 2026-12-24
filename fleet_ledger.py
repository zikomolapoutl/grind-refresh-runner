#!/usr/bin/env python3
"""fleet ledger updater — records the chain -> site/hook mapping as plain JSON
on the PRIVATE grind-payload dataset (private repo, so site ids + unauth hook
urls stay non-public). The keeper reads this to watch/re-kick every chain.

env: SPEC       JSON array [{chain, site, acct, offset, budget}]
     FLEET_PATS JSON array [{n, t}]
     HFT        HF token
     PRUNE      optional comma-list of chains to remove
"""
import json
import os
import sys
import time
import urllib.request

SPEC = json.loads(os.environ["SPEC"])
PATS = {p["n"]: p["t"] for p in json.loads(os.environ["FLEET_PATS"])}
HFT = os.environ["HFT"]
PRUNED = [c.strip() for c in os.environ.get("PRUNE", "").split(",") if c.strip()]
PRIV = "elizabethadams5935/grind-payload"
LEDGER = "fleet/fleet.json"


def napi(pat, path):
    req = urllib.request.Request(
        "https://api.netlify.com" + path,
        headers={"Authorization": "Bearer " + pat})
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.loads(r.read().decode())


def main():
    # existing ledger
    from huggingface_hub import HfApi
    api = HfApi(token=HFT)
    try:
        p = api.hf_hub_download(repo_id=PRIV, repo_type="dataset",
                                filename=LEDGER, token=HFT)
        ledger = json.load(open(p))
    except Exception:
        ledger = {}
    for c in PRUNED:
        ledger.pop(c, None)
    for it in SPEC:
        pat = PATS.get(it["acct"])
        if not pat:
            print(f"chain {it['chain']}: no PAT for acct {it['acct']} — skipped")
            continue
        try:
            sites = napi(pat, "/api/v1/sites?filter=all")
            site = next((s for s in sites if s.get("name") == it["site"]), None)
            if not site:
                # spawn failed + site was cleaned up (unbuildable account):
                # drop any stale ledger entry so the keeper never re-kicks it
                if it["chain"] in ledger:
                    ledger.pop(it["chain"])
                    print(f"chain {it['chain']}: site gone — stale ledger entry REMOVED")
                else:
                    print(f"chain {it['chain']}: site {it['site']} not found — skipped")
                continue
            hooks = napi(pat, f"/api/v1/sites/{site['id']}/build_hooks")
            hook = next((h["url"] for h in hooks if h.get("title") == "chain"), "")
            ledger[it["chain"]] = {
                "site": site["id"], "site_name": it["site"], "acct": it["acct"],
                "hook": hook, "offset": it.get("offset"),
                "budget": it.get("budget"), "manifest": f"index/w3-{it['chain']}.data",
                "at": time.strftime("%Y-%m-%dT%H:%M:%SZ")}
            print(f"chain {it['chain']}: site {site['id'][:8]} hook={'yes' if hook else 'NO'}")
        except Exception as e:
            print(f"chain {it['chain']}: ledger update failed ({str(e)[:90]})")
    tmp = "/tmp/fleet.json"
    json.dump(ledger, open(tmp, "w"), indent=1, sort_keys=True)
    api.upload_file(path_or_fileobj=tmp, path_in_repo=LEDGER,
                    repo_id=PRIV, repo_type="dataset",
                    commit_message="fleet ledger update "
                                   f"({len(ledger)} chains)")
    print(f"ledger uploaded: {len(ledger)} chains")
    return 0


if __name__ == "__main__":
    sys.exit(main())
