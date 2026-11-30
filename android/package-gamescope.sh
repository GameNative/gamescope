#!/usr/bin/env bash
# package-gamescope.sh — produce the GameNative-bundled gamescope payload:
#
#   1. <GameNative>/app/src/main/assets/gamescope-gamenative-<date>.tzst
#      tar+zstd rooted at bin/ lib/ share/ (extracted to filesDir/gamescope/
#      by XServerScreen.refreshComponentsFiles — the pulseaudio pattern).
#   2. <GameNative>/app/src/main/jniLibs/arm64-v8a/libgamenative_drm.so
#      (from gamenative-drm's tools/build-android.sh; 16 KB pages).
#
# The sibling projects are expected next to this checkout; each is overridable
# with the env var named beside it.
#
# Usage: android/package-gamescope.sh [YYYYMMDD]   (default: today)
#
# Library resolution is recursive over DT_NEEDED, pulling from the termux
# prefix and the NDK sysroot, skipping bionic/NDK-public system libs
# (loaded from /system/lib64 on device) and libvulkan.so (the imagefs
# loader+turnip ICD stays the session's vulkan stack for wine). The gamescope
# binary's prefix rpath is a build-time path that won't exist on device;
# runtime resolution comes from LD_LIBRARY_PATH, which the launcher prepends
# with filesDir/gamescope/lib (LD_LIBRARY_PATH beats DT_RUNPATH — no patchelf).
#
# Mesa GL/EGL for Xwayland's glamor: glamor dlopens libEGL.so.1 by exact
# SONAME, so the payload ships glvnd's loader (libEGL.so.1) + GLES shims from
# the termux prefix, and Mesa's EGL vendor (libEGL_mesa.so.0, per the shipped
# 50_mesa.json), libgallium (glapi built in), libgbm, the gbm/dri_gbm backend
# and the DRI drivers under lib/dri from the STAGED minimal Mesa
# (GN_MESA_GLAMOR_STAGE, source in android/mesa-glamor/, which this script
# builds below whenever the stage is missing or older than that source) —
# zink+softpipe, LLVM disabled. That stage has no libLLVM/libxml2/libicu
# dependency, unlike the prefix's libgallium-25.3.5, so those are not shipped. zink dlopens
# libvulkan.so.1 (a name Android does not provide — its loader is libvulkan.so),
# so the payload carries Mesa's loader explicitly.

set -euo pipefail

GS_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WS_DIR="$(dirname "$GS_DIR")"
GNDRM_DIR="${GNDRM_DIR:-$WS_DIR/gamenative-drm}"
GN_DIR="${GN_DIR:-$WS_DIR/GameNative}"
DEPS="${GAMESCOPE_TERMUX_PREFIX:-$HOME/termuxfs/aarch64/data/data/com.termux/files/usr}"
# Staged minimal Mesa (android/mesa-glamor/build-mesa-glamor.sh): zink +
# softpipe gallium, glvnd EGL/GBM platform, LLVM DISABLED. The packager prefers
# this stage for every Mesa/GBM file it provides, so the payload does not carry
# the termux prefix's LLVM-bound Mesa (libgallium-25.3.5 + libLLVM +
# libxml2/libicu). libglvnd's loader/GLES libs and everything else still come
# from the prefix.
GN_MESA_GLAMOR_STAGE="${GN_MESA_GLAMOR_STAGE:-$GS_DIR/build-android-mesa-glamor/stage}"
# Second Mesa stage: the GL a *guest* loads (android/mesa-gl/build-mesa-gl.sh),
# GLX + DRI3 + kopper rather than the glamor stage's GLES/EGL.
GN_MESA_GL_STAGE="${GN_MESA_GL_STAGE:-$GS_DIR/build-android-mesa-gl/stage}"
# macOS writes an AppleDouble "._name" sibling for every file it copies or
# archives, which lands in the payload as a thousand extra members. BSD cp and
# tar honour this; on Linux it is inert.
export COPYFILE_DISABLE=1

DATE="${1:-$(date +%Y%m%d)}"
ASSET_NAME="gamescope-gamenative-$DATE.tzst"
OUT_ASSETS="$GN_DIR/app/src/main/assets"
OUT_JNILIBS="$GN_DIR/app/src/main/jniLibs/arm64-v8a"
# Reproducibility: identical inputs must yield a byte-identical .tzst. The
# archive is normalised (fixed mtime, sorted order, uid/gid 0) below, so the
# filename's date argument does not affect the bytes. A caller-supplied
# SOURCE_DATE_EPOCH wins; else derive it from the tree so rebuilds match.
export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-$(git -C "$GS_DIR" log -1 --format=%ct 2>/dev/null || echo 0)}"

NDK="${ANDROID_NDK_HOME:-}"
if [ -z "$NDK" ]; then
    NDK="$(ls -d "$HOME"/Android/Sdk/ndk/* 2>/dev/null | sort -V | tail -1)"
fi
SYSROOT_LIBS="$NDK/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/lib/aarch64-linux-android"

