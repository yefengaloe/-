#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$ROOT/work"
OUT="$ROOT/out"
MESA_REPO="https://gitlab.freedesktop.org/mesa/mesa.git"
MESA_REF="8e3d04e2f43534626f4da7ebb71e363e4bc3071c"
P010_MR_PATCH="https://gitlab.freedesktop.org/mesa/mesa/-/merge_requests/45721.patch"
NDK_VERSION="r27d"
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
command -v patchelf >/dev/null || die "patchelf missing"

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

# 3.3. Handle Qualcomm's P010_UBWC metadata representation.
# HIDL Mapper4 reports HAL 0x124 as DRM_FORMAT_NV12 + QCOM_COMPRESSED|DX.
# QCOM_TIGHT is the distinct TP10 packing and must NOT be treated as P010.
python3 - "$MESA/src/vulkan/runtime/vk_android.c" "$MESA/src/freedreno/vulkan/tu_image.cc" <<'PY'
import pathlib, re, sys

vk_android = pathlib.Path(sys.argv[1])
tu_image = pathlib.Path(sys.argv[2])

def include_define(path, define_name, define_line):
    s = path.read_text(encoding="utf-8")
    if define_name in s:
        return s
    anchor = '#include "drm-uapi/drm_fourcc.h"\n'
    if s.count(anchor) != 1:
        raise SystemExit(f"{path}: drm_fourcc include anchor mismatch")
    s = s.replace(anchor, anchor + define_line + "\n", 1)
    return s

# Vulkan common AHB format resolver: only the exact K60 HAL/modifier tuple is P010_UBWC.
s = include_define(
    vk_android, "DRM_FORMAT_MOD_QCOM_DX",
    '#ifndef DRM_FORMAT_MOD_QCOM_DX\n'
    '#define DRM_FORMAT_MOD_QCOM_DX fourcc_mod_code(QCOM, 0x2)\n'
    '#endif\n'
    '#ifndef DRM_FORMAT_MOD_QCOM_TIGHT\n'
    '#define DRM_FORMAT_MOD_QCOM_TIGHT fourcc_mod_code(QCOM, 0x4)\n'
    '#endif',
)
old = """case DRM_FORMAT_NV12:
      external_format = VK_FORMAT_G8_B8R8_2PLANE_420_UNORM;
      break;"""
new = """case DRM_FORMAT_NV12:
      /* Only the device-observed HAL 0x124 + QCOM_COMPRESSED|QCOM_DX
       * tuple represents this K60 P010_UBWC allocation. Do not infer P010
       * from a DX modifier on an unrelated NV12 buffer.
       */
      if (desc.format == 0x124) {
         if (info.modifier != (DRM_FORMAT_MOD_QCOM_COMPRESSED | DRM_FORMAT_MOD_QCOM_DX)) {
            mesa_loge("QCOM HAL 0x124 has an unexpected DRM modifier: 0x%llx",
                      (unsigned long long)info.modifier);
            return VK_ERROR_INVALID_EXTERNAL_HANDLE;
         }
         external_format = VK_FORMAT_G10X6_B10X6R10X6_2PLANE_420_UNORM_3PACK16;
         mesa_logi("QCOM P010_UBWC HAL 0x124 mapped to Vulkan P010");
      } else if ((info.modifier & DRM_FORMAT_MOD_QCOM_TIGHT) == DRM_FORMAT_MOD_QCOM_TIGHT) {
         mesa_loge("QCOM TP10/TIGHT external format is not supported by this Turnip build");
         return VK_ERROR_INVALID_EXTERNAL_HANDLE;
      } else {
         external_format = VK_FORMAT_G8_B8R8_2PLANE_420_UNORM;
      }
      break;"""
if s.count(old)!=1:
    raise SystemExit(f"vk_android NV12 case anchor mismatch: {s.count(old)}")
s=s.replace(old,new,1)
s = "\n".join(line.rstrip() for line in s.splitlines()) + "\n"
vk_android.write_text(s,encoding="utf-8")

