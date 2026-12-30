#!/usr/bin/env bash
# Stage patched Antigravity core (arm64-v8a) and built Web UI bundle from a
# local checkout of https://github.com/Yhoanes/antigravity-android into
# app/android/app/src/arm64/assets/agy/ (gitignored).
#
# Usage: tooling/stage-antigravity-core.sh [/path/to/antigravity-android]
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="${1:-$REPO_ROOT/../Yhoanes/antigravity-android}"
[ -d "$SRC" ] || { echo "antigravity-android checkout not found: $SRC" >&2; exit 1; }

DST="$REPO_ROOT/app/android/app/src/arm64/assets/agy"
RT="$DST/runtime"
WEB="$DST/web"
STAGE="$SRC/build/staging"
CORE="$STAGE/language_server"

mkdir -p "$STAGE"
if [ ! -f "$CORE" ]; then
    python3 - "$SRC/core/language_server.tar.xz" "$STAGE" <<'PY'
import os, sys, tarfile
with tarfile.open(sys.argv[1], "r:xz") as t:
    t.extract("language_server", path=sys.argv[2])
os.chmod(os.path.join(sys.argv[2], "language_server"), 0o755)
PY
fi

python3 "$SRC/patches/patch_runner.py" "$CORE" --skip-gates
python3 "$SRC/patches/patch_runner.py" "$CORE" --skip-gates --verify
bash "$SRC/web/build.sh"

rm -rf "$DST"
mkdir -p "$RT/bin" "$RT/lib" "$RT/certs" "$RT/seed"

cp -f "$SRC/core/glibc/ld-linux-aarch64.so.1" "$RT/bin/ld-linux-aarch64.so.1"
cp -f "$CORE" "$RT/bin/language_server"
for tool in "$SRC/core/tools/"*; do
    base="$(basename "$tool")"
    case "$base" in
        start-antigravity|rish|rish_agy.dex|rish_shizuku.dex) continue ;;
    esac
    cp -f "$tool" "$RT/bin/$base"
done
for so in "$SRC/core/glibc/"*.so*; do
    [ -f "$so" ] && cp -f "$so" "$RT/lib/$(basename "$so")"
done
cp -f "$SRC/core/certs/"* "$RT/certs/"
cp -f "$SRC/core/seed/"* "$RT/seed/"
chmod 755 "$RT/bin/"* "$RT/lib/"* 2>/dev/null || true

python3 - "$RT" <<'PY'
import hashlib, json, os, sys, time
rt = os.path.abspath(sys.argv[1])
def sha(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()
files = {}
for dp, _, fns in os.walk(rt):
    for fn in sorted(fns):
        full = os.path.join(dp, fn)
        rel = os.path.relpath(full, rt).replace(os.sep, "/")
        if rel == "manifest.json":
            continue
        files[rel] = sha(full)
with open(os.path.join(rt, "manifest.json"), "w") as f:
    json.dump({"schema": 1, "generated_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "files": files}, f, indent=2, sort_keys=True)
    f.write("\n")
PY

cp -a "$SRC/web" "$WEB"
rm -rf "$WEB/src" "$WEB/build.sh" "$WEB/patch_main.py" "$WEB/src.manifest"
cp -f "$SRC/LICENSE" "$SRC/NOTICE" "$DST/"
echo "Staged Antigravity core + web assets into $DST"