GAMESCOPE_BIN="$GS_DIR/build-android/src/gamescope"
REAPER_BIN="$GS_DIR/build-android/src/gamescopereaper"
SHIM_SO="$GNDRM_DIR/target/shim/android/aarch64/libgndrm_shim.so"
GNDRM_REL="$GNDRM_DIR/target/aarch64-linux-android/release"
DRM_SO="$GNDRM_REL/libgamenative_drm.so"
ICD_SO="$GNDRM_REL/libadrenotools_gamescope.so"
DMTEST_BIN="$GNDRM_REL/gn-dmabuf-test"
WSITEST_BIN="$GNDRM_REL/gn-wsi-test"
XTREE_BIN="$GNDRM_REL/gn-xtree-probe"
SCALE_BIN="$GNDRM_REL/gn-scaling-mode"
ACTIVATE_EXE="$GNDRM_DIR/target/win32/gn-activate.exe"
LSFG_SO="$GNDRM_REL/liblsfg_engine.so"
# The in-game upscaler's layer: opened by the guest's Vulkan loader when the app
# names it in VK_INSTANCE_LAYERS, never by gamescope's own instance.
LAYER_SO="$GNDRM_REL/libVkLayer_gamescope_npu.so"

# --- prerequisites ----------------------------------------------------------
[ -x "$GAMESCOPE_BIN" ] || bash "$GS_DIR/android/build-gamescope.sh"

# Every gamenative-drm artifact is rebuilt, always. They are read from the drm
# tree's target directory, and a file that exists says nothing about whether it
# is current: a stale libgndrm_shim.so once shipped with a libandroid.so NEEDED
# that its source had already dropped, and nothing in the payload showed it. The
# scripts are incremental, so a current tree costs a few seconds; a stale one
# costs a rebuild.
# The payload carries whatever these scripts produce, so the question the guard
# has to answer is "was this artifact written by this run?", not "is it newer
# than some file". Ages answer that wrongly in both directions: a checkout or a
# rebase rewrites bytes-identical sources and makes a current artifact look
# stale, and a build that silently did nothing leaves a stale one looking fine.
# So the Rust side is always rebuilt — touching the workspace's own sources
# keeps third-party crates cached, which is what holds this to about a minute —
# and every artifact has to come out of this run newer than the mark below.
FRESH_MARK="$(mktemp)"
# Removed once the checks have run: the staging block below replaces this
# script's EXIT trap, so a trap here would leak the file.
find "$GNDRM_DIR/modules" "$GNDRM_DIR/icd_shim" "$GNDRM_DIR/utils" \
    \( -name '*.rs' -o -name 'Cargo.toml' \) -print0 | xargs -0 touch
bash "$GNDRM_DIR/tools/build-lsfg.sh" android \
    || { echo "error: build-lsfg.sh failed" >&2; exit 1; }
bash "$GNDRM_DIR/tools/build-shim.sh" android \
    || { echo "error: build-shim.sh failed" >&2; exit 1; }
bash "$GNDRM_DIR/tools/build-android.sh" \
    || { echo "error: build-android.sh failed" >&2; exit 1; }
# The Win32 helper is a separate toolchain (mingw, not the NDK), so it is its own
# step rather than part of build-android.sh. It has to be rebuilt here for the
# same reason as everything else: the payload ships the file this run produced.
bash "$GNDRM_DIR/tools/build-gn-activate.sh" \
    || { echo "error: build-gn-activate.sh failed" >&2; exit 1; }

for f in "$GAMESCOPE_BIN" "$REAPER_BIN" "$SHIM_SO" "$DRM_SO" "$ICD_SO" "$LSFG_SO" "$LAYER_SO" "$DMTEST_BIN" "$WSITEST_BIN" "$XTREE_BIN" "$SCALE_BIN" "$ACTIVATE_EXE"; do
    [ -e "$f" ] || { echo "error: missing $f" >&2; exit 1; }
done
# An artifact older than FRESH_MARK was not written by the run above: either the
# builders did nothing for it, or one of them failed on a tree whose artifact is
# still the old one. Either way the payload must not carry it.
for f in "$SHIM_SO" "$DRM_SO" "$ICD_SO" "$LSFG_SO" "$LAYER_SO"; do
    [ "$f" -nt "$FRESH_MARK" ] \
        || { echo "error: $f was not rebuilt by this run (stale, or the build failed)" >&2; exit 1; }
done
rm -f "$FRESH_MARK"

# --- staging ----------------------------------------------------------------
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
STAGE="$WORK/stage"
mkdir -p "$STAGE/bin" "$STAGE/lib" "$STAGE/share"

cp "$GAMESCOPE_BIN" "$STAGE/bin/gamescope"
# gamescope spawns "gamescopereaper" via execvp PATH lookup (Utils/Process.cpp
# SpawnProcessInWatchdog); the launcher prepends this bin/ to PATH.
cp "$REAPER_BIN" "$STAGE/bin/gamescopereaper"
cp "$SHIM_SO" "$STAGE/lib/libgndrm_shim.so"

# --- recursive DT_NEEDED resolver -------------------------------------------
# Search order for a given SONAME: the staged minimal Mesa first (so its Mesa/GBM
# files win over the prefix's), then the termux prefix, then the NDK sysroot.
find_lib() {
    local name="$1" p
    p="$(find "$GN_MESA_GLAMOR_STAGE/lib" -maxdepth 1 -name "$name" 2>/dev/null | head -1)"
    [ -n "$p" ] && { printf '%s' "$p"; return; }
    p="$(find "$DEPS/lib" -maxdepth 1 -name "$name" 2>/dev/null | head -1)"
    [ -n "$p" ] && { printf '%s' "$p"; return; }
    find "$SYSROOT_LIBS" -name "$name" 2>/dev/null | head -1
}

