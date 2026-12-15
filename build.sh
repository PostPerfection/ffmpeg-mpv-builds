#!/usr/bin/env bash
# usage: build.sh [step...], steps: deps fetch ffmpeg_configure ffmpeg_build stage licences smoke package sources, default runs deps to package
set -euo pipefail

# FFmpeg release/9.1
FFMPEG_COMMIT=6a99270c64693cc15df80e2fc8ce6b1628a954b5
FFMPEG_VERSION=n9.1-36-g6a99270c64-deckard-p2.4

FFMPEG_URL=https://git.ffmpeg.org/ffmpeg.git

FFMPEG_LICENSE_LINE='License: LGPL version 2.1 or later'
FFMPEG_LIBRARIES=(avcodec avformat avutil avfilter avdevice swscale swresample)
UBUNTU_RUNTIME_PACKAGES=ubuntu-24.04-runtime-packages.txt

ROOT="$(cd "$(dirname "$0")" && pwd)"
WORK="${WORK:-$ROOT/build}"
SOURCES="$WORK/src"
PREFIX="$WORK/prefix"
CONFIGURE_LINES="$WORK/configure"
BUNDLE_ORIGINS="$WORK/bundled-origins.tsv"
DIST="$WORK/dist"
JOBS="${JOBS:-$(getconf _NPROCESSORS_ONLN)}"

case "$(uname -s)" in
    Linux) PLATFORM=linux ARCHIVE_NAME=ffmpeg-mpv-linux-x86_64 ;;
    Darwin) PLATFORM=macos ARCHIVE_NAME=ffmpeg-mpv-macos-arm64 ;;
    MINGW64_NT* | MSYS_NT*)
        PLATFORM=windows ARCHIVE_NAME=ffmpeg-mpv-windows-x86_64
        if [ "${MSYSTEM:-}" != UCRT64 ]; then
            echo "build.sh: run this from an MSYS2 UCRT64 shell, MSYSTEM is '${MSYSTEM:-}'" >&2
            exit 1
        fi
        ;;
    *) echo "build.sh: unsupported system $(uname -s)" >&2; exit 1 ;;
esac
STAGE="$WORK/stage/$ARCHIVE_NAME"

export PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"

record_configure_line() {
    local name="$1"
    shift
    mkdir -p "$CONFIGURE_LINES"
    printf '%s\n' "$*" > "$CONFIGURE_LINES/$name"
}

deps() {
    case "$PLATFORM" in
        linux)
            export DEBIAN_FRONTEND=noninteractive
            apt-get update
            apt-get install -y --no-install-recommends \
                build-essential ca-certificates git nasm pkgconf patchelf \
                python3 xz-utils \
                libdav1d-dev libzimg-dev zlib1g-dev \
                libva-dev libdrm-dev libffmpeg-nvenc-dev
            ;;
        macos)
            brew install --quiet pkgconf dav1d zimg
            ;;
        windows)
            pacman -S --noconfirm --needed git make diffutils zip \
                mingw-w64-ucrt-x86_64-{gcc,nasm,pkgconf,python,tools,binutils} \
                mingw-w64-ucrt-x86_64-{dav1d,zimg,zlib,ffnvcodec-headers}
            ;;
    esac
}