# Turnip: preserve upstream plain UBWC and scope the DX variant to K60 P010 AHB.
s = include_define(
    tu_image, "DRM_FORMAT_MOD_QCOM_DX",
    '#ifndef DRM_FORMAT_MOD_QCOM_DX\n'
    '#define DRM_FORMAT_MOD_QCOM_DX fourcc_mod_code(QCOM, 0x2)\n'
    '#endif\n'
    '#ifndef DRM_FORMAT_MOD_QCOM_TIGHT\n'
    '#define DRM_FORMAT_MOD_QCOM_TIGHT fourcc_mod_code(QCOM, 0x4)\n'
    '#endif',
)
# Modifier-list path. Mesa's pinned source may additionally guard UBWC with
# !compression_disabled; support both source forms without dropping that guard.
pattern = re.compile(
    r'if\s*\(\s*mod_info->pDrmFormatModifiers\[i\]\s*==\s*DRM_FORMAT_MOD_QCOM_COMPRESSED'
    r'(?:\s*&&\s*!compression_disabled)?\s*\)\s*'
    r'modifier\s*=\s*DRM_FORMAT_MOD_QCOM_COMPRESSED\s*;'
)
m = list(pattern.finditer(s))
if len(m)!=1:
    raise SystemExit(f"tu_image modifier-list selector: expected one match, got {len(m)}")
has_compression_disabled = "compression_disabled" in s
if not has_compression_disabled:
    raise SystemExit("Expected upstream compression_disabled guard in tu_image.cc")
scope_anchor = """      bool compression_disabled =
         image->vk.compr_flags & VK_IMAGE_COMPRESSION_DISABLED_EXT;
"""
scope_replacement = scope_anchor + """      /* DX is a vendor-specific P010 AHB layout on this device, not a
       * generic UBWC modifier for arbitrary Vulkan images.
       */
      const bool qcom_p010_ahb_dx =
         image->vk.format == VK_FORMAT_G10X6_B10X6R10X6_2PLANE_420_UNORM_3PACK16 &&
         vk_image_is_android_hardware_buffer(&image->vk);
"""
if s.count(scope_anchor) != 1:
    raise SystemExit("tu_image scoped DX predicate insertion anchor mismatch")
s = s.replace(scope_anchor, scope_replacement, 1)
replacement = """const uint64_t candidate_modifier = mod_info->pDrmFormatModifiers[i];
            if ((candidate_modifier == DRM_FORMAT_MOD_QCOM_COMPRESSED ||
                 (candidate_modifier == (DRM_FORMAT_MOD_QCOM_COMPRESSED | DRM_FORMAT_MOD_QCOM_DX) &&
                  qcom_p010_ahb_dx)) && !compression_disabled)
               modifier = candidate_modifier;"""
s = pattern.sub(replacement,s,count=1)

# Explicit modifier path: reject TP10/TIGHT instead of interpreting it as P010.
explicit_pattern = re.compile(
    r'assert\s*\(\s*modifier\s*==\s*DRM_FORMAT_MOD_LINEAR\s*\|\|\s*'
    r'modifier\s*==\s*DRM_FORMAT_MOD_QCOM_COMPRESSED\s*\)\s*;'
)
m = list(explicit_pattern.finditer(s))
if len(m)!=1:
    raise SystemExit(f"tu_image explicit-modifier validator: expected one match, got {len(m)}")
explicit_guard = """
         if (modifier != DRM_FORMAT_MOD_LINEAR &&
             modifier != DRM_FORMAT_MOD_QCOM_COMPRESSED &&
             !(modifier == (DRM_FORMAT_MOD_QCOM_COMPRESSED | DRM_FORMAT_MOD_QCOM_DX) &&
               qcom_p010_ahb_dx))
            return vk_error(device, VK_ERROR_FORMAT_NOT_SUPPORTED);"""
s = explicit_pattern.sub(explicit_guard,s,count=1)

# Keep the original compression-control safety check while extending it to DX UBWC.
s = re.sub(
    r'assert\s*\(\s*modifier\s*!=\s*DRM_FORMAT_MOD_QCOM_COMPRESSED\s*\|\|\s*!compression_disabled\s*\)\s*;',
    'assert((modifier != DRM_FORMAT_MOD_QCOM_COMPRESSED && modifier != '
    '(DRM_FORMAT_MOD_QCOM_COMPRESSED | DRM_FORMAT_MOD_QCOM_DX)) || !compression_disabled);',
    s,
    count=1,
)

# Force UBWC for DX only on the matching P010 AndroidHardwareBuffer image.
force_ubwc_pat = re.compile(
    r'if\s*\(\s*modifier\s*==\s*DRM_FORMAT_MOD_QCOM_COMPRESSED\s*\)\s*'
    r'\{\s*assert\s*\(\s*!force_linear_tile\s*\)\s*;\s*'
    r'ubwc_enabled\s*=\s*true\s*;\s*force_ubwc\s*=\s*true\s*;\s*\}'
)
m = list(force_ubwc_pat.finditer(s))
if len(m) != 1:
    raise SystemExit(f"tu_image force_ubwc block: expected one match, got {len(m)}")