resolve_libs() {
    local queue=("$@") name path elf
    local -A seen=()
    while ((${#queue[@]})); do
        elf="${queue[0]}"; queue=("${queue[@]:1}")
        while read -r name; do
            [ -n "$name" ] || continue
            case "$name" in
                # bionic / NDK-public system libs (present on every device).
                # NB: libz.so.1 is NOT system-provided (Android ships libz.so
                # with SONAME libz.so only) — libgallium NEEDs libz.so.1, so it
                # must be shipped; only bare libz.so is skipped.
                libc.so|libm.so|libdl.so|liblog.so|libandroid.so|libz.so|\
                ld-android.so)
                    continue ;;
                # libsync.so: the device's /system/lib64/libsync.so is the
                # real provider (exports sync_wait, which libui.so NEEDs). The
                # NDK sysroot ships only a versioned STUB (sync_merge/
                # sync_file_info/sync_file_info_free @@LIBSYNC, no sync_wait,
                # DT_NEEDED on itself) under <api>/libsync.so. The staged
                # libgallium NEEDs libsync.so, so without this
                # skip the resolver copies the stub into lib/, where it shadows
                # /system/lib64/libsync.so by SONAME and breaks libui's import
                # (gamescope cannot exec: cannot locate symbol "sync_wait").
                libsync.so)
                    continue ;;
                # gamescope must share the imagefs vulkan loader + turnip ICD
                # for the WINE/guest path. The zink GL driver's libvulkan.so.1
                # is staged explicitly below, outside this resolver.
                libvulkan.so|libvulkan.so.*)
                    continue ;;
                # wine-internal unix libs (resolved from wine's own lib dir)
                ntdll.so|win32u.so|libwine.so*)
                    continue ;;
            esac
            [ "${seen[$name]:-}" ] && continue
            seen[$name]=1
            path="$(find_lib "$name")"
            if [ -z "$path" ]; then
                echo "  UNRESOLVED: $name (needed by ${elf##*/})" >&2
                continue
            fi
            cp -L "$path" "$STAGE/lib/$name"
            queue+=("$STAGE/lib/$name")
        done < <(readelf -d "$elf" | grep NEEDED | sed -E 's/.*\[(.*)\]/\1/')
    done
}
resolve_libs "$STAGE/bin/gamescope" "$STAGE/bin/gamescopereaper"

# --- Mesa GL/EGL stack for Xwayland glamor ----------------------------------
# Xwayland's glamor dlopens "libEGL.so.1" by exact SONAME (glvnd loader). The
# glvnd loader finds its vendor via __EGL_VENDOR_LIBRARY_DIRS (its compiled-in
# dirs are termux-prefix paths absent on device); the vendor's library_path in
# 50_mesa.json is "libEGL_mesa.so.0".
#
# The EGL vendor / gallium / GBM files come from the staged minimal Mesa
# (LLVM-free); libglvnd's loader + GLES shims are NOT built by that stage, so
# they still come from the termux prefix. libgbm.so.1 satisfies the DT_NEEDED of
# libEGL_mesa/libdril, and libgbm.so is the exact name Xwayland dlopens.
# glapi is part of libgallium since Mesa 25.1, whose name carries the Mesa
# version, and the GALLIUM_SO glob below is the only place its version is read.
# The stage is a build product of this tree, so the packager makes it current the
# way it treats every gamenative-drm artifact: a directory that exists says
# nothing about whether it is current. What shipped for months was a 25.0-devel
# stage from a retired repo that no build step in this loop ever refreshed —
# glamor ran the old gallium while the tree described 26.x. Missing, built from
# a different Mesa version, or older than android/mesa-glamor/ all mean rebuild.
MESA_VERSION="$(sed -n 's/^MESA_VERSION="\(.*\)"/\1/p' "$GS_DIR/android/mesa-glamor/fetch-mesa.sh")"
[ -n "$MESA_VERSION" ] || { echo "error: no MESA_VERSION in android/mesa-glamor/fetch-mesa.sh" >&2; exit 1; }
ensure_mesa_stage() {
    local want="$GN_MESA_GLAMOR_STAGE/lib/libgallium-$MESA_VERSION.so" newer
    if [ -f "$want" ]; then
        newer="$(find "$GS_DIR/android/mesa-glamor" -type f ! -name '*.md' \
            -newer "$want" -print -quit)"
        [ -n "$newer" ] || return 0
        echo "mesa-glamor: $newer is newer than the staged Mesa $MESA_VERSION — rebuilding"
    elif [ -d "$GN_MESA_GLAMOR_STAGE" ]; then
        echo "mesa-glamor: no libgallium-$MESA_VERSION.so in $GN_MESA_GLAMOR_STAGE — rebuilding"
    else
        echo "mesa-glamor: building the Mesa $MESA_VERSION stage at $GN_MESA_GLAMOR_STAGE"
    fi
    bash "$GS_DIR/android/mesa-glamor/build-mesa-glamor.sh"
}
ensure_mesa_stage
GALLIUM_SO=("$GN_MESA_GLAMOR_STAGE"/lib/libgallium-*.so)
[ "${#GALLIUM_SO[@]}" = 1 ] && [ -f "${GALLIUM_SO[0]}" ] || {
    echo "error: expected one libgallium-*.so in $GN_MESA_GLAMOR_STAGE/lib" >&2; exit 1; }
MESA_STAGE_SONAMES=(
    libEGL_mesa.so.0          # glvnd vendor, 50_mesa.json library_path
    "${GALLIUM_SO[0]##*/}"
    libgbm.so.1               # DT_NEEDED of libEGL_mesa / DRI drivers
    libgbm.so                 # Xwayland dlopens this exact name
)
GLVND_PREFIX_SONAMES=(
    libEGL.so.1               # the name glamor asks for (glvnd loader)
    libGLESv2.so.2
    libGLESv1_CM.so.1
    libGLdispatch.so.0
)
for n in "${MESA_STAGE_SONAMES[@]}"; do cp -L "$GN_MESA_GLAMOR_STAGE/lib/$n" "$STAGE/lib/$n"; done
for n in "${GLVND_PREFIX_SONAMES[@]}"; do cp -L "$DEPS/lib/$n" "$STAGE/lib/$n"; done
resolve_libs "${MESA_STAGE_SONAMES[@]/#/$STAGE/lib/}" \
             "${GLVND_PREFIX_SONAMES[@]/#/$STAGE/lib/}"

