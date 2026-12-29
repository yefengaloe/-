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
VNDK_TAG="android-15.0.0_r27"
VNDK_ARCHIVE_URL="https://android.googlesource.com/platform/prebuilts/vndk/v34/+archive/refs/tags/$VNDK_TAG/arm64.tar.gz"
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

# 3.4. Keep Mesa 27's Mapper4 source compatible with Android 15 AIDL v4.
# ChromaSiting values 4/5 were added to the later AIDL v5 API; Android 15
# VNDK v34 exposes AIDL v4 headers, so spell those stable numeric values
# explicitly rather than referring to enumerators absent from the v34 header.
python3 - "$MESA/src/util/u_gralloc/u_gralloc_imapper4_api.cpp" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
replacements = {
    "case ChromaSiting::COSITED_VERTICAL:": "case static_cast<ChromaSiting>(4):",
    "case ChromaSiting::COSITED_BOTH:": "case static_cast<ChromaSiting>(5):",
}
for old, new in replacements.items():
    if s.count(old) != 1:
        raise SystemExit(f"Expected one Android 16-only enum reference: {old}; found {s.count(old)}")
    s = s.replace(old, new, 1)
p.write_text(s, encoding="utf-8")
print("MAPPER4_CHROMA_SITING_AIDL_V4_COMPAT=PASS")
PY
grep -q 'static_cast<ChromaSiting>(4)' "$MESA/src/util/u_gralloc/u_gralloc_imapper4_api.cpp" || die "AIDL v4 ChromaSiting compatibility patch missing"
grep -q 'static_cast<ChromaSiting>(5)' "$MESA/src/util/u_gralloc/u_gralloc_imapper4_api.cpp" || die "AIDL v4 ChromaSiting compatibility patch missing"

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

# Vulkan common AHB format resolver: HAL 0x124 is explicitly P010_UBWC.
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
      /* HAL 0x124 is P010_UBWC (16-bit samples, DX layout). Qualcomm
       * encodes it as NV12 + QCOM_COMPRESSED|QCOM_DX in Mapper4 metadata.
       * QCOM_TIGHT is TP10's distinct 3x10-bit packing, not P010.
       */
      if ((info.modifier & DRM_FORMAT_MOD_QCOM_TIGHT) != DRM_FORMAT_MOD_QCOM_TIGHT &&
          (desc.format == 0x124 ||
           (info.modifier & DRM_FORMAT_MOD_QCOM_DX) == DRM_FORMAT_MOD_QCOM_DX)) {
         external_format = VK_FORMAT_G10X6_B10X6R10X6_2PLANE_420_UNORM_3PACK16;
         if (desc.format == 0x124)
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

# Turnip: preserve only the known compressed variants (plain UBWC and P010 DX).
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
guard = " && !compression_disabled" if has_compression_disabled else ""
replacement = """const uint64_t candidate_modifier = mod_info->pDrmFormatModifiers[i];
            if ((candidate_modifier == DRM_FORMAT_MOD_QCOM_COMPRESSED ||
                 candidate_modifier == (DRM_FORMAT_MOD_QCOM_COMPRESSED | DRM_FORMAT_MOD_QCOM_DX))""" + guard + """)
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
             modifier != (DRM_FORMAT_MOD_QCOM_COMPRESSED | DRM_FORMAT_MOD_QCOM_DX))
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

# Force UBWC for either supported compressed layout, including P010 DX.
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
    '          modifier == (DRM_FORMAT_MOD_QCOM_COMPRESSED | DRM_FORMAT_MOD_QCOM_DX)) {\\n'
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
print("TURNIP_UBWC_DX_MODIFIER=PASS")
print("TP10_TIGHT_REJECTED=PASS")
PY

grep -q 'QCOM P010_UBWC HAL 0x124 mapped to Vulkan P010' "$MESA/src/vulkan/runtime/vk_android.c" || die "QCOM P010 AHB mapping missing"
grep -q 'DRM_FORMAT_MOD_QCOM_COMPRESSED | DRM_FORMAT_MOD_QCOM_DX' "$MESA/src/freedreno/vulkan/tu_image.cc" || die "Turnip QCOM UBWC|DX support missing"
grep -q 'TP10/TIGHT external format is not supported' "$MESA/src/vulkan/runtime/vk_android.c" || die "TP10/TIGHT safety check missing"

grep -q 'drm_fourcc == DRM_FORMAT_P010' "$MESA/src/util/u_gralloc/u_gralloc_internal.c" || die "QCOM P010 gralloc mapping missing"
git -C "$MESA" diff --check
echo "PATCH_VALIDATION=PASS"
git -C "$MESA" diff --stat
git -C "$MESA" diff --name-only

# 3.55. Preserve the Qualcomm-native Gralloc path as the preferred provider.
# Mesa normally probes Mapper4 before QCOM when USE_IMAPPER4_METADATA_API is
# enabled. On this Qualcomm target that changes buffer metadata handling for
# every imported AHardwareBuffer, not only P010. Keep QCOM first; Mapper4 is
# only selected when the Qualcomm-native provider cannot be created.
python3 - "$MESA/src/util/u_gralloc/u_gralloc.c" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
old = """   /* Prefer the CrOS API as it is significantly faster than IMapper4 */
   {.type = U_GRALLOC_TYPE_CROS, .create = u_gralloc_cros_api_create},
#ifdef USE_IMAPPER4_METADATA_API
   {.type = U_GRALLOC_TYPE_GRALLOC4, .create = u_gralloc_imapper_api_create},
#endif /* USE_IMAPPER4_METADATA_API */
   {.type = U_GRALLOC_TYPE_LIBDRM, .create = u_gralloc_libdrm_create},
   {.type = U_GRALLOC_TYPE_QCOM, .create = u_gralloc_qcom_create},
   {.type = U_GRALLOC_TYPE_FALLBACK, .create = u_gralloc_fallback_create},
"""
new = """   /* Keep the vendor-native Qualcomm metadata path ahead of generic Mapper4.
    * Mapper4 may still serve as a provider fallback when QCOM is unavailable.
    */
   {.type = U_GRALLOC_TYPE_CROS, .create = u_gralloc_cros_api_create},
   {.type = U_GRALLOC_TYPE_QCOM, .create = u_gralloc_qcom_create},
#ifdef USE_IMAPPER4_METADATA_API
   {.type = U_GRALLOC_TYPE_GRALLOC4, .create = u_gralloc_imapper_api_create},
#endif /* USE_IMAPPER4_METADATA_API */
   {.type = U_GRALLOC_TYPE_LIBDRM, .create = u_gralloc_libdrm_create},
   {.type = U_GRALLOC_TYPE_FALLBACK, .create = u_gralloc_fallback_create},
"""
if s.count(old) != 1:
    raise SystemExit(f"Expected one u_gralloc provider-priority block, found {s.count(old)}")
s = s.replace(old, new, 1)
p.write_text(s, encoding="utf-8")
if s.index("U_GRALLOC_TYPE_QCOM") > s.index("U_GRALLOC_TYPE_GRALLOC4"):
    raise SystemExit("QCOM provider is not ahead of Mapper4")
print("QCOM_GRALLOC_PRIORITY=PASS")
PY

# 3.56. Hybrid dispatch: QCOM-native metadata for ordinary buffers,
# Mapper4 metadata only for Qualcomm P010/P010_UBWC AHardwareBuffers.
# This avoids making generic Mapper4 the global provider on a Qualcomm device.
python3 - "$MESA/src/util/u_gralloc/u_gralloc_qcom.c" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8")

old_struct = """   struct u_gralloc *fallback_gralloc;
};"""
new_struct = """   struct u_gralloc *fallback_gralloc;
#ifdef USE_IMAPPER4_METADATA_API
   struct u_gralloc *mapper4_gralloc;
