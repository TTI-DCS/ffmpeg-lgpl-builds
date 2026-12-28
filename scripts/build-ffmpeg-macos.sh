#!/usr/bin/env bash
# Build the macOS arm64 LGPL v2.1+ shared FFmpeg and package it as the Release zip.
#
# One script, run from a checkout of this repository on Apple silicon (Xcode command
# line tools, CMake, curl). The sources are the Release's own tarballs, checked
# against their SHA-256. The configure line is the one loopeek and loopeek-qt build
# and test with (LGPL, Snappy for HAP, VideoToolbox / AudioToolbox), less their
# --extra-version: `ffmpeg -version` says the bare version, as the Windows build does.
#
#   FFMPEG_TAG      FFmpeg tag               (default n9.1)
#   FFMPEG_SHA256   SHA-256 of <tag>.tar.gz  (default: n9.1's)
#   SNAPPY_VERSION  Snappy version           (default 1.2.2)
#   SNAPPY_SHA256   SHA-256 of its tarball   (default: 1.2.2's)
#   MACOS_MIN       minimum macOS            (default 14.4, Qt 6.12's minimum)
#
# Output: dist/ffmpeg-macos-<version>-lgpl21-<tag>-arm64.zip
# Sources are cached in vendor/src (gitignored). zlib is the system's own and is
# not redistributed.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
FFMPEG_TAG="${FFMPEG_TAG:-n9.1}"
FFMPEG_SHA256="${FFMPEG_SHA256:-0ac7c9b9806b58eda00a528dcba316a2f33d291d949438900efa811d04b051bd}"
SNAPPY_VERSION="${SNAPPY_VERSION:-1.2.2}"
SNAPPY_SHA256="${SNAPPY_SHA256:-90f74bc1fbf78a6c56b3c4a082a05103b3a56bb17bca1a27e052ea11723292dc}"
MACOS_MIN="${MACOS_MIN:-14.4}"

VERSION="${FFMPEG_TAG#n}"
NAME="ffmpeg-macos-$VERSION-lgpl21"
ZIP="$REPO/dist/$NAME-$FFMPEG_TAG-arm64.zip"
FFMPEG_URL="https://github.com/FFmpeg/FFmpeg/archive/refs/tags/$FFMPEG_TAG.tar.gz"
SNAPPY_URL="https://github.com/google/snappy/archive/refs/tags/$SNAPPY_VERSION.tar.gz"
SRC_CACHE="$REPO/vendor/src"
JOBS="$(sysctl -n hw.ncpu)"

die() { echo "error: $*" >&2; exit 1; }

[ "$(uname -s)" = Darwin ] || die "macOS only"
[ "$(uname -m)" = arm64 ] || die "Apple silicon only (this build is arm64)"
for tool in cmake curl shasum otool install_name_tool codesign lipo zip unzip ditto; do
    command -v "$tool" >/dev/null || die "$tool not found"
done

# --- sources -------------------------------------------------------------------
fetch() { # url file sha256
    local url=$1 file=$2 sum=$3
    if [ ! -f "$file" ]; then
        echo "==> Fetching $url"
        curl -fsSL -o "$file.part" "$url"
        mv "$file.part" "$file"
    fi
    echo "$sum  $file" | shasum -a 256 -c - >/dev/null || die "SHA-256 mismatch: $file"
}
mkdir -p "$SRC_CACHE"
fetch "$FFMPEG_URL" "$SRC_CACHE/$FFMPEG_TAG.tar.gz" "$FFMPEG_SHA256"
fetch "$SNAPPY_URL" "$SRC_CACHE/snappy-$SNAPPY_VERSION.tar.gz" "$SNAPPY_SHA256"

# --- stage ---------------------------------------------------------------------
# FFmpeg stores its configure line, paths included, in every library: build in a
# fixed folder that names no user, then copy the result out.
STAGE="/private/tmp/ffmpeg-lgpl-builds-$FFMPEG_TAG-macos"
mkdir "$STAGE" || die "$STAGE exists; remove it if no build is running"
trap 'rm -rf "$STAGE"' EXIT
DEPS="$STAGE/deps"
PREFIX="$STAGE/prefix"
mkdir -p "$STAGE/src" "$DEPS" "$PREFIX"
tar -xzf "$SRC_CACHE/$FFMPEG_TAG.tar.gz" -C "$STAGE/src"
tar -xzf "$SRC_CACHE/snappy-$SNAPPY_VERSION.tar.gz" -C "$STAGE/src"
FFMPEG_SRC="$STAGE/src/FFmpeg-${FFMPEG_TAG}"
SNAPPY_SRC="$STAGE/src/snappy-$SNAPPY_VERSION"
[ -x "$FFMPEG_SRC/configure" ] || die "no configure in $FFMPEG_SRC"