# zink renders GL over Vulkan→turnip (keeps the device GPU in the path). zink
# dlopens "libvulkan.so.1"; Android only ships libvulkan.so, so the payload
# carries Mesa's loader. It reads VK_ICD_FILENAMES, which the launcher points
# at the session's adrenotools shim json — the same ICD stack the rest of the
# session uses. (libvulkan.so itself stays skipped above for the wine path.)
cp -L "$DEPS/lib/libvulkan.so.1" "$STAGE/lib/libvulkan.so.1"
resolve_libs "$STAGE/lib/libvulkan.so.1"

# DRI drivers: the staged minimal Mesa ships one libdril_dri.so with the
# per-driver names as symlinks; the requested name selects the gallium driver.
# Ship libdril plus the names we select (zink primary, swrast/kms_swrast
# fallbacks) — replacing the prefix's full 42-driver set. LIBGL_DRIVERS_PATH
# (launcher) overrides the compiled-in prefix default.
mkdir -p "$STAGE/lib/dri"
cp -L "$GN_MESA_GLAMOR_STAGE/lib/dri/libdril_dri.so" "$STAGE/lib/dri/libdril_dri.so"
for d in zink_dri.so swrast_dri.so kms_swrast_dri.so; do
    ln -sfn libdril_dri.so "$STAGE/lib/dri/$d"
done
resolve_libs "$STAGE/lib/dri/libdril_dri.so"

# GBM DRI backend: libgbm dlopens the dri backend from its backend dir.
mkdir -p "$STAGE/lib/gbm"
cp -L "$GN_MESA_GLAMOR_STAGE/lib/gbm/dri_gbm.so" "$STAGE/lib/gbm/dri_gbm.so"
resolve_libs "$STAGE/lib/gbm/dri_gbm.so"

# --- the guest's GL: GLX + DRI3 + kopper (android/mesa-gl) ---------------------
# A GL guest loads libGL.so.1 through wine's opengl32. The container image's own
# library is Mesa 24.3's glx/xlib build, which presents with XShmPutImage: the
# frames are copied into the X server and never create a Vulkan surface, so the
# shim sees no swapchain, applies no acquire cap, generates nothing and never gets
# a release note. This one presents through GLX/DRI3 (kopper), so the client
# creates a surface from its X window and rides the same ring and the same gate as
# a Vulkan guest.
#
# -Dglvnd=disabled means this is one monolithic library that dispatches nothing,
# so no libGLX_mesa vendor for glvnd to find is needed. glapi is built in
# (-Dshared-glapi=disabled), so the imagefs's Mesa 24.3 libglapi.so.0 is
# untouched: nothing at this path links it.
ensure_mesa_gl_stage() {
    local want
    want="$(ls "$GN_MESA_GL_STAGE"/lib/libGL.so.1.* 2>/dev/null | head -1)"
    if [ -n "$want" ] && [ -z "$(find "$GS_DIR/android/mesa-gl" -type f -newer "$want" 2>/dev/null | head -1)" ]; then
        return 0
    fi
    echo "mesa-gl: building the guest GL stage at $GN_MESA_GL_STAGE"
    bash "$GS_DIR/android/mesa-gl/build-mesa-gl.sh"
}
ensure_mesa_gl_stage
GL_LIB="$(ls "$GN_MESA_GL_STAGE"/lib/libGL.so.1.* 2>/dev/null | head -1)"
[ -f "$GL_LIB" ] || { echo "error: no libGL.so.1.* in $GN_MESA_GL_STAGE/lib" >&2; exit 1; }
GL_GALLIUM=("$GN_MESA_GL_STAGE"/lib/libgallium-*.so)
[ "${#GL_GALLIUM[@]}" = 1 ] && [ -f "${GL_GALLIUM[0]}" ] || {
    echo "error: expected one libgallium-*.so in $GN_MESA_GL_STAGE/lib" >&2; exit 1; }
