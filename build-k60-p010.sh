#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$ROOT/work"
OUT="$ROOT/out"
MESA_REPO="https://gitlab.freedesktop.org/mesa/mesa.git"
MESA_REF="8e3d04e2f43534626f4da7ebb71e363e4bc3071c"
P010_MR_PATCH="https://gitlab.freedesktop.org/mesa/mesa/-/merge_requests/45721.patch"
NDK_VERSION="r28c"
ANDROID_API="35"
mkdir -p "$WORK" "$OUT"
WORK="$(cd "$WORK" && pwd)"
OUT="$(cd "$OUT" && pwd)"

die() { echo "ERROR: $*" >&2; exit 1; }
log() { echo "::group::$*"; }

command -v git >/dev/null || die "git missing"
command -v curl >/dev/null || die "curl missing"
command -v unzip >/dev/null || die "unzip missing"
command -v zip >/dev/null || die "zip missing"
command -v meson >/dev/null || die "meson missing"
command -v ninja >/dev/null || die "ninja missing"
command -v glslangValidator >/dev/null || die "glslangValidator missing"

# 1. Fetch exactly the Mesa commit currently used by the device's driver.
MESA="$WORK/mesa"
rm -rf "$MESA"
git init -q "$MESA"
git -C "$MESA" remote add origin "$MESA_REPO"
echo "Fetching Mesa $MESA_REF"
git -C "$MESA" fetch --depth=1 origin "$MESA_REF"
git -C "$MESA" -c advice.detachedHead=false checkout -q FETCH_HEAD
ACTUAL="$(git -C "$MESA" rev-parse HEAD)"
[[ "$ACTUAL" == "$MESA_REF" ]] || die "Mesa ref mismatch: $ACTUAL"
echo "BASE_COMMIT=$ACTUAL"

# 2. Stage 1: teach Mesa's Qualcomm gralloc path that both QCOM P010 HAL
# formats (including UBWC 0x124) are semiplanar DRM_FORMAT_P010. Do not
# overwrite modifier metadata; the QCOM perform() query remains authoritative.
python3 - "$MESA/src/util/u_gralloc/u_gralloc_internal.c" <<'PY'
import os, pathlib, stat, sys, tempfile
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
rows = [
    "{0x11f, YCbCr, 4, DRM_FORMAT_P010}, /* QCOM HAL P010 */",
    "{0x124, YCbCr, 4, DRM_FORMAT_P010}, /* QCOM HAL P010_UBWC */",
]
table_anchor = "static const struct droid_yuv_format droid_yuv_formats[] = {"
nv12_anchor = "   {HAL_PIXEL_FORMAT_YCbCr_420_888, YCbCr, 2, DRM_FORMAT_NV12},"
plane_anchor = "out->num_planes = ycbcr->chroma_step == 2 ? 2 : 3;"
if all(x in s for x in rows) and "drm_fourcc == DRM_FORMAT_P010" in s:
    raise SystemExit("Stage 1 already exists in clean upstream source; refusing an ambiguous build.")
if any(x in s for x in rows) or "drm_fourcc == DRM_FORMAT_P010" in s:
    raise SystemExit("Partial Stage 1 patch detected; refusing to continue.")
for anchor in (table_anchor, nv12_anchor, plane_anchor):
    if s.count(anchor) != 1:
        raise SystemExit(f"Expected exactly one source anchor, found {s.count(anchor)}: {anchor}")
s = s.replace(nv12_anchor, "\n".join("   " + x for x in rows) + "\n" + nv12_anchor, 1)
replacement = """/* P010 is semiplanar (Y + interleaved UV) even though QCOM Gralloc
    * reports chroma_step == 4 for its 16-bit interleaved chroma samples.
    */
   out->num_planes = (drm_fourcc == DRM_FORMAT_P010 ||
                      ycbcr->chroma_step == 2) ? 2 : 3;"""
s = s.replace(plane_anchor, replacement, 1)
mode = stat.S_IMODE(p.stat().st_mode)
fd, tmp = tempfile.mkstemp(prefix=p.name + ".", dir=str(p.parent))
try:
    with os.fdopen(fd, "w", encoding="utf-8", newline="") as f:
        f.write(s)
        f.flush()
        os.fsync(f.fileno())
    os.chmod(tmp, mode)
    os.replace(tmp, p)