export MACOSX_DEPLOYMENT_TARGET="$MACOS_MIN"
export PKG_CONFIG_LIBDIR="" # nothing from Homebrew or elsewhere
unset PKG_CONFIG_PATH FFMPEG_DIR CPATH C_INCLUDE_PATH LIBRARY_PATH

# --- snappy (static, linked into avcodec) -----------------------------------------
echo "==> Building snappy $SNAPPY_VERSION"
cmake -S "$SNAPPY_SRC" -B "$STAGE/snappy-build" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$DEPS" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=11.0 \
    -DBUILD_SHARED_LIBS=OFF \
    -DSNAPPY_BUILD_TESTS=OFF \
    -DSNAPPY_BUILD_BENCHMARKS=OFF \
    -DSNAPPY_INSTALL=ON >/dev/null
cmake --build "$STAGE/snappy-build" --parallel "$JOBS" >/dev/null
cmake --install "$STAGE/snappy-build" >/dev/null

# --- FFmpeg ----------------------------------------------------------------------
CONFIGURE=(
    --prefix="$PREFIX"
    --pkg-config-flags=--static
    --extra-cflags="-I$DEPS/include"
    --extra-ldflags="-L$DEPS/lib"
    "--extra-libs=-lsnappy -lc++"
    --enable-shared
    --disable-static
    --disable-doc
    --disable-ffplay
    --disable-network
    --disable-xlib
    --disable-libxcb
    --disable-libxcb-shm
    --disable-libxcb-xfixes
    --disable-libxcb-shape
    --enable-pthreads
    --enable-neon
    --enable-libsnappy
    --enable-videotoolbox
    --enable-audiotoolbox
)
echo "==> Configuring FFmpeg $FFMPEG_TAG"
mkdir "$STAGE/ffmpeg-build"
(cd "$STAGE/ffmpeg-build" && PKG_CONFIG_PATH="$DEPS/lib/pkgconfig" "$FFMPEG_SRC/configure" "${CONFIGURE[@]}" >/dev/null)
echo "==> Building FFmpeg"
make -C "$STAGE/ffmpeg-build" -j"$JOBS" >/dev/null
make -C "$STAGE/ffmpeg-build" install >/dev/null

# --- relocatable layout: bin/ and lib/ beside each other ---------------------------
# Every reference to a sibling library is @rpath/lib<name>.<major>.dylib. Libraries
# find their siblings through @loader_path, the programs through ../lib.
LIB="$PREFIX/lib"
relink() { # file rpath
    local file=$1 rpath=$2 dep base old
    # A library's name is its major-version one (libavcodec.63.dylib), as FFmpeg's own
    # install name is, so that whatever links against it records that name.
    case "$file" in
        *.dylib) install_name_tool -id "@rpath/$(basename "$file" | sed -E 's/^(lib[a-z]+\.[0-9]+)\..*dylib$/\1.dylib/')" "$file" ;;
    esac
    otool -L "$file" | awk 'NR > 1 { print $1 }' | { grep -F "$LIB/" || true; } | while read -r dep; do
        base="$(basename "$dep")"
        install_name_tool -change "$dep" "@rpath/$base" "$file"
    done
    otool -l "$file" | awk '/LC_RPATH/ { f = 1 } f && $1 == "path" { print $2; f = 0 }' | while read -r old; do
        install_name_tool -delete_rpath "$old" "$file"
    done
    install_name_tool -add_rpath "$rpath" "$file"
    codesign --force --sign - "$file"
}
while IFS= read -r dylib; do
    relink "$dylib" @loader_path
done < <(find "$LIB" -maxdepth 1 -name '*.dylib' -type f)
for program in ffmpeg ffprobe; do
    relink "$PREFIX/bin/$program" @executable_path/../lib
done