# Its own directory, because both Mesa stages emit the same megadriver soname
# (libgallium-26.2.6.so) and one would overwrite the other. lib/gl comes first on
# LD_LIBRARY_PATH (launcher), so a GL guest resolves this libGL and this gallium.
# Both are the same Mesa version, so the split cannot produce two different
# gallium APIs in one process.
#
# The same directory also carries this build's EGL + GBM, and that is what the
# *server* side of the socket loads: Xwayland's glamor is EGL-on-GBM. With the
# glamor stage's EGL (libglvnd's dispatch stub, compiled for termux-prefix vendor
# dirs) Xwayland logged "Failed to make EGL context current with GL" and
# "with GLES2", then disabled glamor and fell back to software — and every GL
# client then reported "DRI3 not available" and stayed off the shim. This one is
# glvnd=disabled, so LIBEGL IS the implementation and there is no vendor lookup
# to get wrong. GBM comes with it because EGL's GBM platform is linked against
# it, and libgbm's dri backend must be the one built from the same tree.
mkdir -p "$STAGE/lib/gl/dri" "$STAGE/lib/gl/gbm"
cp -L "$GL_LIB" "$STAGE/lib/gl/libGL.so.1.2.0"
ln -sfn libGL.so.1.2.0 "$STAGE/lib/gl/libGL.so.1"
ln -sfn libGL.so.1 "$STAGE/lib/gl/libGL.so"
cp -L "${GL_GALLIUM[0]}" "$STAGE/lib/gl/${GL_GALLIUM[0]##*/}"
cp -L "$GN_MESA_GL_STAGE/lib/dri/libdril_dri.so" "$STAGE/lib/gl/dri/libdril_dri.so"
ln -sfn libdril_dri.so "$STAGE/lib/gl/dri/zink_dri.so"
GL_EGL=(libEGL.so.1 libgbm.so.1)
for n in "${GL_EGL[@]}"; do
    src="$(ls "$GN_MESA_GL_STAGE/lib/$n".*.* 2>/dev/null | head -1)"
    [ -f "$src" ] || { echo "error: no $n.*.* in $GN_MESA_GL_STAGE/lib" >&2; exit 1; }
    cp -L "$src" "$STAGE/lib/gl/$n.0.0"
    ln -sfn "$n.0.0" "$STAGE/lib/gl/$n"
    ln -sfn "$n" "$STAGE/lib/gl/${n%.*}"
done
cp -L "$GN_MESA_GL_STAGE/lib/gbm/dri_gbm.so" "$STAGE/lib/gl/gbm/dri_gbm.so"
# The server's glamor runs on GLES2, not GL: Mesa's EGL refuses EGL_OPENGL_API
# under DETECT_OS_ANDROID ("OpenGL is not a valid/supported API on Android",
# src/egl/main/eglcurrent.h), so eglBindAPI(EGL_OPENGL_API) returns
# EGL_BAD_PARAMETER and the display advertises only EGL_OPENGL_ES. That leaves
# the GLES2 path as the only one Xwayland can take -- and it needs a real
# libGLESv2. The one in lib/ is libglvnd's dispatch stub from the termux prefix:
# it resolves entry points through libGLdispatch, whose vendor is registered by a
# glvnd EGL vendor library, and this stage is glvnd=disabled, so every GLES call
# came back NULL and glamor stopped at "glGetString() returned NULL, your GL is
# broken". This copy is the same Mesa, monolithic, so it needs no vendor.
# Measured after shipping it: glGetString reports "zink Vulkan 1.4(Turnip Adreno
# (TM) 740)", glamor initialises on GLES2, DRI3 appears, and a GL guest (GLX +
# kopper libGL above) reaches the shim -- the first GL title ever to create a
# swapchain through it.
GL_GLES=(libGLESv2.so.2)
for n in "${GL_GLES[@]}"; do
    src="$(ls "$GN_MESA_GL_STAGE/lib/$n".*.* 2>/dev/null | head -1)"
    [ -f "$src" ] || { echo "error: no $n.*.* in $GN_MESA_GL_STAGE/lib" >&2; exit 1; }
    cp -L "$src" "$STAGE/lib/gl/$n.0.0"
    ln -sfn "$n.0.0" "$STAGE/lib/gl/$n"
    ln -sfn "$n" "$STAGE/lib/gl/${n%.*}"
done
resolve_libs "$STAGE/lib/gl/libGL.so.1.2.0" "$STAGE/lib/gl/${GL_GALLIUM[0]##*/}" \
             "$STAGE/lib/gl/dri/libdril_dri.so" "$STAGE/lib/gl/libEGL.so.1.0.0" \
             "$STAGE/lib/gl/libgbm.so.1.0.0" "$STAGE/lib/gl/gbm/dri_gbm.so" \
             "$STAGE/lib/gl/libGLESv2.so.2.0.0"

# glvnd EGL vendor json (library_path: libEGL_mesa.so.0, resolved from
# LD_LIBRARY_PATH = filesDir/gamescope/lib and .../lib/gl on device).
mkdir -p "$STAGE/share/glvnd/egl_vendor.d"
cp "$GN_MESA_GLAMOR_STAGE/share/glvnd/egl_vendor.d/50_mesa.json" \
   "$STAGE/share/glvnd/egl_vendor.d/"

# --- vulkan driver staging (04 §4.4) ------------------------------------------
# Every process in a GameScope session sees exactly one vulkan ICD — the
# adrenotools shim (VK_ICD_FILENAMES, assembled by the launcher). The shim
# picks per process: gamescope itself → the payload's bundled termux turnip
# (the only turnip build with wayland WSI); guests → the user-selected
# adrenotools driver — passthrough when it has VK_KHR_wayland_surface, the
# WSI proxy (client-side dma-buf swapchain: app renders straight into the
# shim-owned scan-out ring, presents attach/damage/commit on the game's own
# wl_surface, paced by wl_buffer.release) when it doesn't, payload-freedreno
# fallback otherwise.
#
# The shim and both guest smoke-test clients are Rust crates in gamenative-drm
# (icd_shim/ + utils/, built by its tools/build-android.sh — API 28, 16 KB
# pages, link-time wayland/vulkan from GAMESCOPE_TERMUX_PREFIX). The shim's
# NEEDEDs stay libc/libdl/libwayland-client — no libvulkan, every real
# driver call goes through function pointers.
cp "$DEPS/lib/libvulkan_freedreno.so" "$STAGE/lib/"
mkdir -p "$STAGE/share/vulkan/icd.d"
cat > "$STAGE/share/vulkan/icd.d/freedreno_icd.aarch64.json" <<'EOF'
{
    "ICD": {
        "api_version": "1.4.354",
        "library_arch": "64",
        "library_path": "libvulkan_freedreno.so"
    },
    "file_format_version": "1.0.1"
}
EOF
cat > "$STAGE/share/vulkan/icd.d/adrenotools_gamescope.aarch64.json" <<'EOF'
{
    "ICD": {
        "api_version": "1.3.0",
        "library_arch": "64",
        "library_path": "libadrenotools_gamescope.so"
    },
    "file_format_version": "1.0.1"
}
EOF

