#!/usr/bin/env bash
# fleet chain spawner — creates (or re-points) one netlify build-as-compute site
# for one chain of the study lane, entirely via the Netlify API.
# GENERIC + SECRET-FREE by design (all values via env); lives in a public repo.
#
# env: FPAT   netlify PAT of the target account (this chain's worker)
#      CHAIN  chain id (manifest index/w3-<chain>.data, block namespace)
#      SITE_NAME  netlify site name (globally unique)
#      ACCT_NAME  account label (for deploy-key titling only)
#      OFFSET / BUDGET  queue slice [OFFSET, OFFSET+BUDGET)
#      HFT    HF token      HFK   HF master key (hex)
#      KPAT   GitHub PAT with admin on the runner repo
#      REPO   runner repo (owner/name)
#      DOFIRE  "true" to fire the chain hook after setup
#      INERT_BRANCH  production branch placeholder (default prod-none)
#      WORK_BRANCH   build branch (default lane)
set -uo pipefail
A="https://api.netlify.com/api/v1"
H="Authorization: Bearer $FPAT"
INERT="${INERT_BRANCH:-prod-none}"
WORK="${WORK_BRANCH:-lane}"

say() { echo "[spawn:$CHAIN] $*"; }

# --- 1. account probe --------------------------------------------------------
ACCT_JSON=$(curl -s -m 60 -H "$H" "$A/accounts")
ACCT_ID=$(echo "$ACCT_JSON" | python3 -c "import sys,json; print(json.load(sys.stdin)[0]['id'])" 2>/dev/null || echo "")
ACCT_SLUG=$(echo "$ACCT_JSON" | python3 -c "import sys,json; a=json.load(sys.stdin)[0]; print(a.get('slug') or a.get('name') or '')" 2>/dev/null || echo "")
if [ -z "$ACCT_ID" ]; then say "FATAL: account probe failed"; exit 2; fi
say "account: $ACCT_ID ($ACCT_SLUG)"

