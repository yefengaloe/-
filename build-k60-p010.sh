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

# Audit the exact original .so retained on the main branch. The deliverable is
# rebuilt from the pinned Mesa source, with this binary acting as the verified reference.
BASELINE_SO="$ROOT/vulkan.adreno.so"
EXPECTED_BASELINE_SHA256="cb0b54491729a5d88d54872efe9669f061c10118380a9869659dd0ea650f2a16"
[[ -s "$BASELINE_SO" ]] || die "Original user-uploaded vulkan.adreno.so is missing"
BASELINE_SHA256="$(sha256sum "$BASELINE_SO" | awk '{print $1}')"
[[ "$BASELINE_SHA256" == "$EXPECTED_BASELINE_SHA256" ]] || die "Original baseline SHA-256 mismatch: $BASELINE_SHA256"
echo "ORIGINAL_BASELINE_SHA256=$BASELINE_SHA256"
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

# Item 3 intentionally excluded: do not enable the API-35 ChromaSiting cases.
# Android 15 VNDK v34 provides the AIDL v4 common headers. Keep the original
# Mapper4 path, but let COSITED_VERTICAL/BOTH fall through to Mesa's existing
# default handling instead of forcing the later ChromaSiting values.
python3 - "$MESA/src/util/u_gralloc/u_gralloc_imapper4_api.cpp" <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
pattern = re.compile(r"#if ANDROID_API_LEVEL >= 35(?=\s*case ChromaSiting::COSITED_VERTICAL:)")
if len(pattern.findall(s)) != 1:
    raise SystemExit("Expected exactly one API-35 ChromaSiting guard")
s = pattern.sub("#if ANDROID_API_LEVEL >= 36", s, count=1)
if re.search(r"#if ANDROID_API_LEVEL >= 36\s*case ChromaSiting::COSITED_VERTICAL:", s) is None:
    raise SystemExit("Item 3 exclusion guard validation failed")
p.write_text(s, encoding="utf-8")
print("ITEM3_CHROMA_SITING_RUNTIME_SUPPORT=EXCLUDED")
PY

# Item 3 excluded; isolate the real Mapper4 service to QCOM HAL 0x124 only.
# The upstream AUTO provider order prefers IMapper4 globally. That changes
# metadata decoding for every RGB/YUV buffer when the service is present.
# Keep the known-good Qualcomm perform() path for all non-0x124 allocations,
# while querying IMapper4 only for the K60 P010_UBWC allocation that requires
# four-plane QTI metadata. Do not advertise Mapper4 FRONT_BUFFER usage globally.
python3 - "$MESA/src/util/u_gralloc/u_gralloc_imapper4_api.cpp" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8")

old_struct = """struct gralloc4 {
   struct u_gralloc base;
   android::sp<IMapper> mapper;
};"""
new_struct = """struct gralloc4 {
   struct u_gralloc base;
   android::sp<IMapper> mapper;
   struct u_gralloc *qcom_fallback;
};"""
if s.count(old_struct) != 1:
    raise SystemExit(f"Mapper4 provider struct anchor mismatch: {s.count(old_struct)}")
s = s.replace(old_struct, new_struct, 1)

basic_anchor = """   gralloc4 *gr4 = (gralloc4 *)gralloc;

   if (gr4->mapper == nullptr)"""
basic_replacement = """   gralloc4 *gr4 = (gralloc4 *)gralloc;

   /* Qualcomm's legacy provider remains authoritative for normal RGB/YUV
    * buffers. Use IMapper4 only for the device-observed P010_UBWC format.
    */
   if (!hnd || !hnd->handle)
      return -EINVAL;

   if (hnd->hal_format != 0x124 && gr4->qcom_fallback) {
      struct u_gralloc_buffer_basic_info qcom_info = {};
      int qcom_ret = gr4->qcom_fallback->ops.get_buffer_basic_info(
         gr4->qcom_fallback, hnd, &qcom_info);
      if (qcom_ret == 0) {
         *out = qcom_info;
         return 0;
      }
      mesa_logi("K60 hybrid: QCOM basic-info failed for HAL 0x%x (%d); trying Mapper4",
                hnd->hal_format, qcom_ret);
   }

   *out = {};
   if (gr4->mapper == nullptr)
      return -EINVAL;"""