cp "$ICD_SO" "$STAGE/lib/libadrenotools_gamescope.so"
resolve_libs "$STAGE/lib/libadrenotools_gamescope.so" \
    "$STAGE/lib/libvulkan_freedreno.so"

# Frame generation: the LSFG engine, opened by the ICD on its first device
# create. A leaf library — static libc++, so its only NEEDEDs are libc/libdl/libm
# and the resolver above has nothing to vendor for it.
cp "$GNDRM_REL/liblsfg_engine.so" "$STAGE/lib/liblsfg_engine.so"

# The in-game upscaler's layer. It is not in a layer directory and not in the
# ICD: the app writes the manifest at launch (its library_path is a device path)
# and puts this directory on the guest's VK_LAYER_PATH, naming the layer in
# VK_INSTANCE_LAYERS. That is why nothing here is under share/vulkan — an
# implicit layer in a directory gamescope inherits would load into gamescope's own
# device too, and its vkCreateDevice augmentation is the doc 17 failure mode.
# Leaf library like the LSFG engine: static libc, so no vendored dependency.
cp "$LAYER_SO" "$STAGE/lib/libVkLayer_gamescope_npu.so"

# --- guest smoke-test clients (04 §4.4) ---------------------------------------
# bin/gn-dmabuf-test: client-dmabuf output-half smoke test; bin/gn-wsi-test:
# plain vulkan WSI client (swapchain clear-color presents) exercising the
# shim's whole proxy path as the session guest. Run via
# GUEST_PROGRAM_LAUNCHER_COMMAND=<filesDir>/gamescope/bin/gn-{dmabuf,wsi}-test.
# bin/gn-xtree-probe: X window-tree evidence client (why gamescope does/doesn't
# see the app's window); links the payload's libxcb, run via
#   run-as app.gamenative <filesDir>/gamescope/bin/gn-xtree-probe -display :0
# (LD_LIBRARY_PATH=<filesDir>/gamescope/lib).
cp "$DMTEST_BIN" "$STAGE/bin/gn-dmabuf-test"
cp "$WSITEST_BIN" "$STAGE/bin/gn-wsi-test"
cp "$XTREE_BIN" "$STAGE/bin/gn-xtree-probe"
# bin/gn-scaling-mode: the live Scaling Mode client — sets gamescope's
# GAMESCOPE_NEW_SCALING_SCALER root property over the session's X socket so a
# mode change applies without a relaunch. Spawned by the app per committed
# selection; links the payload's libxcb.
cp "$SCALE_BIN" "$STAGE/bin/gn-scaling-mode"
# bin/gn-activate.exe: a Win32 helper, staged into the container prefix by the
# app and run inside it, which is the only place WM_ACTIVATE can be raised from.
# It is not a Linux binary like the clients above, so it is NOT passed to
# resolve_libs -- mingw's PE has no bionic NEEDEDs. It ships here rather than in
# the app's assets because it only exists for gamescope sessions, and because the
# payload VERSION then invalidates the app's staged copy for free.
cp "$ACTIVATE_EXE" "$STAGE/bin/gn-activate.exe"
resolve_libs "$STAGE/bin/gn-dmabuf-test" "$STAGE/bin/gn-wsi-test" "$STAGE/bin/gn-xtree-probe" "$STAGE/bin/gn-scaling-mode"

# --- data files --------------------------------------------------------------
# gamescope's own installed data (shaders, base EDID, …) via meson install
DESTDIR="$WORK/install"
mkdir -p "$DESTDIR"
meson install -C "$GS_DIR/build-android" --destdir "$(cd "$DESTDIR" && pwd)" --quiet >/dev/null
find "$DESTDIR" -type d -name gamescope -path "*/share/*" -exec cp -a {} "$STAGE/share/" \; 2>/dev/null || true
# Keymap data for libxkbcommon (gamescope's seat reads these at runtime —
# XKB_CONFIG_ROOT in the launcher points here; the
# compiled fallback path is prefix-rewritten below)
[ -d "$DEPS/share/xkeyboard-config-2" ] && cp -a "$DEPS/share/xkeyboard-config-2" "$STAGE/share/"
# libxkbcommon's compiled XKB root is <prefix>/share/X11/xkb — upstream an
# ABSOLUTE symlink into the termux prefix, dangling on device. Recreate it
# as a relative symlink at our in-package copy. (The rest of share/X11 —
# locale etc. — was XWayland-era and is no longer staged.)
mkdir -p "$STAGE/share/X11"
ln -sfn ../xkeyboard-config-2 "$STAGE/share/X11/xkb"
# PNP ID table for monitor names (patch A9: launcher points
# GAMESCOPE_PNP_IDS_PATH at this — the compiled HWDATA_PNP_IDS prefix path
# doesn't exist on device)
mkdir -p "$STAGE/share/hwdata"
[ -f "$DEPS/share/hwdata/pnp.ids" ] && cp "$DEPS/share/hwdata/pnp.ids" "$STAGE/share/hwdata/"

