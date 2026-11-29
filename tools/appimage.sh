#!/usr/bin/env bash
#
# tools/appimage.sh — Build an AppImage for Artha alongside the Flatpak bundle.
#
# Produces a relocatable, self-contained AppImage:
#   Artha-<VERSION>-x86_64.AppImage
#
# Intended to run in CI (ubuntu-24.04, GTK 4.14). The script:
#   1. Builds Artha with xmake (release) and stages it.
#   2. Assembles an AppDir from the staged install + bundled data.
#   3. Bundles the non-glibc shared library dependencies into the AppDir.
#   4. Bundles the WordNet dictionary data.
#   5. Writes AppRun + .desktop + icon at the AppDir root.
#   6. Downloads appimagetool and assembles the AppImage.
#
# No host mutations: everything lives under ./sandbox and ./tools cache.
#
# Usage: ./tools/appimage.sh <VERSION>   e.g. ./tools/appimage.sh 1.1.2
set -euo pipefail

if [ "$#" -ne 1 ]; then
    echo "usage: $0 <VERSION>" >&2
    exit 2
fi

VERSION="$1"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

APPDIR="${ROOT}/sandbox/appimage/AppDir"
STAGE="${ROOT}/sandbox/stage"
OUT_DIR="${ROOT}/sandbox/appimage"
OUT="${OUT_DIR}/Artha-${VERSION}-x86_64.AppImage"
ARCH="x86_64"

XMAKE="${HOME}/.artha-cache/xmake-3.1.2/bin/xmake"

# ---------------------------------------------------------------------------
# 0. Prerequisites
# ---------------------------------------------------------------------------
if [ ! -x "$XMAKE" ]; then
    echo "appimage: xmake not found at $XMAKE (run task bootstrap-xmake first)" >&2
    exit 1
fi
command -v tar >/dev/null 2>&1 || { echo "appimage: tar required" >&2; exit 1; }
command -v ldd >/dev/null 2>&1 || { echo "appimage: ldd required" >&2; exit 1; }

# ---------------------------------------------------------------------------
# 1. Build Artha (release) + stage install
# ---------------------------------------------------------------------------
echo "appimage: building Artha ${VERSION} (release)"
PATH=/usr/bin:$PATH "$XMAKE" f --prefix=/usr -m release
PATH=/usr/bin:$PATH "$XMAKE"
PATH=/usr/bin:$PATH "$XMAKE" install -o "$STAGE"

# ---------------------------------------------------------------------------
# 2. Assemble AppDir from the staged install
# ---------------------------------------------------------------------------
echo "appimage: assembling AppDir"
rm -rf "$APPDIR"
mkdir -p "$APPDIR/usr/bin" "$APPDIR/usr/lib" "$APPDIR/usr/share"

# binary
install -Dm755 "$STAGE/bin/artha" "$APPDIR/usr/bin/artha"

# data files laid out by xmake install (share/artha, share/pixmaps,
# share/applications, share/icons/hicolor/..., share/man/man1, ...)
cp -a "$STAGE/share/." "$APPDIR/usr/share/"

# desktop file + icon at AppDir root (appimagetool desktop integration).
# appimagetool looks for <desktop Icon>.png at the AppDir root; the desktop
# file declares Icon=org.artha.Artha, so name it accordingly.
install -Dm644 "$APPDIR/usr/share/applications/org.artha.Artha.desktop" \
               "$APPDIR/artha.desktop"
install -Dm644 "$APPDIR/usr/share/icons/hicolor/128x128/apps/org.artha.Artha.png" \
               "$APPDIR/org.artha.Artha.png"

# ---------------------------------------------------------------------------
# 3. Bundle WordNet dictionary data
# ---------------------------------------------------------------------------
# Artha needs WordNet's data files at runtime. Bundle a copy so the AppImage
# does not depend on the host having wordnet installed. libwordnet's default
# search path is compile-time; on CI (ubuntu-24.04) the system libwordnet
# resolves /usr/share/wordnet, which we mirror inside the AppDir.
echo "appimage: bundling WordNet dictionary data"
mkdir -p "$APPDIR/usr/share/wordnet"
if [ -d /usr/share/wordnet ]; then
    cp -a /usr/share/wordnet/. "$APPDIR/usr/share/wordnet/"