except Exception:
    try: os.unlink(tmp)
    except OSError: pass
    raise
for x in rows:
    assert s.count(x) == 1
assert s.count("drm_fourcc == DRM_FORMAT_P010") == 1
print("Stage 1 OK: HAL 0x11f/0x124 -> DRM_FORMAT_P010, logical plane count=2; QCOM modifier query unchanged.")
PY

# 3. Stage 2: full upstream Turnip/Freedreno P010 support from MR !45721.
PATCH="$WORK/mesa-mr-45721.patch"
curl -fL --retry 3 --retry-delay 2 "$P010_MR_PATCH" -o "$PATCH"
test -s "$PATCH" || die "MR !45721 patch download is empty"
git -C "$MESA" apply --check --verbose "$PATCH"
git -C "$MESA" apply --whitespace=nowarn "$PATCH"
git -C "$MESA" diff --check

# Validate the exact source set from MR !45721. Do not assert symbols in unrelated files.
python3 - "$MESA" <<'PY'
import pathlib, subprocess, sys
root = pathlib.Path(sys.argv[1])
changed = set(subprocess.check_output(
    ["git", "-C", str(root), "diff", "--name-only"], text=True
).splitlines())
required = {
    "src/freedreno/ci/freedreno-a702-fails.txt",
    "src/freedreno/vulkan/tu_clear_blit.cc",
    "src/freedreno/fdl/freedreno_layout.h",
    "src/freedreno/vulkan/tu_image.cc",
    "src/freedreno/fdl/fd6_layout.c",
    "src/freedreno/vulkan/tu_formats.cc",
    "src/freedreno/fdl/fd6_format_table.c",
    "src/freedreno/fdl/fd6_view.cc",
}
missing = sorted(required - changed)
if missing:
    raise SystemExit("MR !45721 changed-file validation failed; missing: " + ", ".join(missing))
checks = {
    "src/freedreno/fdl/fd6_format_table.c": ("P010_Y", "P010_UV"),
    "src/freedreno/fdl/freedreno_layout.h": ("fdl_format_is_r8g8",),
    "src/freedreno/vulkan/tu_image.cc": ("fdl_format_is_r8g8",),
}
for rel, tokens in checks.items():
    data = (root / rel).read_text(encoding="utf-8")
    for token in tokens:
        if token not in data:
            raise SystemExit(f"MR !45721 content validation failed: {rel}: {token}")
print("MR !45721 validation OK: all 8 expected changed files and P010 hardware/Vulkan handling markers are present.")
PY
grep -q 'drm_fourcc == DRM_FORMAT_P010' "$MESA/src/util/u_gralloc/u_gralloc_internal.c" || die "QCOM P010 gralloc mapping missing"
git -C "$MESA" diff --check
echo "PATCH_VALIDATION=PASS"
git -C "$MESA" diff --stat
git -C "$MESA" diff --name-only

# 4. Prepare Android NDK r28c (API 35) cross compiler.
NDK_DIR="$WORK/android-ndk-$NDK_VERSION"
if [[ ! -d "$NDK_DIR" ]]; then
    NDK_ZIP="$WORK/android-ndk-$NDK_VERSION-linux.zip"
    curl -fL --retry 3 "https://dl.google.com/android/repository/android-ndk-$NDK_VERSION-linux.zip" -o "$NDK_ZIP"
    unzip -q "$NDK_ZIP" -d "$WORK"
    rm -f "$NDK_ZIP"
fi
NDK_BIN="$NDK_DIR/toolchains/llvm/prebuilt/linux-x86_64/bin"
CC="$NDK_BIN/aarch64-linux-android$ANDROID_API-clang"
CXX="$NDK_BIN/aarch64-linux-android$ANDROID_API-clang++"
[[ -x "$CC" && -x "$CXX" ]] || die "NDK API $ANDROID_API compiler not found"