# --- termux prefix rewrite ----------------------------------------------------
# REMOVED (2026-09-25): payload binaries/libs carry compiled-in paths under the
# build prefix (/data/data/com.termux/files/usr/...) — gamescope's HWDATA_PNP_IDS,
# libxkbcommon/libxkbregistry's XKB data root, SCRIPT_DIR/lua module paths. Every
# runtime-relevant one is env-overridden by the launcher instead
# (GAMESCOPE_PNP_IDS_PATH, patch A9; XKB_CONFIG_ROOT — honored by both
# libxkbcommon and libxkbregistry), and SCRIPT_DIR/lua is unused. The old
# equal-length rewrite to /data/data/app.gamenative/f/g/x + launcher symlink is
# gone; nothing resolves under the termux prefix on device anymore.

# --- XWayland payload (doc 05), bundled at the same prefix -------------------
# The Xwayland package is built by gamenative-xwayland/android/package-xwayland.sh
# (bin/Xwayland + bin/xkbcomp + lib/ + share/X11/xkb data + tmp/xkb workdir,
# runtime prefix files/gamescope — same as gamescope itself). Absorb its stage
# into this package root so GameNative ships a single gamescope asset.
XW_DIR="${GN_XWAYLAND_DIR:-$WS_DIR/gamenative-xwayland}"
XW_BIN="$XW_DIR/build-android/hw/xwayland/Xwayland"
# Rebuilt always, like the daemon libraries above and for the same reason: the
# binary comes out of a build directory, so an existing file says nothing about
# whether it is current, and a stale Xwayland is invisible in the payload —
# gamescope only finds out at run time. build-xwayland.sh is incremental (meson
# reconfigure, ninja relinks only what changed), so a current tree costs its
# xkbcomp/xkeyboard-config tail, seconds; a stale one costs a rebuild. The dry
# run is the assertion in place of a find pattern: ninja knows every input,
# including the generated config.h the xkb tail rewrites after the link, which
# a scan of this upstream tree would report as stale on every run.
bash "$XW_DIR/android/build-xwayland.sh"
if ! ninja -C "$XW_DIR/build-android" -n 2>/dev/null | grep -qx 'ninja: no work to do.'; then
    echo "error: $XW_BIN is not current after build-xwayland.sh — ninja still has work" >&2
    exit 1
fi
bash "$XW_DIR/android/package-xwayland.sh" "$DATE" >/dev/null
XW_TZST="$OUT_ASSETS/xwayland-gamenative-$DATE.tzst"
[ -f "$XW_TZST" ] || { echo "error: xwayland payload $XW_TZST not produced" >&2; exit 1; }
tar --zstd -C "$STAGE" -xf "$XW_TZST"
rm -f "$XW_TZST"

# --- staged-Mesa authority re-assert + guard ---------------------------------
# The absorbed Xwayland payload carries its OWN resolver output, and that
# resolver (package-xwayland.sh) searches only the termux prefix: Xwayland
# DT_NEEDEDs libgbm.so, so the Xwayland payload's lib/libgbm.so is the
# prefix's 14,296-byte self-referential stub (no gbm.c gate patch) — the
# extraction above therefore clobbered the patched staged libgbm.so that line
# 172 had just staged. libgbm.so.1 survived only because the prefix has no
# versioned SONAME. The staged minimal Mesa is authoritative for every file it
# provides, so re-assert the MESA_STAGE_SONAMES from the stage after the
# absorption (the same copy step line 172 performs), then verify byte-identity
# of every stage-sourced file. A future clobber, or a reordered staging step,
# fails the build here instead of shipping silently — the class-check that
# would also have caught the earlier libsync defect.
for n in "${MESA_STAGE_SONAMES[@]}"; do
    src="$GN_MESA_GLAMOR_STAGE/lib/$n"
    [ -e "$src" ] || continue
    cp -L "$src" "$STAGE/lib/$n"
done

check_stage_sourced() { # <staged-path> <stage-source>
    local a="$1" b="$2"
    cmp -s "$a" "$b" && return
    echo "GUARD FAIL: $a is not byte-identical to its stage source $b" >&2
    echo "  staged: $(md5sum "$a" 2>/dev/null)" >&2
    echo "  source: $(md5sum "$b" 2>/dev/null)" >&2
    exit 1
}
for n in "${MESA_STAGE_SONAMES[@]}"; do
    [ -e "$GN_MESA_GLAMOR_STAGE/lib/$n" ] || continue
    check_stage_sourced "$STAGE/lib/$n" "$GN_MESA_GLAMOR_STAGE/lib/$n"
done
for f in "$STAGE"/lib/dri/*.so; do
    [ -e "$f" ] || continue
    check_stage_sourced "$f" "$GN_MESA_GLAMOR_STAGE/lib/dri/${f##*/}"
done
check_stage_sourced "$STAGE/lib/gbm/dri_gbm.so" "$GN_MESA_GLAMOR_STAGE/lib/gbm/dri_gbm.so"
echo "guard: stage-sourced Mesa/GBM/DRI files are byte-identical to their staged sources"

