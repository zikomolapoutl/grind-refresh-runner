#!/usr/bin/env bash
# DEBUG bootstrap — traces each step into dist/trace.txt (served by the branch
# deploy), always exits 0 so the deploy succeeds and the trace is readable.
set -uo pipefail
mkdir -p dist
T=dist/trace.txt
: > "$T"
say() { echo "[$(date -u +%H:%M:%S)] $*" | tee -a "$T"; }

say "boot debug start"
say "pwd=$(pwd)"
say "node=$(node -v 2>&1) python=$(python3 -V 2>&1)"
say "which: bash=$(which bash) curl=$(which curl) pip3=$(which pip3 || echo MISSING) git=$(which git)"
say "env names present: $(env | cut -d= -f1 | grep -E '^(HFT|HF_KEY|PAYLOAD_URL|MANIFEST_URL|CHAIN_HOOK|CHAIN|QUEUE_OFFSET|QUEUE_BUDGET|SLOT_SECONDS|REQ_GAP|MIN_MODELS|NETLIFY|BUILD|REPOSITORY|BRANCH|CACHED_COMMIT_REF|COMMIT_REF|PULL_REQUEST|DEPLOY_PRIME_URL)' | sort | tr '\n' ' ')"
say "repo files: $(ls -a | tr '\n' ' ')"
say "netlify.toml: $(cat netlify.toml 2>/dev/null | tr '\n' '|' | head -c 200)"

say "step: pip3 install cryptography"
pip3 install --quiet cryptography > pip.log 2>&1
say "  pip rc=$? log: $(tail -2 pip.log | tr '\n' ' ' | head -c 200)"

say "step: manifest fetch"
if [ -n "${MANIFEST_URL:-}" ]; then
  MCODE=$(curl -sL -o /tmp/lane-manifest.data -w "%{http_code}" -m 90 -H "Authorization: Bearer ${HFT}" "${MANIFEST_URL}" || echo "curl-rc=$?")
  say "  manifest http=$MCODE size=$(stat -c %s /tmp/lane-manifest.data 2>/dev/null || echo 0) head=$(head -c 8 /tmp/lane-manifest.data 2>/dev/null | od -c | head -1)"
else
  say "  MANIFEST_URL empty"
fi

say "step: payload fetch"
if [ -n "${PAYLOAD_URL:-}" ]; then
  PCODE=$(curl -sL -o /tmp/payload.data -w "%{http_code}" -m 180 -H "Authorization: Bearer ${HFT}" "${PAYLOAD_URL}" || echo "curl-rc=$?")
  say "  payload http=$PCODE size=$(stat -c %s /tmp/payload.data 2>/dev/null || echo 0)"
else
  say "  PAYLOAD_URL empty"
fi

if [ -s /tmp/payload.data ]; then
  say "step: decrypt payload"
  cat > /tmp/lane_dec.py <<'DECPY'
import struct, sys, zlib
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF
def decrypt(src, dst, master_hex):
    master = bytes.fromhex(master_hex)
    data = open(src, 'rb').read()
    salt, nonce_prefix = data[4:20], data[20:28]
    key = HKDF(algorithm= hashes.SHA256(), length=32, salt=salt,
               info=b'agc1-archive-v1').derive(master)
    aes = AESGCM(key)
    dcm = zlib.decompressobj(31)
    out = bytearray(); i = 28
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
  python3 /tmp/lane_dec.py /tmp/payload.data /tmp/payload.tar "${HF_KEY:-missing}"
  say "  decrypt rc=$? tar_size=$(stat -c %s /tmp/payload.tar 2>/dev/null || echo 0)"
  if [ -s /tmp/payload.tar ]; then
    say "step: untar + list"
    mkdir -p /tmp/payload
    tar -xf /tmp/payload.tar -C /tmp/payload 2>>"$T"
    say "  untar rc=$? top: $(ls /tmp/payload 2>/dev/null | tr '\n' ' ') lane: $(ls /tmp/payload/lane 2>/dev/null | tr '\n' ' ')"
    say "  wheels: $(ls /tmp/payload/wheels 2>/dev/null | wc -l) files"
  fi
fi

say "boot debug done"
exit 0