if s.count(basic_anchor) != 2:
    raise SystemExit(f"Expected basic-info and color-info anchors before replacement; found {s.count(basic_anchor)}")
s = s.replace(basic_anchor, basic_replacement, 1)

color_anchor = """   gralloc4 *gr4 = (gralloc4 *)gralloc;

   if (gr4->mapper == nullptr)"""
color_replacement = """   gralloc4 *gr4 = (gralloc4 *)gralloc;

   /* Match the legacy QCOM provider's default color metadata for all
    * non-P010_UBWC buffers. Mapper4 color metadata is only needed for 0x124.
    */
   if (!hnd || !hnd->handle)
      return -EINVAL;

   if (hnd->hal_format != 0x124 && gr4->qcom_fallback) {
      struct u_gralloc_buffer_basic_info qcom_info = {};
      int qcom_ret = gr4->qcom_fallback->ops.get_buffer_basic_info(
         gr4->qcom_fallback, hnd, &qcom_info);
      if (qcom_ret == 0) {
         out->yuv_color_space = __DRI_YUV_COLOR_SPACE_ITU_REC601;
         out->sample_range = __DRI_YUV_NARROW_RANGE;
         out->horizontal_siting = __DRI_YUV_CHROMA_SITING_0_5;
         out->vertical_siting = __DRI_YUV_CHROMA_SITING_0_5;
         return 0;
      }
      mesa_logi("K60 hybrid: QCOM color-info fallback for HAL 0x%x after basic-info error %d",
                hnd->hal_format, qcom_ret);
   }

   if (gr4->mapper == nullptr) {
      out->yuv_color_space = __DRI_YUV_COLOR_SPACE_ITU_REC601;
      out->sample_range = __DRI_YUV_NARROW_RANGE;
      out->horizontal_siting = __DRI_YUV_CHROMA_SITING_0_5;
      out->vertical_siting = __DRI_YUV_CHROMA_SITING_0_5;
      return 0;
   }"""
if s.count(color_anchor) != 1:
    raise SystemExit(f"Mapper4 color-info dispatch anchor mismatch: {s.count(color_anchor)}")

old_color_decl = """static int
mapper4_get_buffer_color_info(struct u_gralloc *gralloc,"""
new_color_decl = """static int
mapper4_query_buffer_color_info(struct u_gralloc *gralloc,"""
if s.count(old_color_decl) != 1:
    raise SystemExit(f"Expected one Mapper4 color function declaration, found {s.count(old_color_decl)}")
s = s.replace(old_color_decl, new_color_decl, 1)

front_anchor = """static int
mapper4_get_front_rendering_usage(struct u_gralloc *gralloc,"""
color_wrapper = """static void
mapper4_set_default_color_info(struct u_gralloc_buffer_color_info *out)
{
   out->yuv_color_space = __DRI_YUV_COLOR_SPACE_ITU_REC601;
   out->sample_range = __DRI_YUV_NARROW_RANGE;
   out->horizontal_siting = __DRI_YUV_CHROMA_SITING_0_5;
   out->vertical_siting = __DRI_YUV_CHROMA_SITING_0_5;
}

static int
mapper4_get_buffer_color_info(struct u_gralloc *gralloc,
                              struct u_gralloc_buffer_handle *hnd,
                              struct u_gralloc_buffer_color_info *out)
{
   gralloc4 *gr4 = (gralloc4 *)gralloc;
   bool use_mapper4 = hnd && hnd->hal_format == 0x124;

   if (!hnd || !hnd->handle) {
      mapper4_set_default_color_info(out);
      return 0;
   }

   if (!use_mapper4 && gr4->qcom_fallback) {
      struct u_gralloc_buffer_basic_info qcom_info = {};
      int qcom_ret = gr4->qcom_fallback->ops.get_buffer_basic_info(
         gr4->qcom_fallback, hnd, &qcom_info);
      use_mapper4 = qcom_ret != 0;
   }

   mapper4_set_default_color_info(out);
   if (!use_mapper4 || gr4->mapper == nullptr)
      return 0;

   int ret = mapper4_query_buffer_color_info(gralloc, hnd, out);
   if (ret != 0) {
      mesa_logi("K60 hybrid: Mapper4 color-info unavailable for HAL 0x%x (%d); using defaults",
                hnd->hal_format, ret);
      mapper4_set_default_color_info(out);
   }
   return 0;
}

"""
if s.count(front_anchor) != 1:
    raise SystemExit("Front-buffer callback insertion anchor mismatch")
