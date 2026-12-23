#!/usr/bin/env bash
# study-lane bootstrap (generic). Runs as the Netlify build command.
# Order matters: (1) halt-check via chain manifest, (2) chain-forward (trigger the
# NEXT build slot NOW — kill-resistant; Netlify dedupes queued same-branch builds),
# (3) fetch + decrypt the encrypted payload, (4) run the slot.
set -uo pipefail
echo "boot $(date -u +%FT%TZ) node=$(node -v 2>/dev/null) py=$(python3 -V 2>&1)"
mkdir -p dist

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

pip3 install --quiet cryptography 2>/dev/null || \
  pip3 install --quiet --break-system-packages cryptography 2>/dev/null || true

# --- 1. halt-check: read the chain manifest BEFORE chaining ---
if [ -n "${MANIFEST_URL:-}" ]; then
  curl -sL -m 90 -H "Authorization: Bearer ${HFT}" \
       -o /tmp/lane-manifest.data "${MANIFEST_URL}" || true
fi
if [ -s /tmp/lane-manifest.data ] && head -c 4 /tmp/lane-manifest.data | grep -q AGC1 \
   && python3 /tmp/lane_halt.py; then
  echo "chain manifest says HALTED — not chaining, slot is a no-op"
  exit 0
fi

# --- 2. chain-forward: fire the next slot NOW (dedupe-safe) ---
if [ -n "${CHAIN_HOOK:-}" ]; then
  for i in 1 2 3; do
    CODE=$(curl -s -o /dev/null -w "%{http_code}" -m 30 -X POST -d "" "${CHAIN_HOOK}")
    echo "chain-forward: HTTP $CODE (try $i)"
    case "$CODE" in 200|201|409|422) break;; esac
    sleep 3
  done
fi

# --- 3. fetch + decrypt payload ---
curl -sL -m 180 -H "Authorization: Bearer ${HFT}" -o /tmp/payload.data "${PAYLOAD_URL}" || true
if [ ! -s /tmp/payload.data ]; then echo "payload fetch FAILED"; exit 1; fi
python3 /tmp/lane_dec.py /tmp/payload.data /tmp/payload.tar "${HF_KEY}" || exit 1
mkdir -p /tmp/payload
tar -xf /tmp/payload.tar -C /tmp/payload || exit 1
echo "payload unpacked: $(du -sh /tmp/payload | cut -f1)"

# --- 4. run the slot ---
bash /tmp/payload/lane/run.sh
echo "boot done rc=$? $(date -u +%FT%TZ)"
exit 0