#endif
};"""
if s.count(old_struct) != 1:
    raise SystemExit(f"QCOM struct anchor mismatch: {s.count(old_struct)}")
s = s.replace(old_struct, new_struct, 1)

macro_anchor = "#define GRALLOC_MODULE_PERFORM_GET_UBWC_FLAG 9"
helper = """
#define GRALLOC_MODULE_PERFORM_GET_UBWC_FLAG 9

static bool
is_qcom_p010_hal_format(int hal_format)
{
   return hal_format == 0x11f || hal_format == 0x124;
}
"""
if s.count(macro_anchor) != 1:
    raise SystemExit("QCOM perform macro anchor mismatch")
s = s.replace(macro_anchor, helper.rstrip(), 1)

get_anchor = """   struct qcom_gralloc *gr = (struct qcom_gralloc *)gralloc;

   int drm_fourcc = 0;"""
get_replacement = """   struct qcom_gralloc *gr = (struct qcom_gralloc *)gralloc;

#ifdef USE_IMAPPER4_METADATA_API
   /* Use Mapper4 only for the QCOM P010 formats whose plane/modifier
    * metadata is not exposed reliably by the legacy perform() interface.
    */
   if (is_qcom_p010_hal_format(hnd->hal_format) && gr->mapper4_gralloc)
      return gr->mapper4_gralloc->ops.get_buffer_basic_info(
         gr->mapper4_gralloc, hnd, out);
#endif

   int drm_fourcc = 0;"""
if s.count(get_anchor) != 1:
    raise SystemExit(f"QCOM get_buffer_info anchor mismatch: {s.count(get_anchor)}")
s = s.replace(get_anchor, get_replacement, 1)

color_anchor = """static int
destroy(struct u_gralloc *gralloc)"""
color_callback = """static int
get_buffer_color_info(struct u_gralloc *gralloc,
                      struct u_gralloc_buffer_handle *hnd,
                      struct u_gralloc_buffer_color_info *out)
{
   struct qcom_gralloc *gr = (struct qcom_gralloc *)gralloc;

#ifdef USE_IMAPPER4_METADATA_API
   if (is_qcom_p010_hal_format(hnd->hal_format) &&
       gr->mapper4_gralloc &&
       gr->mapper4_gralloc->ops.get_buffer_color_info)
      return gr->mapper4_gralloc->ops.get_buffer_color_info(
         gr->mapper4_gralloc, hnd, out);
#endif