s = s.replace(front_anchor, color_wrapper + front_anchor, 1)
s = s.replace(color_anchor, color_replacement, 1)

destroy_old = """   gralloc4 *gr = (struct gralloc4 *)gralloc;
   delete gr;

   return 0;"""
destroy_new = """   gralloc4 *gr = (gralloc4 *)gralloc;
   if (gr->qcom_fallback)
      gr->qcom_fallback->ops.destroy(gr->qcom_fallback);
   delete gr;

   return 0;"""
if s.count(destroy_old) != 1:
    raise SystemExit(f"Mapper4 destroy anchor mismatch: {s.count(destroy_old)}")
s = s.replace(destroy_old, destroy_new, 1)

create_old = """   auto mapper = IMapper::getService();
   if (!mapper)
      return NULL;

   auto gr = new gralloc4;
   gr->mapper = mapper;
   gr->base.ops.get_buffer_basic_info = mapper4_get_buffer_basic_info;
   gr->base.ops.get_buffer_color_info = mapper4_get_buffer_color_info;
   gr->base.ops.get_front_rendering_usage = mapper4_get_front_rendering_usage;
   gr->base.ops.destroy = destroy;"""
create_new = """   auto mapper = IMapper::getService();
   if (!mapper)
      return NULL;

   /* Require the legacy QCOM implementation as the default per-buffer path.
    * If it is unavailable, decline this composite provider so AUTO can try
    * the normal QCOM/libdrm/fallback providers in their usual order.
    */
   struct u_gralloc *qcom = u_gralloc_qcom_create();
   if (!qcom)
      return NULL;

   auto gr = new gralloc4;
   gr->mapper = mapper;
   gr->qcom_fallback = qcom;
   gr->base.ops.get_buffer_basic_info = mapper4_get_buffer_basic_info;
   gr->base.ops.get_buffer_color_info = mapper4_get_buffer_color_info;
   /* Deliberately disable FRONT_BUFFER usage, matching QCOM. */
   gr->base.ops.get_front_rendering_usage = nullptr;
   gr->base.ops.destroy = destroy;"""
if s.count(create_old) != 1:
    raise SystemExit(f"Mapper4 create anchor mismatch: {s.count(create_old)}")
s = s.replace(create_old, create_new, 1)

p.write_text(s, encoding="utf-8")
print("MAPPER4_HYBRID_QCOM_NON_0124=PASS")
print("MAPPER4_ONLY_FOR_HAL_0124=PASS")
print("MAPPER4_FRONT_BUFFER_USAGE_DISABLED=PASS")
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
grep -q '#if ANDROID_API_LEVEL >= 36' "$MESA/src/util/u_gralloc/u_gralloc_imapper4_api.cpp" || die "Item 3 exclusion guard missing"
grep -q 'hnd->hal_format != 0x124' "$MESA/src/util/u_gralloc/u_gralloc_imapper4_api.cpp" || die "Hybrid Mapper4 format dispatch missing"
grep -q 'u_gralloc_qcom_create()' "$MESA/src/util/u_gralloc/u_gralloc_imapper4_api.cpp" || die "QCOM fallback creation missing"
grep -q 'qcom_fallback->ops.get_buffer_basic_info' "$MESA/src/util/u_gralloc/u_gralloc_imapper4_api.cpp" || die "QCOM per-buffer delegation missing"
grep -q 'trying Mapper4' "$MESA/src/util/u_gralloc/u_gralloc_imapper4_api.cpp" || die "Mapper4 fallback on QCOM basic-info failure missing"
grep -q 'mapper4_query_buffer_color_info' "$MESA/src/util/u_gralloc/u_gralloc_imapper4_api.cpp" || die "Mapper4 color-info fallback path missing"
grep -q 'mapper4_set_default_color_info' "$MESA/src/util/u_gralloc/u_gralloc_imapper4_api.cpp" || die "Safe default color-info initialization missing"
if grep -q 'base.ops.get_front_rendering_usage = mapper4_get_front_rendering_usage' "$MESA/src/util/u_gralloc/u_gralloc_imapper4_api.cpp"; then die "Mapper4 FRONT_BUFFER behavior unexpectedly enabled"; fi
echo "MAPPER4_HYBRID_DISPATCH_VALIDATION=PASS"
echo "ITEM3_EXCLUSION_VALIDATION=PASS"