fetch() {
    mkdir -p "$SOURCES"
    local directory="$SOURCES/ffmpeg"
    if [ ! -d "$directory" ]; then
        git init -q "$directory"
        git -C "$directory" fetch -q --depth 1 "$FFMPEG_URL" "$FFMPEG_COMMIT"
        git -C "$directory" -c advice.detachedHead=false checkout -q FETCH_HEAD
        git -C "$directory" apply "$ROOT"/patches/ffmpeg/*.patch
        # ffbuild/version.sh reads FF_VERSION before git describe
        printf '%s\n' "$FFMPEG_VERSION" > "$directory/FF_VERSION"
    fi
    local head
    head="$(git -C "$directory" rev-parse HEAD)"
    if [ "$head" != "$FFMPEG_COMMIT" ]; then
        echo "build.sh: $directory is at $head, the pin is $FFMPEG_COMMIT" >&2
        exit 1
    fi
}

ffmpeg_platform_flags() {
    case "$PLATFORM" in
        linux) echo --enable-pthreads --enable-iconv --enable-ffnvcodec --enable-cuvid --enable-nvdec --enable-vaapi --enable-libdrm ;;
        macos) echo --enable-pthreads --enable-iconv --extra-libs=-liconv --enable-videotoolbox ;;
        windows) echo --enable-w32threads --enable-ffnvcodec --enable-nvdec --enable-d3d11va ;;
    esac
}

# --disable-autodetect so nothing on the build machine joins the link unasked
ffmpeg_configure() {
    local arguments=(
        --prefix="$PREFIX" --libdir="$PREFIX/lib"
        --enable-shared --disable-static
        --disable-programs --disable-doc
        --disable-autodetect --enable-zlib
        --enable-libdav1d --enable-libzimg
    )
    # shellcheck disable=SC2207
    arguments+=($(ffmpeg_platform_flags))
    record_configure_line ffmpeg configure "${arguments[@]}"
    rm -rf "$WORK/build-ffmpeg"
    mkdir -p "$WORK/build-ffmpeg"
    cd "$WORK/build-ffmpeg"
    "$SOURCES/ffmpeg/configure" "${arguments[@]}" | tee configure.out
    grep -qx "$FFMPEG_LICENSE_LINE" configure.out
}

ffmpeg_build() {
    cd "$WORK/build-ffmpeg"
    make -j"$JOBS"
    make install
}

rewrite_pkgconfig() {
    local pc_file="$1" prefix_forms=("$PREFIX")
    [ "$PLATFORM" != windows ] || prefix_forms+=("$(cygpath -m "$PREFIX")")
    for form in "${prefix_forms[@]}"; do
        sed -i.orig -e "s|$form|\${prefix}|g" "$pc_file"
    done
    sed -i.orig \
        -e 's|^prefix=.*|prefix=${pcfiledir}/../..|' \
        -e '/^Requires.private:/d' -e '/^Libs.private:/d' \
        "$pc_file"
    rm -f "$pc_file.orig"
}

# the setup action installs these on ubuntu runners so the system half of the closure is present
ubuntu_runtime_packages() {
    find "$STAGE/lib" -maxdepth 1 -type f -name '*.so*' -exec readelf -d {} + \
        | awk '/NEEDED/ {gsub(/[][]/, "", $5); print $5}' | sort -u \
        | while read -r soname; do
            [ ! -e "$STAGE/lib/$soname" ] || continue
            dpkg -S "$(readlink -f "$(ldconfig -p | awk -v name="$soname" '$1 == name {print $NF; exit}')")" \
                | grep -v '^diversion' | head -1 | cut -d: -f1
        done | sort -u
}

msvc_lib_exe() {
    local vs_root msvc_tools
    vs_root="$("/c/Program Files (x86)/Microsoft Visual Studio/Installer/vswhere.exe" -latest -products '*' \
        -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath | tr -d '\r')"
    msvc_tools="$(ls -d "$(cygpath -u "$vs_root")/VC/Tools/MSVC"/* | sort -V | tail -1)"
    echo "$msvc_tools/bin/Hostx64/x64/lib.exe"
}

# rust's msvc toolchain links against .lib import libraries, mingw only makes .dll.a
windows_import_libraries() {
    local lib_exe
    lib_exe="$(msvc_lib_exe)"
    cd "$STAGE/lib"
    for dll in "$STAGE"/bin/av*.dll "$STAGE"/bin/sw*.dll; do
        local dll_name library
        dll_name="$(basename "$dll" .dll)"
        library="${dll_name%-*}"
        gendef - "$dll" > "$dll_name.def"
        # dash flags because msys rewrites /nologo into a path
        "$lib_exe" -nologo -def:"$dll_name.def" -machine:x64 -out:"$library.lib"
        rm "$dll_name.def" "$library.exp"
    done
    cd "$ROOT"
}

stage() {
    rm -rf "$STAGE"
    mkdir -p "$STAGE/lib/pkgconfig" "$STAGE/include"
    for header_dir in "${FFMPEG_LIBRARIES[@]/#/lib}"; do
        cp -R "$PREFIX/include/$header_dir" "$STAGE/include/"
    done
    for pc_name in "${FFMPEG_LIBRARIES[@]/#/lib}"; do
        cp "$PREFIX/lib/pkgconfig/$pc_name.pc" "$STAGE/lib/pkgconfig/"
        rewrite_pkgconfig "$STAGE/lib/pkgconfig/$pc_name.pc"
    done
    case "$PLATFORM" in
        linux)
            for library in "${FFMPEG_LIBRARIES[@]}"; do
                cp -P "$PREFIX/lib/lib$library.so"* "$STAGE/lib/"
            done
            find "$STAGE/lib" -maxdepth 1 -type f -name '*.so*' -exec patchelf --set-rpath '$ORIGIN' {} \;
            ubuntu_runtime_packages > "$STAGE/$UBUNTU_RUNTIME_PACKAGES"
            ;;
        macos)
            for library in "${FFMPEG_LIBRARIES[@]}"; do
                cp -P "$PREFIX/lib/lib$library".*dylib "$STAGE/lib/"
            done
            python3 "$ROOT/closure.py" bundle --platform macos --stage "$STAGE" --origins "$BUNDLE_ORIGINS"
            ;;
        windows)
            mkdir -p "$STAGE/bin"
            cp "$PREFIX"/bin/*.dll "$STAGE/bin/"
            cp "$PREFIX"/lib/*.dll.a "$STAGE/lib/"
            python3 "$ROOT/closure.py" bundle --platform windows --stage "$STAGE" --origins "$BUNDLE_ORIGINS" \
                --package-prefix "$(cygpath -m "$MINGW_PREFIX")"
            windows_import_libraries
            ;;
    esac
}

licences() {
    local arguments=(
        --platform "$PLATFORM" --stage "$STAGE"
        --allow-list "$ROOT/allow-list/$PLATFORM.tsv"
        --configure-lines "$CONFIGURE_LINES"
        --lgpl-text "$SOURCES/ffmpeg/COPYING.LGPLv2.1"
        --ffmpeg-version "$FFMPEG_VERSION"
    )
    [ "$PLATFORM" = linux ] || arguments+=(--origins "$BUNDLE_ORIGINS")
    [ "$PLATFORM" != windows ] || arguments+=(--package-prefix "$(cygpath -m "$MINGW_PREFIX")")
    python3 "$ROOT/closure.py" check "${arguments[@]}"
}

smoke() {
    python3 "$ROOT/smoke_test.py" "$STAGE" "$FFMPEG_VERSION"
}

package() {
    mkdir -p "$DIST"
    cp "$STAGE/THIRD-PARTY-LICENSES" "$DIST/THIRD-PARTY-LICENSES-$PLATFORM.txt"
    cd "$WORK/stage"
    if [ "$PLATFORM" = windows ]; then
        rm -f "$DIST/$ARCHIVE_NAME.zip"
        zip -qr -X "$DIST/$ARCHIVE_NAME.zip" "$ARCHIVE_NAME"
    else
        tar -cJf "$DIST/$ARCHIVE_NAME.tar.xz" "$ARCHIVE_NAME"
    fi
    cd "$ROOT"
    ls -l "$DIST"
}

source_tarball() {
    local name="$1" directory="$2"
    tar -C "$(dirname "$directory")" --exclude=.git --sort=name --mtime=@0 \
        --owner=0 --group=0 --numeric-owner \
        --transform "s|^$(basename "$directory")|$name|" \
        -cJf "$WORK/sources/$name.tar.xz" "$(basename "$directory")"
}

# one asset with every source tree the archives are built from, plus this recipe
sources() {
    rm -rf "$WORK/sources"
    mkdir -p "$WORK/sources" "$DIST"
    source_tarball "ffmpeg-$FFMPEG_VERSION" "$SOURCES/ffmpeg"
    git -c safe.directory="$ROOT" -C "$ROOT" ls-files -co --exclude-standard -z \
        | tar -C "$ROOT" --null -T - --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner \
            --transform 's|^|ffmpeg-mpv-builds/|' -cJf "$WORK/sources/ffmpeg-mpv-builds-recipe.tar.xz"
    tar -C "$WORK" --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner \
        -cf "$DIST/ffmpeg-mpv-sources.tar" sources
    ls -l "$WORK/sources" "$DIST/ffmpeg-mpv-sources.tar"
}

steps=("$@")
[ ${#steps[@]} -gt 0 ] || steps=(deps fetch ffmpeg_configure ffmpeg_build stage licences smoke package)
for step in "${steps[@]}"; do
    "$step"
done