   *out = (struct u_gralloc_buffer_color_info){
      .yuv_color_space = __DRI_YUV_COLOR_SPACE_ITU_REC601,
      .sample_range = __DRI_YUV_NARROW_RANGE,
      .horizontal_siting = __DRI_YUV_CHROMA_SITING_0_5,
      .vertical_siting = __DRI_YUV_CHROMA_SITING_0_5,
   };

   return 0;
}

static int
destroy(struct u_gralloc *gralloc)"""
if s.count(color_anchor) != 1:
    raise SystemExit(f"QCOM destroy anchor mismatch: {s.count(color_anchor)}")
s = s.replace(color_anchor, color_callback, 1)

old_destroy = """   if (gr->fallback_gralloc)
      gr->fallback_gralloc->ops.destroy(gr->fallback_gralloc);

   FREE(gr);"""
new_destroy = """   if (gr->fallback_gralloc)
      gr->fallback_gralloc->ops.destroy(gr->fallback_gralloc);
#ifdef USE_IMAPPER4_METADATA_API
   if (gr->mapper4_gralloc)
      gr->mapper4_gralloc->ops.destroy(gr->mapper4_gralloc);
#endif

   FREE(gr);"""
if s.count(old_destroy) != 1:
    raise SystemExit(f"QCOM destroy cleanup anchor mismatch: {s.count(old_destroy)}")
s = s.replace(old_destroy, new_destroy, 1)

old_create = """   gr->fallback_gralloc = u_gralloc_fallback_create();

   return &gr->base;"""
new_create = """   gr->fallback_gralloc = u_gralloc_fallback_create();
#ifdef USE_IMAPPER4_METADATA_API
   gr->mapper4_gralloc = u_gralloc_imapper_api_create();
   if (gr->mapper4_gralloc)
      mesa_logi("Mapper4 metadata reserved for Qualcomm P010 AHardwareBuffers");
   else
      mesa_logw("Mapper4 P010 metadata provider unavailable; QCOM Gralloc remains active");
#endif

   return &gr->base;"""
if s.count(old_create) != 1:
    raise SystemExit(f"QCOM create anchor mismatch: {s.count(old_create)}")
s = s.replace(old_create, new_create, 1)

ops_anchor = """   gr->base.ops.get_buffer_basic_info = get_buffer_info;
   gr->base.ops.destroy = destroy;"""
ops_replacement = """   gr->base.ops.get_buffer_basic_info = get_buffer_info;
   gr->base.ops.get_buffer_color_info = get_buffer_color_info;
   gr->base.ops.destroy = destroy;"""
if s.count(ops_anchor) != 1:
    raise SystemExit(f"QCOM ops anchor mismatch: {s.count(ops_anchor)}")
s = s.replace(ops_anchor, ops_replacement, 1)

checks = [
    "struct u_gralloc *mapper4_gralloc;",
    "is_qcom_p010_hal_format(hnd->hal_format) && gr->mapper4_gralloc",
    "gr->mapper4_gralloc = u_gralloc_imapper_api_create();",
    "gr->base.ops.get_buffer_color_info = get_buffer_color_info;",
]
for token in checks:
    if token not in s:
        raise SystemExit("Hybrid QCOM/Mapper4 validation failed: " + token)

p.write_text(s, encoding="utf-8")
print("QCOM_P010_MAPPER4_SPLIT=PASS")
PY

# 3.57. Normalize Qualcomm HAL 0x124's four inline UBWC sections to two
# logical Vulkan planes backed by the image DMA-BUF (native-handle FD 0).
# FD 1 is Gralloc's sideband MetaData_t allocation; it is NOT an image plane.
python3 - "$MESA/src/util/u_gralloc/u_gralloc_imapper4_api.cpp" \
          "$MESA/src/vulkan/runtime/vk_android.c" \
          "$MESA/src/freedreno/vulkan/tu_image.cc" \
          "$MESA/src/freedreno/fdl/freedreno_layout.h" \
          "$MESA/src/freedreno/fdl/fd6_layout.c" <<'PY'
import pathlib
import re
import sys

mapper4, vk_android, tu_image, fdl_header, fdl_source = map(pathlib.Path, sys.argv[1:])

# The upstream Qualcomm FDL helper is required. Refuse to silently build a
# driver whose plane layouts would overlap or whose UBWC metadata is misplaced.
for path in (fdl_header, fdl_source):
    if "fdl6_layout_multiplanar_image" not in path.read_text(encoding="utf-8"):
        raise SystemExit(f"Required FDL multiplanar layout helper is missing: {path}")

# Mapper4 currently interprets every zero offset after plane 0 as a new
# DMA-BUF. QCOM's HAL 0x124 PlaneLayouts are instead Y, UV, Y-meta, UV-meta
# sections inside FD 0; the zero offset belongs to the inline Y-meta section.
s = mapper4.read_text(encoding="utf-8")
include_anchor = '#include <system/window.h>\n'
if s.count(include_anchor) != 1:
    raise SystemExit(f"Mapper4 include anchor mismatch: {s.count(include_anchor)}")
if '#include "drm-uapi/drm_fourcc.h"' not in s:
    s = s.replace(include_anchor, include_anchor + '\n#include "drm-uapi/drm_fourcc.h"\n', 1)
if "DRM_FORMAT_MOD_QCOM_DX" not in s:
    macro_anchor = '#include "drm-uapi/drm_fourcc.h"\n'
    macro = (
        '#ifndef DRM_FORMAT_MOD_QCOM_DX\n'
        '#define DRM_FORMAT_MOD_QCOM_DX fourcc_mod_code(QCOM, 0x2)\n'
        '#endif\n'
    )
    if s.count(macro_anchor) != 1:
        raise SystemExit("Mapper4 QCOM modifier macro anchor mismatch")
    s = s.replace(macro_anchor, macro_anchor + macro, 1)

mapper_anchor = """   std::vector<PlaneLayout> &layouts = *layouts_opt;

   out->num_planes = layouts.size();

   int fd_index = 0;