# 3.34. Qualcomm HAL 0x124 has four logical DRM planes inside FD0.
# native_handle FD1 is the private Gralloc MetaData_t sidecar, not plane data.
# Mesa's generic Mapper4 offset==0 heuristic otherwise routes the QTI metadata
# planes to FD1. Keep every plane's backing FD on the primary image allocation.
python3 - "$MESA/src/util/u_gralloc/u_gralloc_imapper4_api.cpp" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
anchor = "   out->num_planes = layouts.size();\n\n   int fd_index = 0;"
replacement = """   out->num_planes = layouts.size();

   if (hnd->hal_format == 0x124) {
      if (layouts.size() != 4 || hnd->handle->numFds < 1)
         return -EINVAL;

      for (uint32_t i = 0; i < layouts.size(); i++) {
         out->strides[i] = layouts[i].strideInBytes;
         out->offsets[i] = layouts[i].offsetInBytes;
         out->fds[i] = hnd->handle->data[0];
      }
      return 0;
   }

   int fd_index = 0;"""
if s.count(anchor) != 1:
    raise SystemExit(f"Mapper4 QCOM P010 FD mapping anchor mismatch: {s.count(anchor)}")
s = s.replace(anchor, replacement, 1)
p.write_text(s, encoding="utf-8")
print("QCOM_P010_MAPPER4_PLANES_USE_PRIMARY_FD=PASS")
PY

# 3.35. Allow exactly the known four-plane QCOM P010_UBWC layout through the
# common Android explicit-layout helper. Other zero-offset/disjoint layouts
# remain rejected.
python3 - "$MESA/src/vulkan/runtime/vk_android.c" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
needle = "   if (info.num_planes > max_planes)"
if s.count(needle) != 1:
    raise SystemExit(f"vk_android plane-count anchor mismatch: {s.count(needle)}")
special = """   /* QCOM HAL 0x124 exposes [Y data, UV data, Y meta, UV meta].
    * Plane 2's zero offset starts metadata in the same FD0 image allocation.
    * FD1 is Gralloc's private MetaData_t sidecar, not a DRM image plane.
    * Require this exact format/modifier/count/offset signature.
    */
   const bool qcom_p010_ubwc =
      in_hnd->hal_format == 0x124 &&
      info.drm_fourcc == DRM_FORMAT_NV12 &&
      info.modifier == (DRM_FORMAT_MOD_QCOM_COMPRESSED | DRM_FORMAT_MOD_QCOM_DX) &&
      info.num_planes == 4 &&
      in_hnd->handle && in_hnd->handle->numFds >= 1 &&
      info.fds[0] == in_hnd->handle->data[0] &&
      info.fds[1] == in_hnd->handle->data[0] &&
      info.fds[2] == in_hnd->handle->data[0] &&
      info.fds[3] == in_hnd->handle->data[0] &&
      info.offsets[0] > 0 && info.offsets[1] > 0 &&
      info.offsets[2] == 0 && info.offsets[3] > 0;

"""
s = s.replace(needle, special + needle, 1)
zero_anchor = "if (info.offsets[i] == 0)"
if s.count(zero_anchor) != 1:
    raise SystemExit(f"vk_android zero-offset anchor mismatch: {s.count(zero_anchor)}")
s = s.replace(zero_anchor, "if (info.offsets[i] == 0 && !qcom_p010_ubwc)", 1)
p.write_text(s, encoding="utf-8")
print("QCOM_P010_4PLANE_VALIDATION=PASS")
PY