# --- archive + jniLib --------------------------------------------------------
mkdir -p "$OUT_ASSETS" "$OUT_JNILIBS"
# Only one payload is ever live (XServerScreen.kt names exactly one); drop
# stale archives so they don't pile up in the repo/APK.
rm -f "$OUT_ASSETS"/gamescope-gamenative-*.tzst
# --- guard: no build-host paths in the stage-sourced Mesa files --------------
# Configure-time prefixes (DEFAULT_BACKENDS_PATH, PIPE_SEARCH_DIR) bake the build
# host's staging tree into a binary; on device that path does not exist and the
# dlopen fails (MESA-LOADER: failed to open dri: ... not found). The staged Mesa
# files must resolve their dirs at runtime from their own location
# (loader_get_sibling_dir), so fail loudly if a host path survives.
# Scope: only the stage-sourced Mesa set -- the Rust shim/ICD binaries embed
# source paths in panic messages by design.
BUILD_PATH_FAIL=0
for f in "${MESA_STAGE_SONAMES[@]/#/$STAGE/lib/}" "$STAGE"/lib/dri/*.so \
         "$STAGE/lib/gbm/dri_gbm.so"; do
    [ -f "$f" ] || continue
    h=$(strings -a "$f" 2>/dev/null | grep -cE '/data/workspace|/home/' || true)
    if [ "$h" != 0 ]; then
        echo "  BUILD-HOST PATH in ${f##*/}: $h occurrence(s)" >&2
        BUILD_PATH_FAIL=1
    fi
done
[ "$BUILD_PATH_FAIL" = 0 ] || {
    echo "FAIL: staged Mesa files carry build-host paths" >&2; exit 1; }

# --- libandroid gate ---------------------------------------------------------
# libandroid.so is the NDK's app-facing platform interface (ANativeWindow,
# AHardwareBuffer), and a file that links it can only load in a namespace that
# carries the NDK stub. That is not this payload's contract, and a stale
# libgndrm_shim.so once shipped a NEEDED on it with nothing in the payload
# showing it — so the whole staged tree is gated, not just the files linked
# here. See android/check-no-libandroid.sh.
bash "$GS_DIR/android/check-no-libandroid.sh" "$STAGE"

# --- page-size gate ----------------------------------------------------------
# Android 15+ devices use 16 KB pages, and a library whose LOAD segments are
# aligned below that cannot be mapped at all. Everything this script builds is
# linked with -Wl,-z,max-page-size=16384 (the cross files, the daemon's
# RUSTFLAGS); the files it copies out of the termux prefix are the ones that can
# lag, so the staged tree is gated here.
PS_BELOW=0
while IFS= read -r f; do
    [ "$(head -c4 "$f" 2>/dev/null | od -An -tx1 | tr -d ' \n')" = "7f454c46" ] || continue
    a=$(LC_ALL=C readelf -lW "$f" 2>/dev/null \
        | awk '$1=="LOAD"{v=strtonum($NF); if(v<m||m==0)m=v} END{print m+0}')
    [ "$a" -ge 16384 ] && continue
    echo "  BELOW 16 KB: ${f#$STAGE/} (LOAD p_align=0x$(printf %x "$a"))" >&2
    PS_BELOW=1
done < <(find "$STAGE" -type f)
[ "$PS_BELOW" = 0 ] || {
    echo "FAIL: staged ELF(s) below 16 KB page alignment — rebuild the source with" >&2
    echo "      -Wl,-z,max-page-size=16384 (a termux-prefix package: refresh it)" >&2
    exit 1; }

# --- permission normalization ------------------------------------------------
# The staged tree inherits its modes from its sources (termux prefix, meson
# install, the absorbed Xwayland payload): directories 0700, plain files 0600,
# libraries 0700. tar stores those verbatim, so the payload could ship a
# read-only, owner-only tree — and the app cannot replace such a tree (a
# recursive delete is a silent no-op on files it cannot write), so a stale
# payload survives. Normalize the archive to the modes it is meant to ship:
# directories 0755, regular files 0644, executable files 0755. Symlinks are
# left untouched (tar stores them as symlinks regardless of their mode).
find "$STAGE" -type d -exec chmod 0755 {} +
find "$STAGE" -type f -perm /111 -exec chmod 0755 {} +
find "$STAGE" -type f ! -perm /111 -exec chmod 0644 {} +

# Reproducible archive: fixed mtime (SOURCE_DATE_EPOCH), entries sorted by name,
# uid/gid 0, so identical staged content packs to identical bytes regardless of
# build timing or filesystem readdir order. --mtime overrides every member's
# mtime; --sort=name fixes the directory walk order.
find "$STAGE" \( -name '._*' -o -name '.DS_Store' \) -delete

tar --owner=0 --group=0 --numeric-owner --sort=name \
    --mtime="@$SOURCE_DATE_EPOCH" \
    --exclude='._*' --exclude='.DS_Store' \
    -C "$STAGE" -cf - bin lib share tmp \
    | zstd -19 -T0 -o "$OUT_ASSETS/$ASSET_NAME"

# The archive is the only thing that matters: check it, not the staging tree.
if zstd -dc "$OUT_ASSETS/$ASSET_NAME" | tar -tf - | grep -qE '(^|/)\._|\.DS_Store'; then
    echo "error: $ASSET_NAME carries macOS AppleDouble files" >&2
    exit 1
fi
cp "$DRM_SO" "$OUT_JNILIBS/libgamenative_drm.so"

# --- report ------------------------------------------------------------------
echo "--- contents ---"
du -sh "$STAGE/bin" "$STAGE/lib" "$STAGE/share"
echo "bins: $(ls "$STAGE/bin" | tr '\n' ' ')"
echo "libs: $(ls "$STAGE/lib" | wc -l) files"
ls -lh "$OUT_ASSETS/$ASSET_NAME" "$OUT_JNILIBS/libgamenative_drm.so"
echo
echo "NOTE: GamescopePayload.kt names the archive this build must match."
grep -oE "gamescope-gamenative-[0-9a-zA-Z._-]*\.tzst" \
    "$GN_DIR/app/src/main/java/app/gamenative/display/GamescopePayload.kt" \
    | sort -u || true
echo "If that differs from $ASSET_NAME, update GamescopePayload.VERSION."