s = force_ubwc_pat.sub(
    'if (modifier == DRM_FORMAT_MOD_QCOM_COMPRESSED ||\\n'
    '          (modifier == (DRM_FORMAT_MOD_QCOM_COMPRESSED | DRM_FORMAT_MOD_QCOM_DX) &&\\n'
    '           image->vk.format == VK_FORMAT_G10X6_B10X6R10X6_2PLANE_420_UNORM_3PACK16 &&\\n'
    '           vk_image_is_android_hardware_buffer(&image->vk))) {\\n'
    '         assert(!force_linear_tile);\\n'
    '         ubwc_enabled = true;\\n'
    '         force_ubwc = true;\\n'
    '      }',
    s,
    count=1,
)
s = "\n".join(line.rstrip() for line in s.splitlines()) + "\n"
tu_image.write_text(s,encoding="utf-8")
print("QCOM_P010_DX_AHB_MAPPING=PASS")
print("TURNIP_UBWC_DX_MODIFIER_P010_AHB_ONLY=PASS")
print("TP10_TIGHT_REJECTED=PASS")
PY

grep -q 'QCOM P010_UBWC HAL 0x124 mapped to Vulkan P010' "$MESA/src/vulkan/runtime/vk_android.c" || die "QCOM P010 AHB mapping missing"
grep -q 'qcom_p010_ahb_dx' "$MESA/src/freedreno/vulkan/tu_image.cc" || die "Turnip P010 AHB DX modifier scope missing"
grep -q 'vk_image_is_android_hardware_buffer(&image->vk)' "$MESA/src/freedreno/vulkan/tu_image.cc" || die "Turnip AHB-only DX modifier scope missing"
grep -q 'TP10/TIGHT external format is not supported' "$MESA/src/vulkan/runtime/vk_android.c" || die "TP10/TIGHT safety check missing"

grep -q 'drm_fourcc == DRM_FORMAT_P010' "$MESA/src/util/u_gralloc/u_gralloc_internal.c" || die "QCOM P010 gralloc mapping missing"

python3 - "$MESA" <<'PY'
import pathlib, subprocess, sys
root = pathlib.Path(sys.argv[1])
changed = set(subprocess.check_output(
    ["git", "-C", str(root), "diff", "--name-only"], text=True
).splitlines())
expected = {
    "src/freedreno/ci/freedreno-a702-fails.txt",
    "src/freedreno/vulkan/tu_clear_blit.cc",
    "src/freedreno/fdl/freedreno_layout.h",
    "src/freedreno/vulkan/tu_image.cc",
    "src/freedreno/fdl/fd6_layout.c",
    "src/freedreno/vulkan/tu_formats.cc",
    "src/freedreno/fdl/fd6_format_table.c",
    "src/freedreno/fdl/fd6_view.cc",
    "src/util/u_gralloc/u_gralloc_internal.c",
    "src/vulkan/runtime/vk_android.c",
}
if changed != expected:
    raise SystemExit(
        "Group 1 source scope mismatch; unexpected=" +
        ", ".join(sorted(changed - expected)) +
        "; missing=" + ", ".join(sorted(expected - changed))
    )
print("GROUP1_SOURCE_SCOPE=PASS (only Qualcomm P010 recognition + MR !45721)")
PY
git -C "$MESA" diff --check
echo "PATCH_VALIDATION=PASS"
git -C "$MESA" diff --stat
git -C "$MESA" diff --name-only

# Verify the upstream Android Gralloc provider table has not been modified.
# Group 1 does not alter provider priority or add a Mapper4-specific wrapper.
python3 - "$MESA/src/util/u_gralloc/u_gralloc.c" <<'PY'
import pathlib, sys
s = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
mapper4 = "{.type = U_GRALLOC_TYPE_GRALLOC4, .create = u_gralloc_imapper_api_create}"
qcom = "{.type = U_GRALLOC_TYPE_QCOM, .create = u_gralloc_qcom_create}"
if s.count(mapper4) != 1 or s.count(qcom) != 1:
    raise SystemExit("Unexpected upstream u_gralloc provider table")
if s.index(mapper4) >= s.index(qcom):
    raise SystemExit("Mapper4 is not ahead of legacy QCOM Gralloc")
print("MAPPER4_UPSTREAM_PROVIDER_PRIORITY=PASS")
PY

# 4. Prepare Android NDK r27d (API 35) cross compiler.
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