"""
mapper_special = """   std::vector<PlaneLayout> &layouts = *layouts_opt;

   /* Qualcomm HAL 0x124 (P010_UBWC) exposes four PlaneLayouts in the
    * order Y data, UV data, Y metadata, UV metadata. All four sections are
    * inline in the image dma-buf (native-handle FD 0). FD 1 is the separate
    * Gralloc MetaData_t sideband allocation, not UBWC image storage.
    *
    * Normalize this one known layout to two logical Vulkan planes and let
    * Turnip's FDL helper recreate the matching inline UBWC section offsets.
    */
   if (hnd->hal_format == 0x124 &&
       drm_fourcc == DRM_FORMAT_NV12 &&
       drm_modifier == (DRM_FORMAT_MOD_QCOM_COMPRESSED | DRM_FORMAT_MOD_QCOM_DX)) {
      if (layouts.size() != 4 ||
          hnd->handle->numFds != 2 ||
          hnd->handle->data[0] < 0 ||
          layouts[0].offsetInBytes == 0 ||
          layouts[1].offsetInBytes == 0 ||
          layouts[2].offsetInBytes != 0 ||
          layouts[3].offsetInBytes == 0 ||
          layouts[0].strideInBytes == 0 ||
          layouts[1].strideInBytes == 0)
         return -EINVAL;

      out->num_planes = 2;
      out->fds[0] = hnd->handle->data[0];
      out->fds[1] = hnd->handle->data[0];
      out->offsets[0] = 0;
      out->offsets[1] = 0;
      out->strides[0] = layouts[0].strideInBytes;
      out->strides[1] = layouts[1].strideInBytes;
      return 0;
   }

   out->num_planes = layouts.size();

   int fd_index = 0;