# --- 2. deploy key (reuse 'w3-fleet' titled key if present) ------------------
DK_ID=$(curl -s -m 60 -H "$H" "$A/deploy_keys" | python3 -c "
import sys, json
ks = json.load(sys.stdin)
print(next((k['id'] for k in ks if k.get('title') == 'w3-fleet'), ''))" 2>/dev/null || echo "")
if [ -z "$DK_ID" ]; then
  KEY_JSON=$(curl -s -m 60 -X POST -H "$H" -H "Content-Type: application/json" \
    "$A/deploy_keys" -d '{"title":"w3-fleet"}')
  DK_ID=$(echo "$KEY_JSON" | python3 -c "import sys,json; print(json.load(sys.stdin).get('id',''))" 2>/dev/null || echo "")
  PUB=$(echo "$KEY_JSON" | python3 -c "import sys,json; print(json.load(sys.stdin).get('public_key',''))" 2>/dev/null || echo "")
  if [ -z "$DK_ID" ]; then
    # some accounts reject a titled create — retry with empty body
    KEY_JSON=$(curl -s -m 60 -X POST -H "$H" -H "Content-Type: application/json" "$A/deploy_keys" -d '{}')
    DK_ID=$(echo "$KEY_JSON" | python3 -c "import sys,json; print(json.load(sys.stdin).get('id',''))" 2>/dev/null || echo "")
    PUB=$(echo "$KEY_JSON" | python3 -c "import sys,json; print(json.load(sys.stdin).get('public_key',''))" 2>/dev/null || echo "")
  fi
  if [ -n "$PUB" ]; then
    SAFE=$(echo -n "$ACCT_SLUG" | tr -c 'a-zA-Z0-9-' '-' | head -c 24)
    echo "{\"title\":\"w3-fleet-$SAFE\",\"key\":$(python3 -c "import json,sys; print(json.dumps(sys.stdin.read()))" <<<"$PUB"),\"read_only\":true}" > /tmp/dk.json
    curl -s -m 60 -X POST -H "Authorization: token $KPAT" \
      "https://api.github.com/repos/$REPO/keys" -d @/tmp/dk.json \
      -o /dev/null -w "gh deploy-key add -> %{http_code}\n"
  fi
fi
if [ -z "$DK_ID" ]; then say "FATAL: no deploy key"; exit 3; fi
say "deploy key: $DK_ID"

# --- 3. site (reuse by name) -------------------------------------------------
SITE_ID=$(curl -s -m 60 -H "$H" "$A/sites?filter=all" | python3 -c "
import sys, json
ss = json.load(sys.stdin)
print(next((s['id'] for s in ss if s.get('name') == '$SITE_NAME'), ''))" 2>/dev/null || echo "")
if [ -z "$SITE_ID" ]; then
  SITE_ID=$(curl -s -m 60 -X POST -H "$H" -H "Content-Type: application/json" \
    "$A/sites" -d "{\"name\":\"$SITE_NAME\"}" | python3 -c "
import sys, json; print(json.load(sys.stdin).get('id',''))" 2>/dev/null || echo "")
fi
if [ -z "$SITE_ID" ]; then say "FATAL: site create failed"; exit 4; fi
say "site: $SITE_NAME = $SITE_ID"

# --- 4. chain build hook (reuse by title) ------------------------------------
HOOK=$(curl -s -m 60 -H "$H" "$A/sites/$SITE_ID/build_hooks" | python3 -c "
import sys, json
hs = json.load(sys.stdin)
print(next((h['url'] for h in hs if h.get('title') == 'chain'), ''))" 2>/dev/null || echo "")
if [ -z "$HOOK" ]; then
  HOOK=$(curl -s -m 60 -X POST -H "$H" -H "Content-Type: application/json" \
    "$A/sites/$SITE_ID/build_hooks" -d "{\"title\":\"chain\",\"branch\":\"$WORK\"}" | python3 -c "
import sys, json; print(json.load(sys.stdin).get('url',''))" 2>/dev/null || echo "")
fi
if [ -z "$HOOK" ]; then say "FATAL: no build hook"; exit 5; fi
say "hook: $HOOK"

# --- 5. site env (site-scoped array POST; PUT fallback on conflict) ----------
PAYLOAD_URL="https://huggingface.co/datasets/elizabethadams5935/grind-payload/resolve/main/payload/p.data"
MANIFEST_URL="https://huggingface.co/datasets/elizabethadams5935/genai-public-corpus-study-assets/resolve/main/index/w3-$CHAIN.data"
set_env() {
  CODE=$(curl -s -m 60 -X POST -H "$H" -H "Content-Type: application/json" \
    "$A/accounts/$ACCT_ID/env?site_id=$SITE_ID" \
    -d "[{\"key\":\"$1\",\"values\":[{\"context\":\"all\",\"value\":\"$2\"}]}]" \
    -o /dev/null -w "%{http_code}")
  if [ "$CODE" != "201" ] && [ "$CODE" != "200" ]; then
    CODE=$(curl -s -m 60 -X PUT -H "$H" -H "Content-Type: application/json" \
      "$A/accounts/$ACCT_ID/env/$1?site_id=$SITE_ID" \
      -d "{\"key\":\"$1\",\"values\":[{\"context\":\"all\",\"value\":\"$2\"}]}" \
      -o /dev/null -w "%{http_code}")
  fi
  say "env $1 -> $CODE"
}
set_env HFT "$HFT"
set_env HF_KEY "$HFK"
set_env PAYLOAD_URL "$PAYLOAD_URL"
set_env MANIFEST_URL "$MANIFEST_URL"
set_env CHAIN_HOOK "$HOOK"
set_env CHAIN "$CHAIN"
set_env QUEUE_OFFSET "$OFFSET"
set_env QUEUE_BUDGET "$BUDGET"
set_env SLOT_SECONDS "700"
set_env REQ_GAP "1.0"
set_env MIN_MODELS "1"
set_env MIN_SLOT_SECONDS "720"

# --- 6. repo bind: production branch = INERT, working branch only in allowed --
cat > /tmp/bind.json <<BJ
{"repo": {"provider": "github", "repo_path": "$REPO",
  "branch": "$INERT", "cmd": "bash bootstrap.sh", "dir": ".",
  "allowed_branches": ["$WORK"], "public_repo": true,
  "private_logs": true, "deploy_key_id": "$DK_ID"}}
BJ
CODE=$(curl -s -m 90 -X PATCH -H "$H" -H "Content-Type: application/json" \
  "$A/sites/$SITE_ID" -d @/tmp/bind.json -o /dev/null -w "%{http_code}")
say "repo bind -> $CODE (inert prod=$INERT, work=$WORK)"

# --- 7. fire + VERIFY (the only true eligibility test) -----------------------
# Legacy credit accounts (and flagged sites) accept hook fires with 200 but
# never enqueue a build (deploy error: 'credit usage exceeded'). Verification:
# a branch-deploy must APPEAR within ~2 min of the fire, else the account is
# not buildable -> delete the site, exit non-zero (matrix reports it).
sleep 15   # race guard: repo binding provisions asynchronously
if [ "$DOFIRE" = "true" ]; then
  CODE=$(curl -s -m 30 -o /dev/null -w "%{http_code}" -X POST -d "" "$HOOK")
  say "fire -> $CODE"
  VERIFIED=0
  for i in $(seq 1 16); do
    sleep 15
    ST=$(curl -s -m 30 -H "$H" "$A/sites/$SITE_ID/deploys?per_page=3" | python3 -c "
import sys, json
for d in json.load(sys.stdin):
    if d.get('context') == 'branch-deploy':
        print(d.get('state',''), d.get('id','')[:8])
        break" 2>/dev/null || echo "")
    if [ -n "$ST" ]; then
      say "branch deploy: $ST"
      case "$ST" in
        building*|ready*) VERIFIED=1; break;;
        error*)
          say "branch deploy errored at startup (clone/bootstrap) — NOT verified"
          break;;
      esac
    else
      say "deploy poll $i: no branch deploy yet"
    fi
  done
  if [ "$VERIFIED" = "0" ]; then
    say "VERIFICATION FAILED: no buildable branch deploy — account/site NOT usable"
    curl -s -m 60 -X DELETE -H "$H" "$A/sites/$SITE_ID" -o /dev/null -w "site cleanup delete -> %{http_code}\n"
    say "site deleted; chain $CHAIN remains unspawned (respawn on another account)"
    exit 6
  fi
fi
say "DONE site=$SITE_NAME chain=$CHAIN slice=[$OFFSET,$((OFFSET+BUDGET)))"