# Override host pkg-config's zlib with the Android NDK ARM64 sysroot library.
NDK_SYSROOT="$NDK_DIR/toolchains/llvm/prebuilt/linux-x86_64/sysroot"
PKGCONFIG_DIR="$WORK/pkgconfig"
mkdir -p "$PKGCONFIG_DIR"

ZLIB_LIB="$(find -L "$NDK_SYSROOT/usr/lib/aarch64-linux-android" -name libz.so -print 2>/dev/null | sort -V | tail -n 1)"
[[ -n "$ZLIB_LIB" && -s "$ZLIB_LIB" ]] || die "NDK ARM64 libz.so missing"
ZLIB_LIB="$(readlink -f "$ZLIB_LIB")"
ZLIB_LIBDIR="$(dirname "$ZLIB_LIB")"
ZLIB_VERSION="$(sed -n 's/^#define ZLIB_VERSION "\(.*\)"/\1/p' "$NDK_SYSROOT/usr/include/zlib.h" | head -n 1)"
[[ -n "$ZLIB_VERSION" ]] || die "Could not parse NDK zlib version"
cat > "$PKGCONFIG_DIR/zlib.pc" <<PC
prefix=$NDK_SYSROOT/usr
libdir=$ZLIB_LIBDIR
includedir=$NDK_SYSROOT/usr/include
Name: zlib
Description: Android NDK ARM64 zlib
Version: $ZLIB_VERSION
Libs: -L$ZLIB_LIBDIR -lz
Cflags: -I$NDK_SYSROOT/usr/include
PC
export PKG_CONFIG_PATH="$PKGCONFIG_DIR${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
pkg-config --modversion zlib | grep -Fxq "$ZLIB_VERSION" || die "Android zlib pkg-config override failed"
echo "ANDROID_ZLIB_TARGET=$ZLIB_LIB"

cat > "$WORK/android-aarch64.txt" <<CROSS
[binaries]
ar = '$NDK_BIN/llvm-ar'
c = ['$CC']
cpp = ['$CXX', '-fno-exceptions', '-fno-unwind-tables', '-fno-asynchronous-unwind-tables']
c_ld = '$NDK_BIN/ld.lld'
cpp_ld = '$NDK_BIN/ld.lld'
strip = '$NDK_BIN/llvm-strip'
pkg-config = 'pkg-config'

[built-in options]
# System-loaded Vulkan HAL modules cannot rely on an app's private native
# library search path. Statically link libc++ to avoid libc++_shared.so.
cpp_link_args = ['-static-libstdc++']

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

# 5. Build the Group 1 driver on the unmodified Mesa Android-stub Gralloc path.
# Do not inject the Android 15 Mapper4 AIDL/HIDL provider or any K60 four-plane
# layout handling here: those are Groups 2 and 3 and will be tested separately.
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
    -Dzstd=disabled \
    -Dspirv-tools=disabled \
    -Dbuild-tests=false \
    -Dvulkan-drivers=freedreno \
    -Dvulkan-beta=true \
    -Dfreedreno-kmds=kgsl \
    -Degl=disabled \
    -Dandroid-libbacktrace=disabled
if grep -q 'u_gralloc_imapper4_api.cpp' "$MESA/build/build.ninja"; then die "Group 1-only build unexpectedly compiled the Mapper4 AIDL provider"; fi
echo "GROUP1_MAPPER4_EXCLUSIONS=PASS"
# Build only the deliverable Vulkan HAL target; Meson test() executables such
# as fd5_layout otherwise enter the default build and are not part of the driver.
ninja -C "$MESA/build" -j2 src/freedreno/vulkan/libvulkan_freedreno.so
ninja -C "$MESA/build" -j2 install

# 6. Validate the actual ELF, not merely a successful Meson exit code.
LIB="$(find "$WORK/install" -type f -name 'libvulkan_freedreno.so' -print -quit)"
[[ -n "$LIB" && -s "$LIB" ]] || die "libvulkan_freedreno.so was not installed"
READELF="$NDK_BIN/llvm-readelf"

