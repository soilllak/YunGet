#!/usr/bin/env bash
# YunGet X (MCP) CI build.
# All build logic lives here (a normal repo file) so it can be maintained
# without touching .github/workflows, which the GitHub integration cannot push.
#
# Layout expected by app/build.gradle.kts for the native engine:
#   <parent>/YunGet    (this repo)
#   <parent>/TurboDL   (sibling checkout, cloned by this script)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PARENT="$(dirname "$ROOT")"
TURBO="$PARENT/TurboDL"
VERSION="${TURBODL_VERSION:-0.7.1}"
TAG="v${VERSION}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

log() { echo "==> $*"; }

# --- Android SDK pieces (compileSdk 36) -------------------------------------
SDKMANAGER=""
if command -v sdkmanager >/dev/null 2>&1; then
  SDKMANAGER="sdkmanager"
elif [ -n "${ANDROID_HOME:-}" ] && [ -x "$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager" ]; then
  SDKMANAGER="$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager"
fi
if [ -n "$SDKMANAGER" ]; then
  log "Installing Android SDK platform 36 / build-tools 36.0.0"
  yes | "$SDKMANAGER" --licenses >/dev/null 2>&1 || true
  "$SDKMANAGER" "platforms;android-36" "build-tools;36.0.0"
else
  log "sdkmanager not found; assuming SDK 36 already installed"
fi

# --- TurboDL sibling checkout (nativePreview sources + version probe) -------
if [ ! -x "$TURBO/gradlew" ]; then
  log "Cloning TurboDL $TAG beside YunGet -> $TURBO"
  rm -rf "$TURBO"
  git clone --depth 1 --branch "$TAG" https://github.com/jiayuxuan123/TurboDL.git "$TURBO"
else
  log "TurboDL already present at $TURBO"
fi
test -d "$TURBO/turbodl-native/src/main/java"
test -d "$TURBO/turbodl-native/src/main/kotlin"
test -d "$TURBO/turbodl-core/src/main/kotlin"

# --- Release asset download helper -------------------------------------------
# $1 = substring to match in asset name, $2 = output file.
# Tries the conventional direct URL first when $3 (exact asset name) is given,
# then falls back to listing the release assets through the GitHub API.
download_asset() {
  local needle="$1" out="$2" exact="${3:-}"
  if [ -n "$exact" ]; then
    if curl -fL --retry 3 -o "$out" \
        "https://github.com/jiayuxuan123/TurboDL/releases/download/${TAG}/${exact}"; then
      return 0
    fi
    log "Direct asset URL failed for $exact; trying release asset list"
  fi
  NEEDLE="$needle" OUT="$out" TAG="$TAG" python3 - <<'PY'
import json, os, sys, urllib.request

tag, needle, out = os.environ["TAG"], os.environ["NEEDLE"], os.environ["OUT"]
req = urllib.request.Request(
    f"https://api.github.com/repos/jiayuxuan123/TurboDL/releases/tags/{tag}",
    headers={"Accept": "application/vnd.github+json",
             "User-Agent": "yunget-ci-build"})
token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN")
if token:
    req.add_header("Authorization", f"Bearer {token}")
with urllib.request.urlopen(req) as resp:
    release = json.load(resp)
assets = release.get("assets", [])
print("Release assets:", ", ".join(a["name"] for a in assets), flush=True)
match = [a for a in assets if needle.lower() in a["name"].lower()]
if not match:
    sys.exit(f"No release asset matching {needle!r} in TurboDL {tag}")
url = match[0]["browser_download_url"]
print(f"Downloading {match[0]['name']} -> {out}", flush=True)
req = urllib.request.Request(url, headers={"User-Agent": "yunget-ci-build"})
with urllib.request.urlopen(req) as resp, open(out, "wb") as fh:
    while True:
        chunk = resp.read(1 << 20)
        if not chunk:
            break
        fh.write(chunk)
PY
}

# --- TurboDL Maven artifacts (dev.turbodl:*:0.7.1 -> mavenLocal) ------------
MODULES=(turbodl-core turbo-plugin-runtime turbo-plugin-bootstrap
         turbo-plugin-parser turbo-plugin-js)