"""
if s.count(mapper_anchor) != 1:
    raise SystemExit(f"Mapper4 plane-layout anchor mismatch: {s.count(mapper_anchor)}")
s = s.replace(mapper_anchor, mapper_special, 1)
mapper4.write_text(s, encoding="utf-8")

# The common Android Vulkan helper rejects zero offsets as disjoint planes.
# Allow zero offsets only for this exact QCOM P010/UBWC two-plane, same-FD
# normalized layout. Other formats and truly disjoint planes remain rejected.
s = vk_android.read_text(encoding="utf-8")
disjoint_pattern = re.compile(
    r'(?m)^(?P<indent>[ \t]*)bool\s+is_disjoint\s*=\s*false;[ \t]*\r?\n'
    r'[ \t]*for\s*\(size_t\s+i\s*=\s*1;\s*i\s*<\s*info\.num_planes;\s*i\+\+\)\s*\{[ \t]*\r?\n'
    r'[ \t]*if\s*\(info\.offsets\[i\]\s*==\s*0\)\s*\{[ \t]*\r?\n'
    r'[ \t]*is_disjoint\s*=\s*true;[ \t]*\r?\n'
    r'[ \t]*break;[ \t]*\r?\n'
    r'[ \t]*\}[ \t]*\r?\n'
    r'[ \t]*\}'
)
matches = list(disjoint_pattern.finditer(s))
if len(matches) != 1:
    raise SystemExit(f"vk_android disjoint loop match count: {len(matches)}")
indent = matches[0].group("indent")
new_disjoint = (
    f"{indent}const bool is_qcom_p010_single_bo =\n"
    f"{indent}   info.drm_fourcc == DRM_FORMAT_NV12 &&\n"
    f"{indent}   info.modifier == (DRM_FORMAT_MOD_QCOM_COMPRESSED | DRM_FORMAT_MOD_QCOM_DX) &&\n"
    f"{indent}   info.num_planes == 2 &&\n"
    f"{indent}   info.offsets[0] == 0 && info.offsets[1] == 0 &&\n"
    f"{indent}   info.fds[0] >= 0 && info.fds[1] == info.fds[0];\n\n"
    f"{indent}bool is_disjoint = false;\n"
    f"{indent}for (size_t i = 1; i < info.num_planes; i++) {{\n"
    f"{indent}   if (info.offsets[i] == 0 && !is_qcom_p010_single_bo) {{\n"
    f"{indent}      is_disjoint = true;\n"
    f"{indent}      break;\n"
    f"{indent}   }}\n"
    f"{indent}}}"
)
m = matches[0]
s = s[:m.start()] + new_disjoint + s[m.end():]
vk_android.write_text(s, encoding="utf-8")

# Both logical Vulkan planes arrive with offset 0. Build Y and UV FDL
# layouts independently from their true pixel pitches, then stitch UV after
# Y's UBWC metadata + pixel allocation using Mesa's shared FDL helper.
s = tu_image.read_text(encoding="utf-8")
layout_pattern = re.compile(
    r'(?m)^(?P<loop_indent>[ \t]*)image->total_size\s*=\s*MAX2\(image->total_size,\s*layout->size\);[ \t]*\r?\n'
    r'(?P<function_indent>[ \t]*)\}[ \t]*\r?\n[ \t]*\r?\n'
    r'(?P=function_indent)image->max_tile_w_constraint_fdm\s*=\s*~0;'
)
matches = list(layout_pattern.finditer(s))
if len(matches) != 1:
    raise SystemExit(f"tu_image layout-stitch anchor match count: {len(matches)}")
loop_indent = matches[0].group("loop_indent")
indent = matches[0].group("function_indent")
layout_replacement = (
    f"{loop_indent}image->total_size = MAX2(image->total_size, layout->size);\n"
    f"{indent}}}\n\n"
    f"{indent}if (plane_layouts &&\n"
    f"{indent}    modifier == (DRM_FORMAT_MOD_QCOM_COMPRESSED | DRM_FORMAT_MOD_QCOM_DX) &&\n"
    f"{indent}    image->vk.format ==\n"
    f"{indent}       VK_FORMAT_G10X6_B10X6R10X6_2PLANE_420_UNORM_3PACK16) {{\n"
    f"{indent}   /* External QCOM P010_UBWC is a single-BO NV12-family layout. Both\n"
    f"{indent}    * explicit Vulkan plane offsets are zero by design; lay out UV after\n"
    f"{indent}    * Y metadata + Y pixels so FDL's UBWC descriptors address the right\n"
    f"{indent}    * in-buffer metadata sections.\n"
    f"{indent}    */\n"
    f"{indent}   if (tu6_plane_count(image->vk.format) != 2 ||\n"
    f"{indent}       image->vk.mip_levels != 1 ||\n"
    f"{indent}       image->vk.array_layers != 1 ||\n"
    f"{indent}       image->vk.extent.depth != 1 ||\n"
    f"{indent}       !image->layout[0].ubwc || !image->layout[1].ubwc)\n"
    f"{indent}      return vk_error(device, VK_ERROR_INVALID_DRM_FORMAT_MODIFIER_PLANE_LAYOUT_EXT);\n\n"
    f"{indent}   image->total_size =\n"
    f"{indent}      fdl6_layout_multiplanar_image(&image->layout[0],\n"
    f"{indent}                                    &image->layout[1],\n"
    f"{indent}                                    image->vk.mip_levels);\n"
    f"{indent}}}\n\n"
    f"{indent}image->max_tile_w_constraint_fdm = ~0;"
)
m = matches[0]
s = s[:m.start()] + layout_replacement + s[m.end():]
tu_image.write_text(s, encoding="utf-8")

print("QCOM_P010_MAPPER4_INLINE_UBWC_NORMALIZATION=PASS")
print("QCOM_P010_SINGLE_FD_DISJOINT_EXCEPTION=PASS")
print("QCOM_P010_FDL_MULTIPLANAR_STITCH=PASS")
PY

grep -q 'QCOM_P010_MAPPER4_INLINE_UBWC_NORMALIZATION' "$MESA/src/util/u_gralloc/u_gralloc_imapper4_api.cpp" || die "QCOM P010 Mapper4 normalization missing"
grep -q 'is_qcom_p010_single_bo' "$MESA/src/vulkan/runtime/vk_android.c" || die "QCOM P010 single-BO layout exception missing"
grep -Fq 'fdl6_layout_multiplanar_image(&image->layout[0]' "$MESA/src/freedreno/vulkan/tu_image.cc" || die "QCOM P010 FDL stitching missing"
grep -q 'fdl6_layout_multiplanar_image' "$MESA/src/freedreno/fdl/freedreno_layout.h" || die "FDL multiplanar helper declaration missing"
grep -q 'fdl6_layout_multiplanar_image' "$MESA/src/freedreno/fdl/fd6_layout.c" || die "FDL multiplanar helper implementation missing"
echo "QCOM_P010_INLINE_UBWC_LAYOUT_PATCH=PASS"
git -C "$MESA" diff --check

# 3.5. Prepare Android 15 VNDK headers/libraries for real IMapper4.
# Keep android-stub=true for the legacy Android helpers, but explicitly expose
# the Mapper4 dependency so Mesa can compile u_gralloc_imapper4_api.cpp.
VNDK_ROOT="$WORK/android-vndk-v34-arm64"
VNDK_ARCHIVE="$WORK/android-vndk-v34-arm64.tar.gz"
if [[ ! -d "$VNDK_ROOT/include" ]]; then
    curl -fL --retry 3 --retry-delay 2 "$VNDK_ARCHIVE_URL" -o "$VNDK_ARCHIVE"
    mkdir -p "$VNDK_ROOT"
    tar -xzf "$VNDK_ARCHIVE" -C "$VNDK_ROOT"
    rm -f "$VNDK_ARCHIVE"
fi

VNDK_SHARED="$VNDK_ROOT/arch-arm64-armv8-a/shared"
[[ -d "$VNDK_ROOT/include" && -d "$VNDK_SHARED" ]] || die "Android 15 VNDK v34 ARM64 layout is incomplete"
MAPPER_LIBDIR="$WORK/mapper4-libdir"
MAPPER_PCDIR="$WORK/mapper4-pkgconfig"
mkdir -p "$MAPPER_LIBDIR" "$MAPPER_PCDIR"
while IFS= read -r -d '' so; do
    ln -sf "$so" "$MAPPER_LIBDIR/$(basename "$so")"
done < <(find "$VNDK_SHARED" -type f -name '*.so' -print0)

for lib in android.hardware.graphics.mapper@4.0.so libgralloctypes.so libhidlbase.so libc++.so; do
    [[ -s "$MAPPER_LIBDIR/$lib" ]] || die "VNDK library missing: $lib"
done

# Include exports from the Mapper4 and libgralloctypes VNDK modules.
VNDK_INCLUDE_DIRS=(
    "include/system/libhidl/base/include"
    "include/system/libhidl/transport/include"
    "include/system/libfmq/base"
    "include/system/libhwbinder/include"
    "include/system/libbase/include"
    "include/external/fmtlib/include"
    "include/system/core/libutils/include"
    "include/system/core/libcutils/include_outside_system"
    "include/system/logging/liblog/include_vndk"
    "include/system/core/libprocessgroup/include"
    "include/system/core/libsystem/include"
    "include/system/core/libcutils/include"
    "include/hardware/libhardware/include"
    "include/frameworks/native/libs/gralloc/types/include"
    "include/frameworks/native/libs/binder/ndk/include_cpp"
    "include/frameworks/native/libs/binder/ndk/include_ndk"
    "include/frameworks/native/libs/binder/ndk/include_platform"
    "include/frameworks/native/libs/nativewindow/include"
    "include/frameworks/native/libs/nativebase/include"
    "include/frameworks/native/libs/ui/include"
    "include/frameworks/native/libs/ui/include_vndk"
    "include/frameworks/native/libs/ui/include_types"
    "include/frameworks/native/libs/arect/include"
    "include/generated-headers/system/libhidl/transport/manager/1.0/android.hidl.manager@1.0_genc++_headers/gen"
    "include/generated-headers/system/libhidl/transport/manager/1.1/android.hidl.manager@1.1_genc++_headers/gen"
    "include/generated-headers/system/libhidl/transport/manager/1.2/android.hidl.manager@1.2_genc++_headers/gen"
    "include/generated-headers/system/libhidl/transport/base/1.0/android.hidl.base@1.0_genc++_headers/gen"
    "include/generated-headers/hardware/interfaces/graphics/common/1.0/android.hardware.graphics.common@1.0_genc++_headers/gen"
    "include/generated-headers/hardware/interfaces/graphics/common/1.1/android.hardware.graphics.common@1.1_genc++_headers/gen"
    "include/generated-headers/hardware/interfaces/graphics/common/1.2/android.hardware.graphics.common@1.2_genc++_headers/gen"
    "include/generated-headers/hardware/interfaces/graphics/mapper/4.0/android.hardware.graphics.mapper@4.0_genc++_headers/gen"
    "include/generated-headers/hardware/interfaces/common/aidl/android.hardware.common-V2-ndk-source/gen/include"
    "include/generated-headers/hardware/interfaces/graphics/common/aidl/android.hardware.graphics.common-V4-ndk-source/gen/include"
)
MAPPER_CFLAGS=""
for rel in "${VNDK_INCLUDE_DIRS[@]}"; do
    [[ -d "$VNDK_ROOT/$rel" ]] && MAPPER_CFLAGS+=" -I$VNDK_ROOT/$rel"
done
for header in \
    "$VNDK_ROOT/include/generated-headers/hardware/interfaces/graphics/mapper/4.0/android.hardware.graphics.mapper@4.0_genc++_headers/gen/android/hardware/graphics/mapper/4.0/IMapper.h" \
    "$VNDK_ROOT/include/frameworks/native/libs/gralloc/types/include/gralloctypes/Gralloc4.h" \
    "$VNDK_ROOT/include/generated-headers/hardware/interfaces/graphics/common/aidl/android.hardware.graphics.common-V4-ndk-source/gen/include/aidl/android/hardware/graphics/common/BufferUsage.h"; do
    [[ -s "$header" ]] || die "Required Android 15 Mapper4 header missing: $header"
done

MAPPER_LIBS="-L$MAPPER_LIBDIR -Wl,-rpath-link,$MAPPER_LIBDIR"
# HIDL interface modules do not use the usual lib<name>.so filename.
MAPPER_LIBS+=" $MAPPER_LIBDIR/android.hardware.graphics.mapper@4.0.so"
for lib in gralloctypes hidlbase hwbinder utils base cutils log binder_ndk c++; do
    [[ -s "$MAPPER_LIBDIR/lib$lib.so" ]] && MAPPER_LIBS+=" -l$lib"
done
for lib in android.hardware.graphics.common@1.2 android.hidl.base@1.0; do
    [[ -s "$MAPPER_LIBDIR/$lib.so" ]] && MAPPER_LIBS+=" $MAPPER_LIBDIR/$lib.so"
done
cat > "$MAPPER_PCDIR/android.hardware.graphics.mapper.pc" <<PC
prefix=$VNDK_ROOT
libdir=$MAPPER_LIBDIR
includedir=$VNDK_ROOT/include
Name: android.hardware.graphics.mapper
Description: Android 15 VNDK Mapper 4.0 and Gralloc metadata interfaces
Version: 4.0
Libs: $MAPPER_LIBS
Cflags: $MAPPER_CFLAGS
PC
export PKG_CONFIG_PATH="$MAPPER_PCDIR${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
echo "VNDK_MAPPER4_HEADERS=PASS"
echo "VNDK_MAPPER4_LIBRARIES=PASS"
echo "PLATFORM_CXX_ABI=std::__1 via patched NDK libc++ headers + VNDK libc++.so"
echo "PLATFORM_VERBOSE_ABORT=libc++ header fallback (no unavailable platform symbol)"
pkg-config --modversion android.hardware.graphics.mapper | grep -Fxq '4.0' || die "Mapper4 pkg-config dependency is not visible"

# Patch Mesa's Android stub branch to probe the real Mapper4 pkg-config package.
python3 - "$MESA/meson.build" <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
dep_block = re.compile(
    r"(?m)^[ \t]*if get_option\('platform-sdk-version'\) >= 30\n"
    r"[ \t]*dep_android_mapper4 = dependency\('android\.hardware\.graphics\.mapper', version : '>= 4\.0', required : false\)\n"
    r"[ \t]*endif\n"
)
matches = list(dep_block.finditer(s))
if len(matches) != 1:
    raise SystemExit(f"Expected exactly one Mapper4 dependency block, found {len(matches)}")
s = dep_block.sub("", s, count=1)
anchor = "dep_android_mapper4 = null_dep"
if s.count(anchor) != 1:
    raise SystemExit("Expected exactly one dep_android_mapper4 null initialization")
s = s.replace(
    anchor,
    anchor + """
    if get_option('platform-sdk-version') >= 30
      dep_android_mapper4 = dependency('android.hardware.graphics.mapper', version : '>= 4.0', required : false)
    endif""",
    1,
)
p.write_text(s, encoding="utf-8")
if s.count("dependency('android.hardware.graphics.mapper'") != 1:
    raise SystemExit("Mapper4 dependency relocation validation failed")
print("MESA_MAPPER4_DEPENDENCY=ENABLED_FOR_ANDROID_STUB")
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

# Mesa's Mapper4 provider calls platform C++ APIs in libhidlbase,
# android.hardware.graphics.mapper@4.0 and libgralloctypes. NDK libc++ uses
# std::__ndk1 while Android platform/VNDK uses std::__1. Patch the NDK
# libc++ header config to the platform ABI and link the platform libc++.so;
# do not link the NDK's static/shared STL into a system Vulkan HAL.
LIBCPP_CONFIG="$NDK_SYSROOT/usr/include/c++/v1/__config_site"
[[ -s "$LIBCPP_CONFIG" ]] || die "NDK libc++ config-site header missing"
python3 - "$LIBCPP_CONFIG" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
old = "#define _LIBCPP_ABI_NAMESPACE __ndk1"
new = "#define _LIBCPP_ABI_NAMESPACE __1"
if s.count(old) != 1:
    raise SystemExit(f"NDK libc++ ABI namespace anchor mismatch: {s.count(old)}")
p.write_text(s.replace(old, new, 1), encoding="utf-8")
check = p.read_text(encoding="utf-8")
if "#define _LIBCPP_ABI_NAMESPACE __1" not in check:
    raise SystemExit("Platform libc++ ABI namespace patch validation failed")
print("LIBCPP_PLATFORM_ABI_NAMESPACE=std::__1")
PY

# Android's platform libc++.so does not export the NDK-only verbose-abort
# entry point in this VNDK snapshot. Tell libc++ headers to use their own
# documented __builtin_abort fallback instead of referencing that symbol.
LIBCPP_AVAILABILITY="$NDK_SYSROOT/usr/include/c++/v1/__availability"
[[ -s "$LIBCPP_AVAILABILITY" ]] || die "NDK libc++ availability header missing"
python3 - "$LIBCPP_AVAILABILITY" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
old = "#  define _LIBCPP_AVAILABILITY_HAS_VERBOSE_ABORT 1"
new = "#  define _LIBCPP_AVAILABILITY_HAS_VERBOSE_ABORT 0"
if s.count(old) != 1:
    raise SystemExit(f"Expected one verbose-abort availability definition, found {s.count(old)}")
s = s.replace(old, new, 1)
p.write_text(s, encoding="utf-8")
if new not in p.read_text(encoding="utf-8"):
    raise SystemExit("Verbose-abort fallback configuration validation failed")
print("LIBCPP_VERBOSE_ABORT_FALLBACK=__builtin_abort")
PY
ZLIB_LIB="$(find -L "$NDK_SYSROOT/usr/lib/aarch64-linux-android" -name libz.so -print 2>/dev/null | sort -V | tail -n 1)"
[[ -n "$ZLIB_LIB" && -s "$ZLIB_LIB" ]] || die "NDK ARM64 libz.so missing"
ZLIB_LIB="$(readlink -f "$ZLIB_LIB")"
ZLIB_LIBDIR="$(dirname "$ZLIB_LIB")"
ZLIB_VERSION="$(sed -n 's/^#define ZLIB_VERSION "\(.*\)"/\1/p' "$NDK_SYSROOT/usr/include/zlib.h" | head -n 1)"
[[ -n "$ZLIB_VERSION" ]] || die "Could not parse NDK zlib version"
cat > "$MAPPER_PCDIR/zlib.pc" <<PC
prefix=$NDK_SYSROOT/usr
libdir=$ZLIB_LIBDIR
includedir=$NDK_SYSROOT/usr/include
Name: zlib
Description: Android NDK ARM64 zlib
Version: $ZLIB_VERSION
Libs: -L$ZLIB_LIBDIR -lz
Cflags: -I$NDK_SYSROOT/usr/include
PC
pkg-config --modversion zlib | grep -Fxq "$ZLIB_VERSION" || die "Android zlib pkg-config override failed"
echo "ANDROID_ZLIB_TARGET=$ZLIB_LIB"

cat > "$WORK/android-aarch64.txt" <<CROSS
[binaries]
ar = '$NDK_BIN/llvm-ar'
c = ['$CC']
cpp = ['$CXX', '-fno-exceptions', '-fno-unwind-tables', '-fno-asynchronous-unwind-tables', '-nostdlib++']
c_ld = '$NDK_BIN/ld.lld'
cpp_ld = '$NDK_BIN/ld.lld'
strip = '$NDK_BIN/llvm-strip'
pkg-config = 'pkg-config'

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

# 5. Build Turnip with the Android 15 Mapper4 metadata provider.
# android-stub=true remains enabled for non-Mapper Android dependencies, but
# dep_android_mapper4 is explicitly discovered from the VNDK v34 pkg-config file.
# Mapper5/GraphicBufferMapper remains disabled; this build targets HIDL Mapper4.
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
grep -q 'u_gralloc_imapper4_api.cpp' "$MESA/build/build.ninja" || die "IMapper4 source was not compiled into the build graph"
grep -q 'USE_IMAPPER4_METADATA_API' "$MESA/build/build.ninja" || die "USE_IMAPPER4_METADATA_API was not enabled"
echo "MESA_MAPPER4_BUILD_GRAPH=PASS"
# Build only the deliverable Vulkan HAL target; Meson test() executables such
# as fd5_layout otherwise enter the default build and are not part of the driver.
ninja -C "$MESA/build" -j2 src/freedreno/vulkan/libvulkan_freedreno.so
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
Gralloc target: Android 15 VNDK v34 IMapper4/Gralloc4 metadata provider; platform C++ ABI std::__1; platform libc++.so.
QCOM P010_UBWC AHB layout: HAL 0x124 normalized to 2 logical planes backed by native-handle FD 0; FD 1 remains Gralloc MetaData_t; FDL multiplanar helper stitches inline UBWC metadata/pixels.
Mesa commit: $ACTUAL
Turnip P010 source: Mesa MR !45721 ($P010_MR_PATCH)
NDK: $NDK_VERSION
ELF validation: AArch64 + Android HAL HMI + SONAME passed; IMapper4 build graph enabled
Package note: Android Vulkan HAL driver payload for vulkan.adreno.so; standalone payload only, not a replacement for the user's complete KernelSU module.
INFO
(
  cd "$OUT"
  zip -9 -q "K60_Turnip_P010_Mesa27.0_8e3d04e.zip" vulkan.adreno.so build-info.txt
)
echo "BUILD_RESULT=PASS"
echo "DRIVER_SHA256=$(sha256sum "$OUT/vulkan.adreno.so" | awk '{print $1}')"