# --- package ---------------------------------------------------------------------
PKG="$STAGE/pkg/$NAME"
mkdir -p "$PKG/bin" "$PKG/lib"
cp "$PREFIX/bin/ffmpeg" "$PREFIX/bin/ffprobe" "$PKG/bin/"
# The dylibs and their version symlinks, nothing else (no pkgconfig, no .a).
(cd "$LIB" && find . -maxdepth 1 -name '*.dylib' -print0 | xargs -0 -I{} cp -P {} "$PKG/lib/")
ditto "$PREFIX/include" "$PKG/include"
cp "$FFMPEG_SRC/COPYING.LGPLv2.1" "$PKG/LICENSE.txt"
public_configure="$(printf '%s ' "${CONFIGURE[@]}" | sed -e "s|$PREFIX|<prefix>|g" -e "s|$DEPS|<deps>|g" -e 's/ $//')"
cat >"$PKG/ORIGIN.txt" <<EOF
# Written by scripts/build-ffmpeg-macos.sh — do not hand-edit.
kind=selfbuild
ffmpeg_tag=$FFMPEG_TAG
ffmpeg_tag_url=https://github.com/FFmpeg/FFmpeg/tree/$FFMPEG_TAG
ffmpeg_tarball_url=$FFMPEG_URL
ffmpeg_tarball_sha256=$FFMPEG_SHA256
builds_release_url=https://github.com/TTI-DCS/ffmpeg-lgpl-builds/releases/tag/$FFMPEG_TAG
license=LGPLv2.1+
platform=macos-arm64
macos_min=$MACOS_MIN
snappy_version=$SNAPPY_VERSION
snappy_tarball_url=$SNAPPY_URL
snappy_tarball_sha256=$SNAPPY_SHA256
snappy_license=BSD-3-Clause
zlib=system (macOS /usr/lib/libz.1.dylib; not redistributed)
configure=./configure $public_configure
EOF

# --- checks ----------------------------------------------------------------------
echo "==> Checking"
CHECK="$STAGE/check"
mkdir "$CHECK"
mkdir -p "$(dirname "$ZIP")"
rm -f "$ZIP"
(cd "$STAGE/pkg" && zip -qry "$ZIP" "$NAME")
(cd "$CHECK" && unzip -q "$ZIP") # check what was zipped, from another folder
C="$CHECK/$NAME"
FF="$C/bin/ffmpeg"
"$FF" -hide_banner -version >/dev/null || die "bin/ffmpeg does not start from the zip"
"$C/bin/ffprobe" -hide_banner -version >/dev/null || die "bin/ffprobe does not start from the zip"
banner="$("$FF" -hide_banner -version | head -n 1)"
[[ "$banner" == "ffmpeg version $VERSION "* ]] || die "version banner is not the bare $VERSION: $banner"
config="$("$FF" -hide_banner -buildconf)"
for flag in --enable-gpl --enable-version3 --enable-nonfree; do
    ! grep -qF -- "$flag" <<<"$config" || die "$flag in the configure line"
done
"$FF" -hide_banner -L | grep -q "GNU Lesser General Public" || die "licence banner is not LGPL"
for decoder in dxv notchlc hap; do
    "$FF" -hide_banner -decoders | awk '{print $2}' | grep -qx "$decoder" || die "decoder $decoder missing"
done
for encoder in hap prores_ks png exr h264_videotoolbox; do
    "$FF" -hide_banner -encoders | awk '{print $2}' | grep -qx "$encoder" || die "encoder $encoder missing"
done
binaries=("$C/bin/ffmpeg" "$C/bin/ffprobe")
while IFS= read -r f; do binaries+=("$f"); done < <(find "$C/lib" -name '*.dylib' -type f)
for f in "${binaries[@]}"; do
    codesign --verify --strict "$f" || die "signature invalid: $f"
    minos="$(otool -l "$f" | awk '/LC_BUILD_VERSION/ { f = 1 } f && $1 == "minos" { print $2; exit }')"
    [ "$minos" = "$MACOS_MIN" ] || die "minos $minos (want $MACOS_MIN): $f"
    lipo -archs "$f" | grep -qx arm64 || die "not arm64 only: $f"
    if otool -L "$f" | tail -n +2 | grep -E '/opt/homebrew|/usr/local|/Users/|/private/'; then
        die "non-system absolute library path in $f"
    fi
    case "$f" in
        *.dylib)
            id="$(otool -D "$f" | tail -n 1)"
            [[ "$id" =~ ^@rpath/lib[a-z]+\.[0-9]+\.dylib$ ]] || die "install name $id: $f"
            ;;
    esac
    while read -r ref; do
        [ -e "$C/lib/${ref#@rpath/}" ] || die "$f refers to $ref, which is not in lib/"
    done < <(otool -L "$f" | tail -n +2 | awk '{print $1}' | grep '^@rpath/' || true)
done
# Published files must not name the builder: no home folder, no user name.
leaks="$(grep -rlaE -e "$HOME" -e "/Users/" -e "$(id -un)" "$C" || true)"
[ -z "$leaks" ] || die "builder path or name in: $leaks"
grep -q -- '--prefix=<prefix>' "$C/ORIGIN.txt" || die "ORIGIN.txt configure line is not generic"

echo "==> Done"
echo "    $ZIP"
echo "    sha256 $(shasum -a 256 "$ZIP" | cut -d' ' -f1)"