maven_ok() {
  local m
  for m in "${MODULES[@]}"; do
    ls "$HOME/.m2/repository/dev/turbodl/$m/$VERSION/"*.jar >/dev/null 2>&1 || return 1
  done
}
if maven_ok; then
  log "TurboDL $VERSION already in mavenLocal"
else
  log "Publishing TurboDL modules to mavenLocal: ${MODULES[*]}"
  tasks=()
  for m in "${MODULES[@]}"; do tasks+=(":$m:publishToMavenLocal"); done
  if ! (cd "$TURBO" && ./gradlew "${tasks[@]}" --no-daemon); then
    log "publishToMavenLocal failed; falling back to release mavenLocal.zip"
    download_asset "mavenLocal" "$WORK/mavenLocal.zip" "mavenLocal.zip"
    mkdir -p "$WORK/m2" "$HOME/.m2/repository"
    unzip -q -o "$WORK/mavenLocal.zip" -d "$WORK/m2"
    # Accept layouts: dev/... | repository/dev/... | .m2/repository/dev/...
    src="$(dirname "$(find "$WORK/m2" -type d -path '*/dev/turbodl' | head -n1)")"
    test -n "$src"
    cp -R "$src/dev" "$HOME/.m2/repository/"
  fi
  maven_ok || { echo "TurboDL artifacts still missing in mavenLocal" >&2; exit 1; }
fi

# --- Native engine libraries (libturbodl_engine.so, 4 ABIs) -----------------
JNI="$ROOT/build/ci-jniLibs"
rm -rf "$JNI"
mkdir -p "$JNI"
log "Downloading TurboDL polyglot package for native libraries"
download_asset "polyglot" "$WORK/polyglot.zip" "TurboDL-${TAG}-polyglot-local.zip"
mkdir -p "$WORK/polyglot"
unzip -q -o "$WORK/polyglot.zip" -d "$WORK/polyglot"
SRC="$WORK/polyglot" DST="$JNI" python3 - <<'PY'
import os, shutil, sys

src, dst = os.environ["SRC"], os.environ["DST"]
abis = ("arm64-v8a", "armeabi-v7a", "x86_64", "x86")
found = {}
for base, _dirs, files in os.walk(src):
    for name in files:
        if name != "libturbodl_engine.so":
            continue
        path = os.path.join(base, name)
        parts = path.split(os.sep)
        abi = next((a for a in abis if a in parts), None)
        print("native lib:", path, "->", abi)
        if abi and abi not in found:
            found[abi] = path
if "arm64-v8a" not in found:
    sys.exit("arm64-v8a/libturbodl_engine.so not found in polyglot package")
for abi, path in found.items():
    target_dir = os.path.join(dst, abi)
    os.makedirs(target_dir, exist_ok=True)
    shutil.copy2(path, os.path.join(target_dir, "libturbodl_engine.so"))
print("jniLibs ABIs:", ", ".join(sorted(found)))
PY
test -f "$JNI/arm64-v8a/libturbodl_engine.so"

# --- Build YunGet X debug APK (installable, coexist .X package) --------------
log "Building :app:assembleDebug with native libraries from $JNI"
cd "$ROOT"
./gradlew :app:assembleDebug --no-daemon \
  "-PyungetNativePreviewLibraries=$JNI"

# --- Verify the native engine is really inside the APKs ----------------------
python3 - <<'PY'
import glob, sys, zipfile

apks = sorted(glob.glob("app/build/outputs/apk/debug/*.apk"))
if not apks:
    sys.exit("No debug APK produced")
ok = False
for apk in apks:
    with zipfile.ZipFile(apk) as zf:
        libs = [n for n in zf.namelist()
                if n.startswith("lib/") and n.endswith("/libturbodl_engine.so")]
    print(apk, "->", libs)
    ok = ok or bool(libs)
if not ok:
    sys.exit("No APK contains libturbodl_engine.so")
PY
log "Done. APKs:"
ls -lh app/build/outputs/apk/debug/*.apk
