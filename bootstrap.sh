#!/usr/bin/env bash
# study-lane bootstrap (generic). Runs as the Netlify build command.
# Order: (1) halt-check via chain manifest, (2) chain-forward (trigger the NEXT
# build slot NOW — kill-resistant; Netlify dedupes queued same-branch builds),
# (3) fetch + decrypt the encrypted payload, (4) run the slot, (5) hot-loop
# guard (min slot duration) so failed fast builds cannot spin the chain.
# A trace of every step lands in dist/lane-trace.txt, which the branch deploy
# serves (our build-log substitute — netlify API does not expose build logs).
set -uo pipefail
T0=$(date +%s)
mkdir -p dist
TRACE=dist/lane-trace.txt
: > "$TRACE"
say() { echo "[$(date -u +%H:%M:%S)] $*" | tee -a "$TRACE"; }

say "boot start node=$(node -v 2>/dev/null) py=$(python3 -V 2>&1 | cut -d' ' -f2)"

# --- minimal s19 decryptor (generic format; no secrets in this file) ---
cat > /tmp/lane_dec.py <<'DECPY'
import struct, sys, zlib
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF
def decrypt(src, dst, master_hex):
    master = bytes.fromhex(master_hex)
    data = open(src, 'rb').read()
    salt, nonce_prefix = data[4:20], data[20:28]
    key = HKDF(algorithm=hashes.SHA256(), length=32, salt=salt,
               info=b'agc1-archive-v1').derive(master)
    aes = AESGCM(key)
    dcm = zlib.decompressobj(31)
    out = bytearray()
    i = 28
    while i + 4 <= len(data):
        (ct_len,) = struct.unpack('>I', data[i:i+4]); i += 4
        nonce = data[i:i+12]; i += 12
        ct = data[i:i+ct_len]; i += ct_len
        out += dcm.decompress(aes.decrypt(nonce, ct, None))
    out += dcm.flush()
    open(dst, 'wb').write(out)
if __name__ == '__main__':
    decrypt(sys.argv[1], sys.argv[2], sys.argv[3])
DECPY

cat > /tmp/lane_halt.py <<'HALTPY'
import json, os, sys
sys.path.insert(0, '/tmp')
from lane_dec import decrypt
try:
    decrypt('/tmp/lane-manifest.data', '/tmp/lane-manifest.json', os.environ['HF_KEY'])
    m = json.load(open('/tmp/lane-manifest.json'))
    sys.exit(0 if m.get('halted') else 1)   # 0 = halted, 1 = keep going
except Exception as e:
    print('halt-check err', str(e)[:100]); sys.exit(1)
HALTPY

pip3 install --quiet cryptography > /tmp/lane-pip.log 2>&1 || \
  pip3 install --quiet --break-system-packages cryptography >> /tmp/lane-pip.log 2>&1 || true
say "pip cryptography rc=$?"

# --- 1. halt-check: read the chain manifest BEFORE chaining ---
HALTED=0
if [ -n "${MANIFEST_URL:-}" ]; then
  MCODE=$(curl -sL -m 90 -H "Authorization: Bearer ${HFT}" \
       -o /tmp/lane-manifest.data -w "%{http_code}" "${MANIFEST_URL}" || echo "curl-rc=$?")
  say "manifest http=$MCODE bytes=$(stat -c %s /tmp/lane-manifest.data 2>/dev/null || echo 0)"
  if [ -s /tmp/lane-manifest.data ] && head -c 4 /tmp/lane-manifest.data | grep -q AGC1 \
     && python3 /tmp/lane_halt.py; then
    HALTED=1
  fi
fi
if [ "$HALTED" = "1" ]; then
  say "chain manifest says HALTED — not chaining, slot is a no-op"
  exit 0
fi

# --- 2. chain-forward: fire the next slot NOW (dedupe-safe) ---
if [ -n "${CHAIN_HOOK:-}" ]; then
  for i in 1 2 3; do
    CODE=$(curl -s -o /dev/null -w "%{http_code}" -m 30 -X POST -d "" "${CHAIN_HOOK}")
    say "chain-forward: HTTP $CODE (try $i)"
    case "$CODE" in 200|201|409|422) break;; esac
    sleep 5
  done
fi

# --- 3. fetch + decrypt payload ---
RC=1
if [ -n "${PAYLOAD_URL:-}" ]; then
  PCODE=$(curl -sL -m 240 -H "Authorization: Bearer ${HFT}" \
       -o /tmp/payload.data -w "%{http_code}" "${PAYLOAD_URL}" || echo "curl-rc=$?")
  say "payload http=$PCODE bytes=$(stat -c %s /tmp/payload.data 2>/dev/null || echo 0)"
  if [ -s /tmp/payload.data ] && head -c 4 /tmp/payload.data | grep -q AGC1; then
    if python3 /tmp/lane_dec.py /tmp/payload.data /tmp/payload.tar "${HF_KEY:-missing}"; then
      mkdir -p /tmp/payload
      if tar -xf /tmp/payload.tar -C /tmp/payload; then
        say "payload unpacked: $(du -sh /tmp/payload | cut -f1)"
        export HF_HUB_DISABLE_XET=1
        bash /tmp/payload/lane/run.sh 2>&1 | tee -a "$TRACE" | tail -40
        RC=$?
        say "slot leg rc=$RC"
      else say "untar failed"; fi
    else say "payload decrypt failed"; fi
  else say "payload fetch failed (not AGC1)"; fi
else say "PAYLOAD_URL empty"; fi

# --- 4. hot-loop guard: never end a slot faster than MIN_SLOT_SECONDS ---
# (default 720s = 5/hour/site cadence; fleet sites may tune per-site)
MIN_SLOT=${MIN_SLOT_SECONDS:-720}
ELAPSED=$(( $(date +%s) - T0 ))
if [ "$ELAPSED" -lt "$MIN_SLOT" ]; then
  say "hot-loop guard: sleeping $((MIN_SLOT - ELAPSED))s to keep slot cadence"
  sleep $((MIN_SLOT - ELAPSED))
fi

# --- 5. end-fire redundancy: the start-fire (step 2) can be dropped by the
# platform under load; re-fire here so the successor chain survives single
# dropped fires (Netlify dedupes queued same-branch builds — safe).
if [ -n "${CHAIN_HOOK:-}" ] && [ "$HALTED" != "1" ]; then
  ECODE=$(curl -s -o /dev/null -w "%{http_code}" -m 30 -X POST -d "" "${CHAIN_HOOK}")
  say "chain-end-fire: HTTP $ECODE"
fi
say "boot done rc=$RC elapsed=$(( $(date +%s) - T0 ))s"
exit 0