# 3.36. The modifier exposes four memory planes, while the Vulkan image itself
# still has only two logical P010 planes. Keep TU_MAX_PLANE_COUNT (and the
# tu_image.layout[3] storage) unchanged; enlarge only the AHB modifier-layout
# scratch array.
python3 - "$MESA/src/freedreno/vulkan/tu_image.h" "$MESA/src/freedreno/vulkan/tu_device.cc" <<'PY'
import pathlib, sys
header = pathlib.Path(sys.argv[1])
device = pathlib.Path(sys.argv[2])
s = header.read_text(encoding="utf-8")
anchor = "#define TU_MAX_PLANE_COUNT 3"
replacement = """#define TU_MAX_PLANE_COUNT 3
#define TU_MAX_DRM_FORMAT_MODIFIER_PLANES 4"""
if s.count(anchor) != 1:
    raise SystemExit(f"tu_image.h max-plane anchor mismatch: {s.count(anchor)}")
s = s.replace(anchor, replacement, 1)
header.write_text(s, encoding="utf-8")

s = device.read_text(encoding="utf-8")
old = """      VkImageDrmFormatModifierExplicitCreateInfoEXT eci;
      VkSubresourceLayout a_plane_layouts[TU_MAX_PLANE_COUNT];
      result = vk_android_get_ahb_layout(mem->vk.ahardware_buffer, &eci,
                                         a_plane_layouts, TU_MAX_PLANE_COUNT);"""
new = """      VkImageDrmFormatModifierExplicitCreateInfoEXT eci;
      VkSubresourceLayout a_plane_layouts[TU_MAX_DRM_FORMAT_MODIFIER_PLANES];
      result = vk_android_get_ahb_layout(
         mem->vk.ahardware_buffer, &eci, a_plane_layouts,
         TU_MAX_DRM_FORMAT_MODIFIER_PLANES);"""
if s.count(old) != 1:
    raise SystemExit(f"tu_device AHB layout scratch-array anchor mismatch: {s.count(old)}")
s = s.replace(old, new, 1)
device.write_text(s, encoding="utf-8")
print("AHB_LAYOUT_SCRATCH_PLANES=4; TU_LOGICAL_PLANES=3")
PY

# 3.37. FDL takes the start of each logical plane's UBWC allocation, not the
# data-plane offset. For QCOM P010 DX, pair data-plane pitch with metadata-plane
# offset: Y uses plane2 offset 0; UV uses plane3 offset 36864. FDL then places
# each data plane after its computed UBWC metadata, matching QCOM's layout.
python3 - "$MESA/src/freedreno/vulkan/tu_image.cc" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])

s = p.read_text(encoding="utf-8")
loop = "   for (uint32_t i = 0; i < tu6_plane_count(image->vk.format); i++) {"
loop_replacement = """   const bool qcom_p010_ubwc_layout =
      vk_image_is_android_hardware_buffer(&image->vk) &&
      modifier == (DRM_FORMAT_MOD_QCOM_COMPRESSED | DRM_FORMAT_MOD_QCOM_DX) &&
      image->vk.format == VK_FORMAT_G10X6_B10X6R10X6_2PLANE_420_UNORM_3PACK16 &&
      plane_layouts != NULL;

   for (uint32_t i = 0; i < tu6_plane_count(image->vk.format); i++) {"""
if s.count(loop) != 1:
    raise SystemExit(f"tu_image plane loop anchor mismatch: {s.count(loop)}")
s = s.replace(loop, loop_replacement, 1)

old = """         plane_layout.offset = plane_layouts[i].offset;
         plane_layout.pitch = plane_layouts[i].rowPitch;"""
new = """         if (qcom_p010_ubwc_layout) {
            /* Mapper4 plane order is Y data, UV data, Y meta, UV meta.
             * FDL's explicit offset is the start of the UBWC allocation;
             * its data offset is derived by adding the metadata size.
             */
            plane_layout.offset = plane_layouts[i + 2].offset;
            plane_layout.pitch = plane_layouts[i].rowPitch;
         } else {
            plane_layout.offset = plane_layouts[i].offset;
            plane_layout.pitch = plane_layouts[i].rowPitch;
         }"""