# Audit the exact original Vulkan HAL uploaded by the user to main. The
# source-level Group 1 changes are rebuilt against the pinned Mesa 27.0 tree;
# this original binary is retained as the tested reference baseline.
BASELINE_SO="$ROOT/vulkan.adreno.so"
[[ -s "$BASELINE_SO" ]] || die "User-uploaded original vulkan.adreno.so is missing from this branch"
"$READELF" -h "$BASELINE_SO" | grep -q 'AArch64' || die "Uploaded baseline is not ELF AArch64"
"$NDK_BIN/llvm-nm" -D --defined-only "$BASELINE_SO" | awk '{print $NF}' | grep -Fxq 'HMI' || die "Uploaded baseline does not export Android Vulkan HAL symbol HMI"
BASELINE_SO_SHA256="$(sha256sum "$BASELINE_SO" | awk '{print $1}')"
echo "USER_BASELINE_SO_SHA256=$BASELINE_SO_SHA256"
echo "USER_BASELINE_SO_SIZE=$(stat -c %s "$BASELINE_SO")"
echo "USER_BASELINE_SONAME_BEGIN"
"$READELF" -d "$BASELINE_SO" | grep -E 'SONAME|NEEDED' || true
echo "USER_BASELINE_BUILD_ID_BEGIN"
"$READELF" -n "$BASELINE_SO" | grep -F 'Build ID' || true
echo "USER_BASELINE_MESA_STRINGS_BEGIN"
"$NDK_BIN/llvm-strings" "$BASELINE_SO" | grep -Ei -m 8 'Mesa 27|Mesa version|Turnip|freedreno' || true
echo "USER_BASELINE_AUDIT=PASS"

"$READELF" -h "$LIB" | grep -q 'AArch64' || die "Output is not ELF AArch64"
# Android platform builds are Vulkan HAL modules, not desktop Vulkan ICDs.
# Android's loader resolves HAL_MODULE_INFO_SYM_AS_STR ("HMI") via dlsym().
"$NDK_BIN/llvm-nm" -D --defined-only "$LIB" | awk '{print $NF}' | grep -Fxq 'HMI' || die "Android Vulkan HAL symbol HMI missing"
"$READELF" -d "$LIB" | grep -q 'SONAME' || die "ELF SONAME missing"
if "$READELF" -d "$LIB" | grep -Fq 'Shared library: [libc++_shared.so]'; then
    die "HAL still depends on libc++_shared.so; refusing to emit an app-private C++ runtime dependency"
fi
echo "ANDROID_CXX_RUNTIME=PASS (libc++ statically linked; no libc++_shared.so dependency)"
echo "ANDROID_HAL_SYMBOLS=PASS (HMI present; ICD vk_icdGetInstanceProcAddr intentionally not required)"

cp "$LIB" "$OUT/vulkan.adreno.so"
cp "$LIB" "$OUT/libvulkan_freedreno.so"

# Android's Vulkan HAL loader expects the module's DT_SONAME to match the
# hardware module filename (vulkan.<ro.hardware.vulkan>.so). The Mesa build
# target is named libvulkan_freedreno.so, so patch only the installed HAL copy.
patchelf --set-soname vulkan.adreno.so "$OUT/vulkan.adreno.so"
"$READELF" -d "$OUT/vulkan.adreno.so" | grep -Fq 'Library soname: [vulkan.adreno.so]' || die "Android HAL SONAME mismatch"
echo "ANDROID_HAL_SONAME=PASS (vulkan.adreno.so)"
cat > "$OUT/build-info.txt" <<INFO
Device target: Redmi K60 / mondrian / SM8475 / Adreno 730
Android target API: $ANDROID_API
ABI: arm64-v8a (AArch64)
Kernel backend: KGSL
Gralloc target: pinned Mesa 27.0 Android-stub baseline; no custom Mapper4 AIDL v4 compatibility or VNDK provider injection.
Mesa commit: $ACTUAL
Turnip P010 source: Mesa MR !45721 ($P010_MR_PATCH)
NDK: $NDK_VERSION
Reference baseline: user-uploaded $BASELINE_SO_SHA256 (AArch64 Android Vulkan HAL; see CI audit).
C++ runtime: static libc++ via NDK; no libc++_shared.so dependency.
Patch scope: Group 1 only — Qualcomm HAL 0x11f/0x124 P010 format recognition and Mesa MR !45721. Groups 2 and 3 are intentionally absent.
Excluded: Android 15 Mapper4 AIDL v4 compatibility; HAL 0x124 four-plane FD0 remapping; four-plane layout validation and scratch-array expansion; FDL Y/UV metadata-offset remapping.
Package note: Android Vulkan HAL driver payload for vulkan.adreno.so; standalone payload only, not a replacement for the user's complete KernelSU module.
INFO
(
  cd "$OUT"
  zip -9 -q "K60_Turnip_Group1_P010_Mesa27.0_8e3d04e.zip" vulkan.adreno.so build-info.txt
)
echo "BUILD_RESULT=PASS"
echo "DRIVER_SHA256=$(sha256sum "$OUT/vulkan.adreno.so" | awk '{print $1}')"