cat > "$WORK/android-aarch64.txt" <<CROSS
[binaries]
ar = '$NDK_BIN/llvm-ar'
c = ['$CC']
cpp = ['$CXX', '-fno-exceptions', '-fno-unwind-tables', '-fno-asynchronous-unwind-tables', '--start-no-unused-arguments', '-static-libstdc++', '--end-no-unused-arguments']
c_ld = '$NDK_BIN/ld.lld'
cpp_ld = '$NDK_BIN/ld.lld'
strip = '$NDK_BIN/llvm-strip'
pkg-config = ['env', 'PKG_CONFIG_LIBDIR=$NDK_BIN/pkg-config', '$(command -v pkg-config)']

[host_machine]
system = 'android'
cpu_family = 'aarch64'
cpu = 'armv8'
endian = 'little'
CROSS

cat > "$WORK/native.txt" <<'NATIVE'
[binaries]
c = ['cc']
cpp = ['c++']

[build_machine]
system = 'linux'
cpu_family = 'x86_64'
cpu = 'x86_64'
endian = 'little'
NATIVE

# 5. Build only Turnip: Android ARM64 + KGSL.
# IMPORTANT: android-stub=true disables dep_android_mapper4 and dep_android_ui
# in Mesa's top-level meson.build. This build only contains the legacy/QCOM/
# fallback Gralloc providers; it is NOT Mapper4/Mapper5 metadata-capable.
rm -rf "$MESA/build" "$WORK/install"
meson setup "$MESA/build" "$MESA" \
    --cross-file "$WORK/android-aarch64.txt" \
    --native-file "$WORK/native.txt" \
    --prefix "$WORK/install" \
    -Dbuildtype=release \
    -Dstrip=true \
    -Dplatforms=android \
    -Dplatform-sdk-version="$ANDROID_API" \
    -Dandroid-stub=true \
    -Dgallium-drivers= \
    -Dvideo-codecs= \
    -Dvulkan-drivers=freedreno \
    -Dvulkan-beta=true \
    -Dfreedreno-kmds=kgsl \
    -Degl=disabled \
    -Dandroid-libbacktrace=disabled
ninja -C "$MESA/build" -j2
ninja -C "$MESA/build" -j2 install

# 6. Validate the actual ELF, not merely a successful Meson exit code.
LIB="$(find "$WORK/install" -type f -name 'libvulkan_freedreno.so' -print -quit)"
[[ -n "$LIB" && -s "$LIB" ]] || die "libvulkan_freedreno.so was not installed"
READELF="$NDK_BIN/llvm-readelf"
"$READELF" -h "$LIB" | grep -q 'AArch64' || die "Output is not ELF AArch64"
# Android platform builds are Vulkan HAL modules, not desktop Vulkan ICDs.
# Android's loader resolves HAL_MODULE_INFO_SYM_AS_STR ("HMI") via dlsym().
"$NDK_BIN/llvm-nm" -D --defined-only "$LIB" | awk '{print $NF}' | grep -Fxq 'HMI' || die "Android Vulkan HAL symbol HMI missing"
"$READELF" -d "$LIB" | grep -q 'SONAME' || die "ELF SONAME missing"
echo "ANDROID_HAL_SYMBOLS=PASS (HMI present; ICD vk_icdGetInstanceProcAddr intentionally not required)"

cp "$LIB" "$OUT/vulkan.adreno.so"
cp "$LIB" "$OUT/libvulkan_freedreno.so"
cat > "$OUT/build-info.txt" <<INFO
Device target: Redmi K60 / mondrian / SM8475 / Adreno 730
Android target API: $ANDROID_API
ABI: arm64-v8a (AArch64)
Kernel backend: KGSL
Gralloc target: android-stub=true; legacy/QCOM/fallback providers only. Mapper4 and GraphicBufferMapper metadata backends are NOT compiled.
Mesa commit: $ACTUAL
Turnip P010 source: Mesa MR !45721 ($P010_MR_PATCH)
NDK: $NDK_VERSION
ELF validation: AArch64 + Android HAL HMI + SONAME passed
Package note: Android Vulkan HAL driver payload for vulkan.adreno.so; standalone payload only, not a replacement for the user's complete KernelSU module.
INFO
(
  cd "$OUT"
  zip -9 -q "K60_Turnip_P010_Mesa27.0_8e3d04e.zip" vulkan.adreno.so build-info.txt
)
echo "BUILD_RESULT=PASS"
echo "DRIVER_SHA256=$(sha256sum "$OUT/vulkan.adreno.so" | awk '{print $1}')"