if s.count(old) != 1:
    raise SystemExit(f"tu_image explicit plane-layout assignment anchor mismatch: {s.count(old)}")
s = s.replace(old, new, 1)
p.write_text(s, encoding="utf-8")
print("QCOM_P010_UBWC_FDL_LAYOUT=PASS")
PY

# Verify all pieces of the special-case path are present.
grep -q 'qcom_p010_ubwc' "$MESA/src/vulkan/runtime/vk_android.c" || die "QCOM 4-plane layout exception missing"
grep -q 'TU_MAX_DRM_FORMAT_MODIFIER_PLANES 4' "$MESA/src/freedreno/vulkan/tu_image.h" || die "AHB four-plane scratch capacity missing"
grep -q 'plane_layouts\[i + 2\]\.offset' "$MESA/src/freedreno/vulkan/tu_image.cc" || die "QCOM FDL metadata-offset remap missing"
grep -q 'vk_image_is_android_hardware_buffer(&image->vk)' "$MESA/src/freedreno/vulkan/tu_image.cc" || die "QCOM FDL remap is not AHB-scoped"
grep -q 'hnd->handle->data\[0\]' "$MESA/src/util/u_gralloc/u_gralloc_imapper4_api.cpp" || die "QCOM primary-FD plane mapping missing"
echo "QCOM_P010_AHB_LAYOUT_PIPELINE=PASS"

git -C "$MESA" diff --check
echo "PATCH_VALIDATION=PASS"
git -C "$MESA" diff --stat
git -C "$MESA" diff --name-only

# 3.55. Preserve Mesa's upstream Android Gralloc provider order.
# Mapper4 stays ahead of the legacy QCOM perform() provider when available.
# The P010-specific FD0 handling lives in u_gralloc_imapper4_api.cpp, so it
# does not require replacing the global provider or wrapping QCOM Gralloc.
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
Gralloc target: Android 15 VNDK v34 IMapper4/Gralloc4 metadata provider; platform C++ ABI std::__1; platform libc++.so.
Mesa commit: $ACTUAL
Turnip P010 source: Mesa MR !45721 ($P010_MR_PATCH)
NDK: $NDK_VERSION
ELF validation: AArch64 + Android HAL HMI + exact SONAME vulkan.adreno.so passed; IMapper4 build graph enabled
Enabled patches: (1) QCOM HAL 0x11f/0x124 P010 mapping; (2) Mesa MR !45721; (4) HAL 0x124 four-plane FD0 remap; (5) exact four-plane layout validation and modifier scratch capacity; (6) FDL Y/UV metadata-offset remap.
Mapper4 policy: QCOM-first composite provider. HAL 0x124 always uses Mapper4; other formats use QCOM basic-info when successful and fall back to Mapper4 on QCOM failure. Color metadata follows the same policy with safe defaults if Mapper4 metadata is unavailable. Mapper4 FRONT_BUFFER usage remains disabled for this isolation candidate.
Excluded patch (3): COSITED_VERTICAL/COSITED_BOTH ChromaSiting handling is disabled for this API-35 build and falls through to Mesa default behavior.
QCOM HAL 0x124: four logical modifier planes map to the primary image DMA-BUF; FD1 remains private Gralloc metadata; FDL metadata/data offsets are reconstructed from QTI plane pairs.
Original uploaded baseline SHA-256: $BASELINE_SHA256
Logical P010 plane count remains 2; AHB modifier-layout scratch capacity is 4.
Package note: Android Vulkan HAL driver payload for vulkan.adreno.so; standalone payload only, not a replacement for the user's complete KernelSU module.
INFO
(
  cd "$OUT"
  zip -9 -q "K60_Turnip_FiveItems_HybridMapper4_QCOMFallback_NoItem3_Mesa27.0_8e3d04e.zip" vulkan.adreno.so build-info.txt
)
echo "BUILD_RESULT=PASS"
echo "DRIVER_SHA256=$(sha256sum "$OUT/vulkan.adreno.so" | awk '{print $1}')"
