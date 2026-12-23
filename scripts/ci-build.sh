#!/usr/bin/env bash
# YunGet X (MCP) CI build.
# All build logic lives here (a normal repo file) so it can be maintained
# without touching .github/workflows, which the GitHub integration cannot push.
#
# Layout expected by app/build.gradle.kts for the native engine:
#   <parent>/YunGet    (this repo)
#   <parent>/TurboDL   (sibling checkout, cloned by this script)
set -euo pipefail
set -x
trap 'echo "ci-build FAILED at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR
java -version || true
pwd; ls -la

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PARENT="$(dirname "$ROOT")"
TURBO="$PARENT/TurboDL"
VERSION="${TURBODL_VERSION:-0.7.1}"
TAG="v${VERSION}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

log() { echo "==> $*"; }

# --- Android SDK (compileSdk 36), installed by this script ------------------
# No android-actions/setup-android: it failed in CI. GitHub's ubuntu runners
# ship an SDK at /usr/local/lib/android/sdk; reuse it when present, otherwise
# download the command-line tools from Google and install into ~/android-sdk.
SDK_ROOT=""
SDKMANAGER=""
for cand in "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}" \
            /usr/local/lib/android/sdk "$HOME/android-sdk" \
            "$HOME/Android/Sdk"; do
  if [ -n "$cand" ] && [ -x "$cand/cmdline-tools/latest/bin/sdkmanager" ]; then
    SDK_ROOT="$cand"
    SDKMANAGER="$cand/cmdline-tools/latest/bin/sdkmanager"
    break
  fi
done
if [ -z "$SDKMANAGER" ] && command -v sdkmanager >/dev/null 2>&1; then
  SDKMANAGER="$(command -v sdkmanager)"
  SDK_ROOT="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/android-sdk}}"
fi
if [ -z "$SDKMANAGER" ]; then
  SDK_ROOT="$HOME/android-sdk"
  log "No Android SDK found; downloading command-line tools -> $SDK_ROOT"
  mkdir -p "$SDK_ROOT/cmdline-tools"
  curl -fL --retry 3 -o "$WORK/cmdline-tools.zip" \
    "https://dl.google.com/android/repository/commandlinetools-linux-11076708_latest.zip"
  unzip -q -o "$WORK/cmdline-tools.zip" -d "$WORK/cmdline-tools-unzip"
  rm -rf "$SDK_ROOT/cmdline-tools/latest"
  mv "$WORK/cmdline-tools-unzip/cmdline-tools" "$SDK_ROOT/cmdline-tools/latest"
  SDKMANAGER="$SDK_ROOT/cmdline-tools/latest/bin/sdkmanager"
fi
export ANDROID_HOME="$SDK_ROOT"
export ANDROID_SDK_ROOT="$SDK_ROOT"
log "Android SDK root: $SDK_ROOT"
# Only hit the network for pieces that are actually missing.
need=()
[ -d "$SDK_ROOT/platforms/android-36" ] || need+=("platforms;android-36")
[ -d "$SDK_ROOT/build-tools/36.0.0" ] || need+=("build-tools;36.0.0")
[ -d "$SDK_ROOT/platform-tools" ] || need+=("platform-tools")
if [ "${#need[@]}" -gt 0 ]; then
  # Runner SDK may be read-only for the job user; install into a writable
  # home SDK instead of dying in the first seconds.
  if ! (mkdir -p "$SDK_ROOT/.ci-write-test" 2>/dev/null && rmdir "$SDK_ROOT/.ci-write-test" 2>/dev/null); then
    log "SDK root $SDK_ROOT not writable; switching to $HOME/android-sdk"
    SDK_ROOT="$HOME/android-sdk"; mkdir -p "$SDK_ROOT"
    export ANDROID_HOME="$SDK_ROOT" ANDROID_SDK_ROOT="$SDK_ROOT"
  fi
  log "Installing Android SDK packages: ${need[*]}"
  (yes 2>/dev/null || true) | "$SDKMANAGER" --sdk_root="$SDK_ROOT" --licenses || true
  if ! "$SDKMANAGER" --sdk_root="$SDK_ROOT" "${need[@]}"; then
    log "sdkmanager install failed once; retrying"
    sleep 5
    "$SDKMANAGER" --sdk_root="$SDK_ROOT" "${need[@]}" || \
      "$SDKMANAGER" --sdk_root="$SDK_ROOT" "platforms;android-36" "build-tools;36.0.0" || true
  fi
else
  log "Android SDK platform 36 / build-tools 36.0.0 already installed"
fi
ls "$SDK_ROOT/platforms" "$SDK_ROOT/build-tools" || true
test -d "$SDK_ROOT/platforms/android-36" || { echo "android-36 platform missing under $SDK_ROOT" >&2; exit 1; }
# build-tools exact version is not fatal: AGP can use another installed one.
[ -d "$SDK_ROOT/build-tools/36.0.0" ] || log "build-tools 36.0.0 missing; continuing with installed build-tools"
# Gradle also reads local.properties; point it at the SDK we just prepared.
printf 'sdk.dir=%s\n' "$SDK_ROOT" > "$ROOT/local.properties"

# --- TurboDL sibling checkout (nativePreview sources + version probe) -------
if [ ! -f "$TURBO/gradlew" ]; then
  log "Cloning TurboDL $TAG beside YunGet -> $TURBO"
  rm -rf "$TURBO"
  git clone --depth 1 --branch "$TAG" https://github.com/jiayuxuan123/TurboDL.git "$TURBO" || \
    { rm -rf "$TURBO"; sleep 5; git clone --depth 1 https://github.com/jiayuxuan123/TurboDL.git "$TURBO"; }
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
  if ! (cd "$TURBO" && bash ./gradlew "${tasks[@]}" --no-daemon); then
    log "publishToMavenLocal failed; falling back to release mavenLocal.zip"
    download_asset "mavenLocal" "$WORK/mavenLocal.zip" "mavenLocal.zip"
    mkdir -p "$WORK/m2" "$HOME/.m2/repository"
    unzip -q -o "$WORK/mavenLocal.zip" -d "$WORK/m2"
    # The v0.7.1 archive contains module/version/... directly at its root.
    # Copy only the required modules under their Maven group coordinates.
    for m in "${MODULES[@]}"; do
      src="$WORK/m2/$m/$VERSION"
      test -f "$src/$m-$VERSION.jar" || { echo "Missing $m in mavenLocal.zip" >&2; exit 1; }
      mkdir -p "$HOME/.m2/repository/dev/turbodl/$m"
      cp -R "$src" "$HOME/.m2/repository/dev/turbodl/$m/"
    done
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
bash ./gradlew :app:assembleDebug --no-daemon \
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