else
    echo "appimage: WARNING - host /usr/share/wordnet not found; dictionary lookups may fail" >&2
fi

# ---------------------------------------------------------------------------
# 4. Bundle shared library dependencies (everything except the base system)
# ---------------------------------------------------------------------------
echo "appimage: bundling shared library dependencies"

# glibc / loader / low-level system libs are intentionally excluded: they come
# from the host and bundling glibc breaks AppImage portability. Everything
# else (GTK4, GLib, libX11, libwordnet, ...) is copied into the AppDir.
is_excluded() {
    local lib="$1"
    echo "$lib" | grep -qE 'libc\.so|ld-linux|libpthread|libdl\.so|libm\.so|librt\.so|libresolv|/lib/|/lib64/'
}

copy_lib() {
    local lib="$1"
    [ -f "$lib" ] || return 0
    is_excluded "$lib" && return 0
    local dest_dir="$APPDIR/usr/lib"
    # keep a flat lib dir; AppRun prepends it to LD_LIBRARY_PATH
    if [ ! -e "$APPDIR/usr/lib/$(basename "$lib")" ]; then
        install -Dm755 "$lib" "$dest_dir/$(basename "$lib")"
    fi
}

# Resolve dependencies recursively: start from the artha binary, then walk
# each copied library's own dependencies using a growing array queue.
libs=()
while IFS= read -r line; do
    [ -n "$line" ] && libs+=("$line")
done < <(ldd "$APPDIR/usr/bin/artha" 2>/dev/null | awk '{print $3}' | grep -E '^/')
seen=()
i=0
while [ "$i" -lt "${#libs[@]}" ]; do
    lib="${libs[$i]}"
    i=$((i + 1))
    [ -n "$lib" ] || continue
    # skip already-processed libraries
    case " ${seen[*]} " in
        *" $lib "*) continue ;;
    esac
    seen+=("$lib")
    copy_lib "$lib"
    # discover this library's own dependencies and enqueue them
    while IFS= read -r dep; do
        [ -n "$dep" ] && libs+=("$dep")
    done < <(ldd "$lib" 2>/dev/null | awk '{print $3}' | grep -E '^/')
done

# ---------------------------------------------------------------------------
# 5. AppRun
# ---------------------------------------------------------------------------
cat > "$APPDIR/AppRun" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
# Resolve the AppDir location (works whether launched from the AppImage mount
# or from an extracted AppDir).
APPDIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"

export LD_LIBRARY_PATH="$APPDIR/usr/lib:${LD_LIBRARY_PATH:-}"
export XDG_DATA_DIRS="$APPDIR/usr/share:${XDG_DATA_DIRS:-}"

exec "$APPDIR/usr/bin/artha" "$@"
EOF
chmod +x "$APPDIR/AppRun"

# ---------------------------------------------------------------------------
# 6. Produce the AppImage with appimagetool
# ---------------------------------------------------------------------------
mkdir -p "$OUT_DIR"
APPIMAGETOOL="${OUT_DIR}/appimagetool-x86_64.AppImage"
if [ ! -x "$APPIMAGETOOL" ]; then
    echo "appimage: downloading appimagetool"
    curl -fsSL -o "$APPIMAGETOOL" \
        "https://github.com/AppImage/AppImageKit/releases/download/continuous/appimagetool-x86_64.AppImage"
    chmod +x "$APPIMAGETOOL"
fi

# appimagetool needs ARCH set and prefers a AppDir with an AppRun.
export ARCH="$ARCH"
rm -f "$OUT"
"$APPIMAGETOOL" "$APPDIR" "$OUT"

ls -lh "$OUT"
echo "appimage: done -> $OUT"
