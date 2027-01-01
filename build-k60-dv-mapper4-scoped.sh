#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$ROOT/work-dv-mapper4-scoped"
OUT="$ROOT/out-dv-mapper4-scoped"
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
command -v git >/dev/null || die "git missing"
command -v curl >/dev/null || die "curl missing"
command -v unzip >/dev/null || die "unzip missing"
command -v zip >/dev/null || die "zip missing"
command -v meson >/dev/null || die "meson missing"
command -v ninja >/dev/null || die "ninja missing"
command -v glslangValidator >/dev/null || die "glslangValidator missing"
command -v patchelf >/dev/null || die "patchelf missing"

# Preserve and identify the exact original binary supplied in the repository.
BASELINE="$ROOT/vulkan.adreno.so"
[[ -s "$BASELINE" ]] || die "Original repository vulkan.adreno.so is missing"
echo "ORIGINAL_REPO_SO_SHA256=$(sha256sum "$BASELINE" | awk '{print $1}')"
file "$BASELINE" || true

# Fetch the same Mesa 27.0 source revision associated with the original driver.
MESA="$WORK/mesa"
rm -rf "$MESA"
git init -q "$MESA"
git -C "$MESA" remote add origin "$MESA_REPO"
git -C "$MESA" fetch --depth=1 origin "$MESA_REF"
git -C "$MESA" -c advice.detachedHead=false checkout -q FETCH_HEAD
ACTUAL="$(git -C "$MESA" rev-parse HEAD)"
[[ "$ACTUAL" == "$MESA_REF" ]] || die "Mesa ref mismatch: $ACTUAL"
echo "BASE_COMMIT=$ACTUAL"

# 1.1. Preserve the previously validated FD730 Gen1 shader capability quirk
# from baseline d625286f... . Apply it at Mesa source level rather than
# reusing the old binary offsets, which are not stable after this rebuild.
python3 - "$MESA/src/freedreno/common/freedreno_devices.py" <<'PYFD730'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
gpu = 'GPUId(chip_id=0x07030001, name="FD730")'
if s.count(gpu) != 1:
    raise SystemExit(f"FD730 device anchor mismatch: {s.count(gpu)}")
start = s.index(gpu)
needle = '[a7xx_base, a7xx_gen1],'
pos = s.find(needle, start)
if pos < 0:
    raise SystemExit("FD730 GPUProps list anchor missing")
next_gpu = s.find('add_gpus([', start + len(gpu))
if next_gpu >= 0 and pos > next_gpu:
    raise SystemExit("FD730 property list crossed into the next GPU entry")
replacement = '[a7xx_base, a7xx_gen1, GPUProps(has_scalar_predicates=False, has_early_preamble=False)],'
s = s[:pos] + replacement + s[pos + len(needle):]
if s.count(replacement) != 1:
    raise SystemExit("FD730 Gen1 quirk source validation failed")
p.write_text(s, encoding="utf-8")
print("FD730_GEN1_QUIRK=PASS (has_scalar_predicates=False, has_early_preamble=False)")
PYFD730

# 2. Stage 1: teach Mesa's Qualcomm gralloc path the two P010 HAL formats
# and the 8-bit Venus UBWC HAL format. Keep QCOM perform() modifier metadata
# authoritative; NV12_UBWC must remain DRM_FORMAT_NV12.
python3 - "$MESA/src/util/u_gralloc/u_gralloc_internal.c" <<'PY'
import os, pathlib, stat, sys, tempfile
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
rows = [
    "{0x11f, YCbCr, 4, DRM_FORMAT_P010}, /* QCOM HAL P010 */",
    "{0x124, YCbCr, 4, DRM_FORMAT_P010}, /* QCOM HAL P010_UBWC */",
    "{0x7fa30c06, YCbCr, 2, DRM_FORMAT_NV12}, /* QCOM HAL NV12_VENUS_UBWC */",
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
print("Stage 1 OK: HAL 0x11f/0x124 -> P010; HAL 0x7fa30c06 -> NV12; QCOM modifier query unchanged.")
PY

# 2.1. Make the HAL 0x124 primary-image-FD rule explicit in the legacy QCOM path.
# P010 is exposed as two logical planes (Y and interleaved UV); FD1 is the
# private Gralloc metadata sidecar and must never be used as an image plane.
# This deliberately does not enable or depend on Mapper4.
python3 - "$MESA/src/util/u_gralloc/u_gralloc_qcom.c" <<'PYQCOM'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
old = """   ret = bufferinfo_from_ycbcr(&ycbcr, hnd, out);
   if (ret)
      return ret;

   out->fds[1] = out->fds[0] = hnd->handle->data[0];
   if (out->num_planes == 3)
      out->fds[2] = hnd->handle->data[0];
"""
new = """   ret = bufferinfo_from_ycbcr(&ycbcr, hnd, out);
   if (ret)
      return ret;

   if (hnd->hal_format == 0x124) {
      if (!hnd->handle || hnd->handle->numFds < 1 ||
          out->drm_fourcc != DRM_FORMAT_P010 || out->num_planes != 2)
         return -EINVAL;

      /* HAL 0x124: Y and UV belong to native_handle FD0.
       * FD1 is the private Gralloc MetaData_t sidecar.
       */
      out->fds[0] = hnd->handle->data[0];
      out->fds[1] = hnd->handle->data[0];
      return 0;
   }

   out->fds[1] = out->fds[0] = hnd->handle->data[0];
   if (out->num_planes == 3)
      out->fds[2] = hnd->handle->data[0];
"""
if s.count(old) != 1:
    raise SystemExit(f"QCOM legacy FD0 guard anchor mismatch: {s.count(old)}")
s = s.replace(old, new, 1)
if "hnd->hal_format == 0x124" not in s or "out->fds[1] = hnd->handle->data[0]" not in s:
    raise SystemExit("QCOM legacy FD0 guard content validation failed")
p.write_text(s, encoding="utf-8")
print("QCOM_P010_LEGACY_FD0_GUARD=PASS (HAL 0x124, P010, 2 logical planes, FD0 only)")
PYQCOM

# 2.2. Diagnose QCOM provider creation gates without changing provider behavior.
python3 - "$MESA/src/util/u_gralloc/u_gralloc_qcom.c" <<'PYQDIAG'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
pairs = [
("""   struct qcom_gralloc *gr = CALLOC_STRUCT(qcom_gralloc);
   int err = 0;

   err = hw_get_module(GRALLOC_HARDWARE_MODULE_ID,
                       (const hw_module_t **)&gr->gralloc_module);

   if (err)
      goto fail;
""",
"""   struct qcom_gralloc *gr = CALLOC_STRUCT(qcom_gralloc);
   int err = 0;

   if (!gr) {
      mesa_loge("K60_QCOM_CREATE_FAIL stage=calloc");
      return NULL;
   }
   mesa_logi("K60_QCOM_CREATE stage=calloc ok");
   err = hw_get_module(GRALLOC_HARDWARE_MODULE_ID,
                       (const hw_module_t **)&gr->gralloc_module);
   mesa_logi("K60_QCOM_CREATE stage=hw_get_module ret=%d module=%p",
             err, gr->gralloc_module);
   if (err)
      goto fail;

   mesa_logi("K60_QCOM_CREATE module name=%s author=%s api=0x%x",
             gr->gralloc_module->name, gr->gralloc_module->author,
             gr->gralloc_module->module_api_version);
"""),
("""   if (!match)
      goto fail;
""",
"""   if (!match) {
      mesa_loge("K60_QCOM_CREATE_FAIL stage=module_identity name=%s author=%s",
                gr->gralloc_module->name, gr->gralloc_module->author);
      goto fail;
   }
   mesa_logi("K60_QCOM_CREATE stage=module_identity matched");
"""),
("""      err = gralloc1_open(gr->gralloc_module, &gr->gralloc1_device);
      if (err)
         goto fail;
""",
"""      err = gralloc1_open(gr->gralloc_module, &gr->gralloc1_device);
      mesa_logi("K60_QCOM_CREATE stage=gralloc1_open ret=%d device=%p",
                err, gr->gralloc1_device);
      if (err)
         goto fail;
"""),
("""   if (!gr->perform)
      goto fail;
""",
"""   mesa_logi("K60_QCOM_CREATE module_methods=%p module_open=%p api_major=%u",
             gr->gralloc_module->methods,
             gr->gralloc_module->methods ? gr->gralloc_module->methods->open : NULL,
             (gr->gralloc_module->module_api_version >> 8) & 0xff);
   mesa_logi("K60_QCOM_CREATE stage=perform_lookup_legacy available=%d",
             gr->perform != NULL);

   if (!gr->perform) {
      mesa_loge("K60_QCOM_CREATE_FAIL stage=perform_lookup");
      goto fail;
   }
"""),
("""   err = gr->perform(gr->perform_handle,
                     GRALLOC_MODULE_PERFORM_GET_STRIDE,
                     QCOM_GRALLOC_PROBE_WIDTH,
                     QCOM_GRALLOC_PROBE_FORMAT,
                     &out_stride);
   if (err)
      goto fail;

   if (out_stride == 0)
      goto fail;
""",
"""   err = gr->perform(gr->perform_handle,
                     GRALLOC_MODULE_PERFORM_GET_STRIDE,
                     QCOM_GRALLOC_PROBE_WIDTH,
                     QCOM_GRALLOC_PROBE_FORMAT,
                     &out_stride);
   mesa_logi("K60_QCOM_CREATE stage=perform_get_stride ret=%d stride=%d",
             err, out_stride);
   if (err) {
      mesa_loge("K60_QCOM_CREATE_FAIL stage=perform_get_stride ret=%d", err);
      goto fail;
   }

   if (out_stride == 0) {
      mesa_loge("K60_QCOM_CREATE_FAIL stage=perform_get_stride_zero");
      goto fail;
   }
""")
]
for old, new in pairs:
    if s.count(old) != 1:
        raise SystemExit("QCOM create diagnostic anchor mismatch")
    s = s.replace(old, new, 1)
p.write_text(s, encoding="utf-8")
print("QCOM_CREATE_STAGE_DIAGNOSTICS=PASS")
PYQDIAG

# 3.55. Retain Mesa's upstream fallback provider ordering. AUTO is handled
# by the format-aware dispatcher added below; explicit provider requests and
# all fallback paths retain the upstream Mapper4-before-QCOM order.
python3 - "$MESA/src/util/u_gralloc/u_gralloc.c" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
if "struct k60_hybrid_gralloc" in s:
    raise SystemExit("K60 hybrid Gralloc patch already present")
include_anchor = '#include "u_gralloc_internal.h"'
if s.count(include_anchor) != 1:
    raise SystemExit("u_gralloc include anchor mismatch")
s = s.replace(include_anchor, include_anchor + '\n#include "util/u_memory.h"', 1)
table_anchor = 'static simple_mtx_t u_gralloc_mutex = SIMPLE_MTX_INITIALIZER;'
if s.count(table_anchor) != 1:
    raise SystemExit("u_gralloc mutex anchor mismatch")
hybrid = r"""
#ifdef USE_IMAPPER4_METADATA_API
/*
 * K60: keep Mapper4 and QCOM out of the global AUTO provider list. The
 * upstream fallback handles ordinary buffers; Mapper4 is selected only for
 * P010 HAL 0x124 and NV12 UBWC both use the Mapper4 metadata provider.
 */
static simple_mtx_t k60_mapper4_mutex = SIMPLE_MTX_INITIALIZER;

struct k60_hybrid_gralloc {
   struct u_gralloc base;
   struct u_gralloc *fallback;
   struct u_gralloc *mapper4;
};

static struct u_gralloc *
k60_get_mapper4(struct k60_hybrid_gralloc *gr)
{
   struct u_gralloc *mapper4;

   simple_mtx_lock(&k60_mapper4_mutex);
   if (!gr->mapper4)
      gr->mapper4 = u_gralloc_imapper_api_create();
   mapper4 = gr->mapper4;
   simple_mtx_unlock(&k60_mapper4_mutex);

   return mapper4;
}

static struct u_gralloc *
k60_select_gralloc(struct k60_hybrid_gralloc *gr,
                   struct u_gralloc_buffer_handle *hnd)
{
   if (hnd->hal_format == 0x124)
      return k60_get_mapper4(gr);

   if (hnd->hal_format == 0x7fa30c06)
      return k60_get_mapper4(gr);

   return gr->fallback;
}

static int
k60_hybrid_get_buffer_basic_info(struct u_gralloc *base,
                                 struct u_gralloc_buffer_handle *hnd,
                                 struct u_gralloc_buffer_basic_info *out)
{
   struct k60_hybrid_gralloc *gr = (struct k60_hybrid_gralloc *)base;
   struct u_gralloc *selected = k60_select_gralloc(gr, hnd);

   if (!selected || !selected->ops.get_buffer_basic_info)
      return -ENODEV;

   int ret = selected->ops.get_buffer_basic_info(selected, hnd, out);
   if (hnd->hal_format == 0x7fa30c06) {
      if (ret == 0)
         mesa_logi("K60_NV12_UBWC_MAPPER4_BASIC_OK fourcc=0x%x modifier=0x%llx planes=%d fd0=%d fd1=%d offset0=%d offset1=%d stride0=%d stride1=%d",
                   out->drm_fourcc, (unsigned long long)out->modifier,
                   out->num_planes, out->fds[0], out->num_planes > 1 ? out->fds[1] : -1,
                   out->offsets[0], out->num_planes > 1 ? out->offsets[1] : 0,
                   out->strides[0], out->num_planes > 1 ? out->strides[1] : 0);
      else
         mesa_loge("K60_NV12_UBWC_MAPPER4_BASIC_FAILED ret=%d", ret);
   }
   return ret;
}

static int
k60_hybrid_get_buffer_color_info(struct u_gralloc *base,
                                 struct u_gralloc_buffer_handle *hnd,
                                 struct u_gralloc_buffer_color_info *out)
{
   struct k60_hybrid_gralloc *gr = (struct k60_hybrid_gralloc *)base;
   struct u_gralloc *selected = k60_select_gralloc(gr, hnd);

   if (!selected)
      return -ENODEV;

   if (selected->ops.get_buffer_color_info)
      return selected->ops.get_buffer_color_info(selected, hnd, out);

   *out = (struct u_gralloc_buffer_color_info) {
      .yuv_color_space = __DRI_YUV_COLOR_SPACE_ITU_REC601,
      .sample_range = __DRI_YUV_NARROW_RANGE,
      .horizontal_siting = __DRI_YUV_CHROMA_SITING_0_5,
      .vertical_siting = __DRI_YUV_CHROMA_SITING_0_5,
   };
   return 0;
}

static int
k60_hybrid_destroy(struct u_gralloc *base)
{
   struct k60_hybrid_gralloc *gr = (struct k60_hybrid_gralloc *)base;
   struct u_gralloc *mapper4;
   simple_mtx_lock(&k60_mapper4_mutex);
   mapper4 = gr->mapper4;
   gr->mapper4 = NULL;
   simple_mtx_unlock(&k60_mapper4_mutex);

   if (mapper4)
      mapper4->ops.destroy(mapper4);
   if (gr->fallback)
      gr->fallback->ops.destroy(gr->fallback);
   FREE(gr);
   return 0;
}

static struct u_gralloc *
k60_hybrid_create(void)
{
   struct k60_hybrid_gralloc *gr = CALLOC_STRUCT(k60_hybrid_gralloc);
   if (!gr)
      return NULL;

   /* Keep Mapper4 lazy; use upstream fallback otherwise. */
   gr->fallback = u_gralloc_fallback_create();
   if (!gr->fallback) {
      FREE(gr);
      return NULL;
   }

   gr->base.ops.get_buffer_basic_info = k60_hybrid_get_buffer_basic_info;
   gr->base.ops.get_buffer_color_info = k60_hybrid_get_buffer_color_info;
   gr->base.ops.destroy = k60_hybrid_destroy;

   mesa_logi("K60 ordinary-buffer provider: upstream fallback");

   mesa_logi("Using K60 scoped dispatcher: HAL 0x124/0x7fa30c06=Mapper4");
   return &gr->base;
}
#endif
"""
s = s.replace(table_anchor, hybrid + '\n' + table_anchor, 1)
table = '} u_grallocs[] = {'
if s.count(table) != 1:
    raise SystemExit("u_gralloc provider array anchor mismatch")
table_entry = """} u_grallocs[] = {
#ifdef USE_IMAPPER4_METADATA_API
   {.type = U_GRALLOC_TYPE_AUTO, .create = k60_hybrid_create},
#endif"""
s = s.replace(table, table_entry, 1)
mapper4_entry = "   {.type = U_GRALLOC_TYPE_GRALLOC4, .create = u_gralloc_imapper_api_create},"
if s.count(mapper4_entry) != 1:
    raise SystemExit("Expected exactly one global Mapper4 provider entry")
s = s.replace(mapper4_entry, "   /* Mapper4 is accessed only through the lazy HAL 0x124 dispatcher. */", 1)
if "hnd->hal_format == 0x124" not in s or "u_gralloc_imapper_api_create()" not in s:
    raise SystemExit("Lazy Mapper4 routing validation failed")
if mapper4_entry in s:
    raise SystemExit("Global Mapper4 provider entry remains")
p.write_text(s, encoding="utf-8")
print("K60_LAZY_MAPPER4_DISPATCH=PASS")
print("K60_GLOBAL_MAPPER4_FALLBACK_DISABLED=PASS")
PY

# Source-level checks can run before Meson configuration. The build graph
# checks for IMapper4 are intentionally performed after meson setup below.
grep -q 'k60_get_mapper4' "$MESA/src/util/u_gralloc/u_gralloc.c" || die "Lazy Mapper4 initializer is absent"
grep -q 'hnd->hal_format == 0x124' "$MESA/src/util/u_gralloc/u_gralloc.c" || die "HAL 0x124 selector is absent"
grep -q 'hnd->hal_format == 0x7fa30c06' "$MESA/src/util/u_gralloc/u_gralloc.c" || die "HAL 0x7fa30c06 Mapper4 selector is absent"
grep -q '{0x7fa30c06, YCbCr, 2, DRM_FORMAT_NV12}' "$MESA/src/util/u_gralloc/u_gralloc_internal.c" || die "HAL 0x7fa30c06 NV12 YUV mapping is absent"
grep -q 'K60_NV12_UBWC_MAPPER4_BASIC_OK' "$MESA/src/util/u_gralloc/u_gralloc.c" || die "NV12 UBWC Mapper4 dispatcher diagnostics are absent"
grep -q 'K60_QCOM_CREATE_FAIL stage=module_identity' "$MESA/src/util/u_gralloc/u_gralloc_qcom.c" || die "QCOM create-stage diagnostics are absent"
if grep -q 'U_GRALLOC_TYPE_GRALLOC4, .create = u_gralloc_imapper_api_create' "$MESA/src/util/u_gralloc/u_gralloc.c"; then
    die "Global Mapper4 AUTO fallback remains enabled"
fi
grep -q 'U_GRALLOC_TYPE_AUTO, .create = k60_hybrid_create' "$MESA/src/util/u_gralloc/u_gralloc.c" || die "K60 AUTO dispatcher is absent"
git -C "$MESA" diff --check
echo "SCOPED_LAZY_MAPPER4_SOURCE=PASS"


# 3.4. Do not reinterpret later AIDL ChromaSiting values in the Android 15
# Mapper4 path. Mesa's API-level guard includes values absent from the Android
# 15 VNDK v34 AIDL v4 headers; remove that later-AIDL-only switch block and let
# unknown values take Mesa's existing neutral 0.5/0.5 default.
python3 - "$MESA/src/util/u_gralloc/u_gralloc_imapper4_api.cpp" <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
pattern = re.compile(
    r"(?s)\s*case ChromaSiting::COSITED_VERTICAL:.*?break;\s*"
    r"case ChromaSiting::COSITED_BOTH:.*?break;"
)
s, n = pattern.subn("", s, count=1)
if n != 1:
    raise SystemExit(f"Later AIDL ChromaSiting block mismatch: {n}")
if "ChromaSiting::COSITED_VERTICAL" in s or "ChromaSiting::COSITED_BOTH" in s:
    raise SystemExit("Later AIDL ChromaSiting references remain")
p.write_text(s, encoding="utf-8")
print("MAPPER4_CHROMA_SITING_LATER_AIDL_CASES=REMOVED")
PY

# Qualcomm HAL 0x124 P010_UBWC on mondrian reports four Mapper4 DRM
# modifier planes, but all four belong to native_handle FD0. FD1 is a private
# Qualcomm metadata sidecar. Mesa's generic offset==0 heuristic would wrongly
# move planes 2/3 to FD1, so bypass that heuristic for HAL 0x124 only.
python3 - "$MESA/src/util/u_gralloc/u_gralloc_imapper4_api.cpp" <<'PYFD'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
old_count = "   out->num_planes = layouts.size();"
new_count = """   out->num_planes = layouts.size();

   if (hnd->hal_format == 0x124 &&
       (layouts.size() != 4 || hnd->handle->numFds < 1))
      return -EINVAL;"""
if s.count(old_count) != 1:
    raise SystemExit("Mapper4 plane-count anchor mismatch")
s = s.replace(old_count, new_count, 1)
old_fd = "      if (out->offsets[i] == 0 && i > 0)"
new_fd = "      if (hnd->hal_format != 0x124 && out->offsets[i] == 0 && i > 0)"
if s.count(old_fd) != 1:
    raise SystemExit("Mapper4 FD-index heuristic anchor mismatch")
s = s.replace(old_fd, new_fd, 1)
if "hnd->hal_format == 0x124 &&" not in s or "hnd->hal_format != 0x124 && out->offsets[i] == 0" not in s:
    raise SystemExit("HAL 0x124 FD0-only Mapper4 guard validation failed")
p.write_text(s, encoding="utf-8")
print("MAPPER4_HAL0124_FD0_ONLY=PASS")
PYFD

# Mapper4 reports HAL 0x124 as DRM_FORMAT_NV12 even though the buffer is
# Qualcomm 10-bit P010_UBWC. Translate only this exact HAL/FourCC pair.
python3 - "$MESA/src/util/u_gralloc/u_gralloc_imapper4_api.cpp" <<'PYP010'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
include_anchor = '#include "u_gralloc_internal.h"'
if s.count(include_anchor) != 1:
    raise SystemExit("Mapper4 FourCC include anchor mismatch")
s = s.replace(include_anchor,
              '#include "drm-uapi/drm_fourcc.h"\n' + include_anchor, 1)
pattern = re.compile(
    r"status\s*=\s*android::gralloc4::decodePixelFormatFourCC\(encoded_format,\s*&drm_fourcc\);\s*if \(status != android::OK\)\s*return -EINVAL;"
)
matches = list(pattern.finditer(s))
if len(matches) != 1:
    raise SystemExit(f"Mapper4 FourCC decode anchor mismatch: {len(matches)}")
replacement = matches[0].group(0) + """

   if (hnd->hal_format == 0x124) {
      if (drm_fourcc != DRM_FORMAT_NV12)
         return -EINVAL;
      drm_fourcc = DRM_FORMAT_P010;
   }"""
s = pattern.sub(lambda m: replacement, s, count=1)
if "drm_fourcc = DRM_FORMAT_P010;" not in s:
    raise SystemExit("Mapper4 HAL 0x124 P010 FourCC override validation failed")
p.write_text(s, encoding="utf-8")
print("MAPPER4_HAL0124_NV12_TO_P010=PASS")
PYP010


# 3. Stage 2: full upstream Turnip/Freedreno P010 support from MR !45721.
PATCH="$WORK/mesa-mr-45721.patch"
curl -fL --retry 3 --retry-delay 2 "$P010_MR_PATCH" -o "$PATCH"
test -s "$PATCH" || die "MR !45721 patch download is empty"
git -C "$MESA" apply --check --verbose "$PATCH"
git -C "$MESA" apply --whitespace=nowarn "$PATCH"
git -C "$MESA" diff --check

# HAL 0x124-only diagnostics. This patch logs metadata results and Vulkan
# layout/import stages without changing the import decisions.
python3 - "$MESA/src/util/u_gralloc/u_gralloc_imapper4_api.cpp" <<'PYM4DIAG'
import pathlib, sys
p = pathlib.Path(sys.argv[1]); s = p.read_text(encoding="utf-8")
pairs = [
("""   auto ret =
      mapper->get(native_handle, type,
                  [&](const auto &get_error, const auto &get_metadata) {
                     error = get_error;
                     *metadata = get_metadata;
                  });

   if (!ret.isOk())
      error = Error::NO_RESOURCES;

   return error;""",
"""   auto ret =
      mapper->get(native_handle, type,
                  [&](const auto &get_error, const auto &get_metadata) {
                     error = get_error;
                     *metadata = get_metadata;
                  });

   if (!ret.isOk())
      error = Error::NO_RESOURCES;
   mesa_logi("K60_DV_MAPPER4_GET type=%s:%lld error=%d bytes=%zu",
             type.name.c_str(), (long long)type.value, (int)error,
             metadata->size());
   return error;"""),
("""   if (gr4->mapper == nullptr)
      return -EINVAL;

   if (!hnd->handle)
      return -EINVAL;""",
"""   if (gr4->mapper == nullptr) {
      mesa_loge("K60_DV_MAPPER4_BASIC mapper=null");
      return -EINVAL;
   }
   if (!hnd->handle) {
      mesa_loge("K60_DV_MAPPER4_BASIC handle=null");
      return -EINVAL;
   }
   mesa_logi("K60_DV_MAPPER4_BASIC_BEGIN hal=0x%x stride=%d fds=%d ints=%d",
             hnd->hal_format, hnd->pixel_stride,
             hnd->handle->numFds, hnd->handle->numInts);"""),
("""   out->drm_fourcc = drm_fourcc;
   out->modifier = drm_modifier;

   auto layouts_opt = GetPlaneLayouts(gr4->mapper, hnd->handle);""",
"""   out->drm_fourcc = drm_fourcc;
   out->modifier = drm_modifier;
   mesa_logi("K60_DV_MAPPER4_FORMAT fourcc=0x%x modifier=0x%llx",
             drm_fourcc, (unsigned long long)drm_modifier);

   auto layouts_opt = GetPlaneLayouts(gr4->mapper, hnd->handle);"""),
("""   out->num_planes = layouts.size();

   int fd_index = 0;""",
"""   if (hnd->hal_format == 0x7fa30c06) {
      mesa_logi("K60_NV12_MAPPER4_RAW_LAYOUTS count=%u native_fds=%d fourcc=0x%x modifier=0x%llx",
                (unsigned)layouts.size(), hnd->handle->numFds,
                drm_fourcc, (unsigned long long)drm_modifier);
      for (uint32_t i = 0; i < layouts.size(); i++) {
         mesa_logi("K60_NV12_MAPPER4_RAW_PLANE i=%u offset=%lld stride=%lld width=%lld height=%lld sample_bits=%lld components=%zu",
                   i, (long long)layouts[i].offsetInBytes,
                   (long long)layouts[i].strideInBytes,
                   (long long)layouts[i].widthInSamples,
                   (long long)layouts[i].heightInSamples,
                   (long long)layouts[i].sampleIncrementInBits,
                   layouts[i].components.size());
      }
      /* Probe only: do not import an unverified NV12 UBWC plane layout. */
      return -ENOTSUP;
   }

   out->num_planes = layouts.size();
   mesa_logi("K60_DV_MAPPER4_LAYOUTS count=%u native_fds=%d",
             (unsigned)layouts.size(), hnd->handle->numFds);

   int fd_index = 0;"""),
("""      out->fds[i] = hnd->handle->data[fd_index];
   }

   return 0;""",
"""      out->fds[i] = hnd->handle->data[fd_index];
      mesa_logi("K60_DV_MAPPER4_PLANE i=%u fd_index=%d fd=%d offset=%d stride=%d",
                i, fd_index, out->fds[i], out->offsets[i], out->strides[i]);
   }
   mesa_logi("K60_DV_MAPPER4_BASIC_OK fourcc=0x%x modifier=0x%llx planes=%d",
             out->drm_fourcc, (unsigned long long)out->modifier, out->num_planes);
   return 0;"""),
("""   auto mapper = IMapper::getService();
   if (!mapper)
      return NULL;""",
"""   auto mapper = IMapper::getService();
   if (!mapper) {
      mesa_loge("K60_DV_MAPPER4_CREATE service=null");
      return NULL;
   }
   mesa_logi("K60_DV_MAPPER4_CREATE service=OK");""")
]
for index, (old, new) in enumerate(pairs):
    n = s.count(old)
    # These two anchors were invalidated by the earlier scoped P010
    # FourCC/FD changes. Raw NV12 diagnostics use the stable decoded-layout
    # vector anchor below instead.
    if index in (2, 3):
        continue
    expected = 2 if index == 1 else 1
    if n != expected:
        raise SystemExit(f"Required Mapper4 diagnostic anchor {index} mismatch: {n}, expected {expected}")
    s = s.replace(old, new)
    print("K60_DV_MAPPER4_ANCHOR_APPLIED index=" + str(index) + " count=" + str(n))

raw_anchor = "   std::vector<PlaneLayout> &layouts = *layouts_opt;"
if s.count(raw_anchor) != 1:
    raise SystemExit(f"FATAL: decoded Mapper4 layouts anchor mismatch: {s.count(raw_anchor)}")
raw_probe = raw_anchor + """

   if (hnd->hal_format == 0x7fa30c06) {
      mesa_logi("K60_NV12_MAPPER4_RAW_LAYOUTS count=%u native_fds=%d fourcc=0x%x modifier=0x%llx",
                (unsigned)layouts.size(), hnd->handle->numFds,
                drm_fourcc, (unsigned long long)drm_modifier);
      for (uint32_t i = 0; i < layouts.size(); i++) {
         mesa_logi("K60_NV12_MAPPER4_RAW_PLANE i=%u offset=%lld stride=%lld width=%lld height=%lld sample_bits=%u components=%zu",
                   i, (long long)layouts[i].offsetInBytes,
                   (long long)layouts[i].strideInBytes,
                   (long long)layouts[i].widthInSamples,
                   (long long)layouts[i].heightInSamples,
                   layouts[i].sampleIncrementInBits,
                   layouts[i].components.size());
      }
      /* Diagnostic probe only: never import an unverified NV12 UBWC layout. */
      return -ENOTSUP;
   }"""
s = s.replace(raw_anchor, raw_probe, 1)
if "K60_NV12_MAPPER4_RAW_LAYOUTS" not in s or "K60_NV12_MAPPER4_RAW_PLANE" not in s:
    raise SystemExit("FATAL: raw Mapper4 NV12 diagnostic markers missing after insertion")
p.write_text(s, encoding="utf-8")
print("K60_DV_MAPPER4_REQUIRED_DIAGNOSTICS=PASS")
print("K60_NV12_MAPPER4_RAW_PROBE=PASS")
PYM4DIAG

grep -q 'K60_NV12_MAPPER4_RAW_LAYOUTS' "$MESA/src/util/u_gralloc/u_gralloc_imapper4_api.cpp" || die "NV12 Mapper4 raw-layout probe insertion failed"
grep -q 'K60_NV12_MAPPER4_RAW_PLANE' "$MESA/src/util/u_gralloc/u_gralloc_imapper4_api.cpp" || die "NV12 Mapper4 raw-plane probe insertion failed"
echo "NV12_MAPPER4_RAW_DIAGNOSTICS_SOURCE=PASS"

# HAL 0x124 QCOM UBWC P010 is four hardware layout entries but only
# two Vulkan image planes. Normalize at the Vulkan explicit-layout boundary,
# then stitch the two logical planes using FDL's UBWC layout helper.
python3 - "$MESA/src/freedreno/vulkan/tu_image.cc" "$MESA/src/freedreno/fdl/freedreno_layout.h" "$MESA/src/freedreno/fdl/fd6_layout.c" <<'PYMULTIPLANAR'
import pathlib, sys
tu = pathlib.Path(sys.argv[1])
header = pathlib.Path(sys.argv[2])
fdl = pathlib.Path(sys.argv[3])
hs = header.read_text(encoding="utf-8")
fs = fdl.read_text(encoding="utf-8")
if "fdl6_layout_multiplanar_image" not in hs or "fdl6_layout_multiplanar_image" not in fs:
    raise SystemExit("Required upstream FDL multiplanar layout helper is absent")
s = tu.read_text(encoding="utf-8")
# The Mesa revision used for the d625-derived build predates the QTI DX
# modifier token in its bundled drm_fourcc.h. Define the UAPI value locally.
dx_define = """#ifndef DRM_FORMAT_MOD_QCOM_DX
#define DRM_FORMAT_MOD_QCOM_DX 0x0500000000000002ULL
#endif
"""
if "DRM_FORMAT_MOD_QCOM_DX" not in s:
    s = dx_define + "\n" + s
if "K60_QCOM_P010_MULTIPLANAR_STITCH" in s:
    raise SystemExit("QCOM P010 multiplanar stitch patch already present")
anchor = """      image->total_size = MAX2(image->total_size, layout->size);
   }
"""
replacement = anchor + """
   /*
    * QCOM UBWC stores the Y and UV planes in one contiguous allocation.
    * Each Vulkan plane layout arrives with offset 0; stitch the independently
    * computed FDL layouts so the UV metadata and pixel data follow the Y data.
    */
   const bool k60_qcom_p010_ubwc =
      modifier == (DRM_FORMAT_MOD_QCOM_COMPRESSED | DRM_FORMAT_MOD_QCOM_DX) &&
      image->vk.format == VK_FORMAT_G10X6_B10X6R10X6_2PLANE_420_UNORM_3PACK16;
   const bool k60_qcom_nv12_ubwc =
      (modifier == DRM_FORMAT_MOD_QCOM_COMPRESSED ||
       modifier == (DRM_FORMAT_MOD_QCOM_COMPRESSED | DRM_FORMAT_MOD_QCOM_DX)) &&
      image->vk.format == VK_FORMAT_G8_B8R8_2PLANE_420_UNORM;

   if (plane_layouts &&
       (k60_qcom_p010_ubwc || k60_qcom_nv12_ubwc) &&
       tu6_plane_count(image->vk.format) == 2) {
      image->total_size = fdl6_layout_multiplanar_image(
         &image->layout[0], &image->layout[1], image->vk.mip_levels);
      if (k60_qcom_nv12_ubwc)
         mesa_logi("K60_QCOM_NV12_MULTIPLANAR_STITCH modifier=0x%llx",
                   (unsigned long long)modifier);
   }
   /* K60_QCOM_P010_MULTIPLANAR_STITCH */
   /* K60_QCOM_NV12_MULTIPLANAR_STITCH */
"""
if s.count(anchor) != 1:
    raise SystemExit(f"Turnip layout loop anchor mismatch: {s.count(anchor)}")
s = s.replace(anchor, replacement, 1)
tu.write_text(s, encoding="utf-8")
print("K60_QCOM_P010_MULTIPLANAR_STITCH=PASS")
PYMULTIPLANAR

python3 - "$MESA/src/vulkan/runtime/vk_android.c" <<'PYVKDIAG'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1]); s = p.read_text(encoding="utf-8")
helper_anchor = "struct u_gralloc *\nvk_android_get_ugralloc(void)\n{\n   static once_flag once = ONCE_FLAG_INIT;\n   call_once(&once, vk_android_init_ugralloc_once);\n   return _gralloc;\n}\n"
helper = "struct u_gralloc *\nvk_android_get_ugralloc(void)\n{\n   static once_flag once = ONCE_FLAG_INIT;\n   call_once(&once, vk_android_init_ugralloc_once);\n   return _gralloc;\n}\n\n/* The Mapper4 factory is implemented in the C++ IMapper4 backend. */\nextern struct u_gralloc *u_gralloc_imapper_api_create(void);\n\n/* K60: exact-format provider selection for Qualcomm Venus NV12 UBWC. */\nstatic struct u_gralloc *_k60_nv12_mapper4_ugralloc;\nstatic once_flag _k60_nv12_mapper4_ugralloc_once = ONCE_FLAG_INIT;\n\nstatic void\nvk_android_init_k60_nv12_mapper4_ugralloc_once(void)\n{\n   _k60_nv12_mapper4_ugralloc = u_gralloc_imapper_api_create();\n   mesa_logi(\"K60_NV12_MAPPER4_PROVIDER_CREATE result=%s ptr=%p\",\n             _k60_nv12_mapper4_ugralloc ? \"OK\" : \"FAILED\", _k60_nv12_mapper4_ugralloc);\n}\n\nstatic struct u_gralloc *\nvk_android_get_ugralloc_for_handle(struct u_gralloc_buffer_handle *hnd)\n{\n   mesa_logi(\"K60_QCOM_PROVIDER_HELPER_ENTER hal=0x%x\",\n             hnd ? hnd->hal_format : 0);\n   if (hnd && hnd->hal_format == 0x7fa30c06) {\n      call_once(&_k60_nv12_mapper4_ugralloc_once,\n                vk_android_init_k60_nv12_mapper4_ugralloc_once);\n      mesa_logi(\"K60_NV12_MAPPER4_ROUTE_DISPATCH hal=0x%x provider=MAPPER4 ptr=%p\",\n                hnd->hal_format, _k60_nv12_mapper4_ugralloc);\n      return _k60_nv12_mapper4_ugralloc;\n   }\n\n   struct u_gralloc *fallback = vk_android_get_ugralloc();\n   mesa_logi(\"K60_NV12_MAPPER4_ROUTE_DISPATCH hal=0x%x provider=AUTO ptr=%p\",\n             hnd ? hnd->hal_format : 0, fallback);\n   return fallback;\n}\n"
if s.count(helper_anchor) != 1:
    raise SystemExit("vk_android_get_ugralloc helper anchor mismatch")
s = s.replace(helper_anchor, helper, 1)
layout_anchor = "struct u_gralloc *u_gralloc = vk_android_get_ugralloc();"
if s.count(layout_anchor) != 1:
    raise SystemExit(f"explicit-layout provider anchor expected once, got {s.count(layout_anchor)}")
s = s.replace(layout_anchor, "struct u_gralloc *u_gralloc = vk_android_get_ugralloc_for_handle(in_hnd);", 1)

definition = re.compile(r"(?ms)^static\s+VkResult\s+get_ahb_buffer_format_properties2\s*\([^;]*?\)\s*\{")
definitions = list(definition.finditer(s))
if len(definitions) != 1:
    raise SystemExit(f"FATAL: expected exactly one AHB properties function definition, got {len(definitions)}")
ahb_start = definitions[0].start()
ahb_open = definitions[0].end() - 1
depth = 0
ahb_end = -1
for pos in range(ahb_open, len(s)):
    if s[pos] == "{":
        depth += 1
    elif s[pos] == "}":
        depth -= 1
        if depth == 0:
            ahb_end = pos + 1
            break
if ahb_end < 0:
    raise SystemExit("FATAL: AHB properties function body is unbalanced")
ahb = s[ahb_start:ahb_end]

handle_pat = re.compile(r"(struct u_gralloc_buffer_handle\s+gr_handle\s*=\s*\{.*?\};)", re.S)
def add_selected_provider(match):
    return match.group(1) + """

   struct u_gralloc *selected_ugralloc =
      vk_android_get_ugralloc_for_handle(&gr_handle);
   mesa_logi("K60_AHB_GRALLOC_ROUTE hal=0x%x provider=%s ptr=%p",
             gr_handle.hal_format,
             gr_handle.hal_format == 0x7fa30c06 ? "MAPPER4" : "AUTO",
             selected_ugralloc);
   if (!selected_ugralloc) {
      mesa_loge("K60_AHB_GRALLOC_PROVIDER_NULL hal=0x%x", gr_handle.hal_format);
      return VK_ERROR_INVALID_EXTERNAL_HANDLE;
   }"""
ahb, handle_count = handle_pat.subn(add_selected_provider, ahb, count=1)
if handle_count != 1:
    raise SystemExit(f"FATAL: AHB gr_handle declaration expected once, got {handle_count}")

basic_call = re.compile(r"u_gralloc_get_buffer_basic_info\(\s*vk_android_get_ugralloc\(\s*\)\s*,\s*&gr_handle\s*,\s*&info\s*\)")
ahb, basic_count = basic_call.subn("u_gralloc_get_buffer_basic_info(selected_ugralloc, &gr_handle, &info)", ahb, count=1)
if basic_count != 1:
    raise SystemExit(f"FATAL: AHB basic-info call expected once in target function, got {basic_count}")
basic_if = re.compile(r"if\s*\(\s*u_gralloc_get_buffer_basic_info\(selected_ugralloc,\s*&gr_handle,\s*&info\)\s*!=\s*0\s*\)")
ahb, basic_if_count = basic_if.subn(
    """int gralloc_ret = u_gralloc_get_buffer_basic_info(selected_ugralloc, &gr_handle, &info);
   mesa_logi("K60_DV_AHB_BASIC ret=%d hal=0x%x stride=%d",
             gralloc_ret, gr_handle.hal_format, gr_handle.pixel_stride);
   if (gralloc_ret != 0)""",
    ahb, count=1)
if basic_if_count != 1:
    raise SystemExit(f"FATAL: AHB basic-info result block expected once, got {basic_if_count}")

color_call = re.compile(r"u_gralloc_get_buffer_color_info\(\s*vk_android_get_ugralloc\(\s*\)\s*,\s*&gr_handle\s*,\s*&color_info\s*\)")
ahb, color_count = color_call.subn("u_gralloc_get_buffer_color_info(selected_ugralloc, &gr_handle, &color_info)", ahb, count=1)
if color_count != 1:
    raise SystemExit(f"FATAL: AHB color-info call expected once in target function, got {color_count}")
s = s[:ahb_start] + ahb + s[ahb_end:]
print("K60_AHB_DEFINITION_ANCHORED_PATCH=PASS")
print("K60_AHB_BASIC_INFO_DIRECT_PROVIDER=PASS")
print("K60_AHB_COLOR_INFO_DIRECT_PROVIDER=PASS")
mandatory = [
("""   if (u_gralloc_get_buffer_basic_info(u_gralloc, in_hnd, &info) != 0) {
      mesa_loge("u_gralloc_get_buffer_basic_info failed");
      return VK_ERROR_INVALID_EXTERNAL_HANDLE;
   }

   if (info.num_planes > max_planes) {
      mesa_loge("info.num_planes(%u) > max_planes(%u) unsupported",
                info.num_planes, max_planes);
      return VK_ERROR_INVALID_EXTERNAL_HANDLE;
   }""",
"""   int gralloc_ret = u_gralloc_get_buffer_basic_info(u_gralloc, in_hnd, &info);
   mesa_logi("K60_DV_EXPLICIT_BASIC ret=%d hal=0x%x max_planes=%d",
             gralloc_ret, in_hnd->hal_format, max_planes);
   if (gralloc_ret != 0)
      return VK_ERROR_INVALID_EXTERNAL_HANDLE;

   mesa_logi("K60_DV_EXPLICIT_INFO fourcc=0x%x modifier=0x%llx planes=%d",
             info.drm_fourcc, (unsigned long long)info.modifier, info.num_planes);

   /*
    * HAL 0x124 on mondrian exposes Y, UV, Y-metadata and UV-metadata
    * entries for one QCOM UBWC P010 allocation. These are not four
    * Vulkan image planes. Convert only this exact layout to logical
    * two-plane P010 before applying the generic max_planes check.
    */
   bool k60_qcom_p010_ubwc = false;
   bool k60_qcom_nv12_ubwc = false;
   if (in_hnd->hal_format == 0x7fa30c06 &&
       info.drm_fourcc == DRM_FORMAT_NV12 &&
       (info.modifier == DRM_FORMAT_MOD_QCOM_COMPRESSED ||
        info.modifier == (DRM_FORMAT_MOD_QCOM_COMPRESSED | 0x0500000000000002ULL)) &&
       info.num_planes == 2) {
      if (info.fds[0] < 0 ||
          info.fds[1] != info.fds[0] ||
          info.offsets[0] < 0 ||
          info.offsets[1] < 0 ||
          info.strides[0] <= 0 ||
          info.strides[1] <= 0) {
         mesa_loge("K60_QCOM_NV12_LAYOUT_INVALID");
         return VK_ERROR_INVALID_EXTERNAL_HANDLE;
      }

      /*
       * QCOM's YCbCr query returns the physical UV offset. Turnip's FDL
       * multiplanar helper reconstructs the contiguous UBWC layout itself,
       * so explicit plane offsets must be zero to avoid adding the UV
       * offset twice.
       */
      info.offsets[0] = 0;
      info.offsets[1] = 0;
      k60_qcom_nv12_ubwc = true;
      mesa_logi("K60_QCOM_NV12_NORMALIZED planes=2 fd=%d pitch_y=%d pitch_uv=%d offsets=0,0",
                info.fds[0], info.strides[0], info.strides[1]);
   }

   if (in_hnd->hal_format == 0x124 &&
       info.drm_fourcc == DRM_FORMAT_P010 &&
       info.modifier == 0x0500000000000003ULL &&
       info.num_planes == 4) {
      if (info.fds[0] < 0 ||
          info.fds[1] != info.fds[0] ||
          info.fds[2] != info.fds[0] ||
          info.fds[3] != info.fds[0] ||
          info.strides[0] <= 0 ||
          info.strides[1] <= 0 ||
          info.strides[0] != info.strides[1]) {
         mesa_loge("K60_DV_QCOM_P010_LAYOUT_INVALID");
         return VK_ERROR_INVALID_EXTERNAL_HANDLE;
      }

      info.num_planes = 2;
      info.offsets[0] = 0;
      info.offsets[1] = 0;
      k60_qcom_p010_ubwc = true;
      mesa_logi("K60_DV_QCOM_P010_NORMALIZED planes=2 fd=%d pitch=%d offsets=0,0",
                info.fds[0], info.strides[0]);
   }

   if (info.num_planes > max_planes) {
      mesa_loge("K60_DV_EXPLICIT_REJECT too_many_planes=%d max=%d",
                info.num_planes, max_planes);
      return VK_ERROR_INVALID_EXTERNAL_HANDLE;
   }"""),
("""      if (info.offsets[i] == 0) {
         is_disjoint = true;
         mesa_loge("disjoint planes (info.offsets[%zu] == 0) unsupported", i);
         break;
      }""",
"""      mesa_logi("K60_DV_EXPLICIT_PLANE i=%u fd=%d offset=%d stride=%d",
                (unsigned)i, info.fds[i], info.offsets[i], info.strides[i]);
      if (info.offsets[i] == 0 &&
          !k60_qcom_p010_ubwc &&
          !k60_qcom_nv12_ubwc) {
         is_disjoint = true;
         mesa_loge("disjoint planes (info.offsets[%zu] == 0) unsupported", i);
         break;
      }""")
]
for idx, (old, new) in enumerate(mandatory, 1):
    count = s.count(old)
    if count != 1:
        raise SystemExit(f"FATAL: vk_android mandatory anchor {idx} expected exactly 1 match, got {count}")
    s = s.replace(old, new, 1)
    print(f"VK_ANDROID_MANDATORY_PATCH_{idx}=PASS")

pairs = [
("""   return vk_gralloc_to_drm_explicit_layout(&gr_handle, out,
                                            out_layouts, max_planes);""",
"""   VkResult result = vk_gralloc_to_drm_explicit_layout(&gr_handle, out,
                                                       out_layouts, max_planes);
   mesa_logi("K60_DV_AHB_LAYOUT_RESULT result=%d", result);
   return result;"""),
("""   /* Verify description. */
   bool gpu_usage = desc.usage & (AHARDWAREBUFFER_USAGE_GPU_SAMPLED_IMAGE |""",
"""   /* Verify description. */
   mesa_logi("K60_DV_AHB_DESC %ux%u layers=%u format=0x%x stride=%u usage=0x%llx",
             desc.width, desc.height, desc.layers, desc.format, desc.stride,
             (unsigned long long)desc.usage);
   bool gpu_usage = desc.usage & (AHARDWAREBUFFER_USAGE_GPU_SAMPLED_IMAGE |"""),
("""   p->formatFeatures |= VK_FORMAT_FEATURE_2_MIDPOINT_CHROMA_SAMPLES_BIT_KHR;

   return VK_SUCCESS;""",
"""   p->formatFeatures |= VK_FORMAT_FEATURE_2_MIDPOINT_CHROMA_SAMPLES_BIT_KHR;
   mesa_logi("K60_DV_AHB_FORMAT_OK format=%u external=0x%llx features=0x%llx",
             p->format, (unsigned long long)p->externalFormat,
             (unsigned long long)p->formatFeatures);

   return VK_SUCCESS;"""),
("""   if (format_prop2) {
      result = get_ahb_buffer_format_properties2(device, buffer, format_prop2);
      if (result != VK_SUCCESS)
         return result;
   }""",
"""   if (format_prop2) {
      result = get_ahb_buffer_format_properties2(device, buffer, format_prop2);
      mesa_logi("K60_DV_AHB_FORMAT_PROPERTIES_RESULT=%d", result);
      if (result != VK_SUCCESS)
         return result;
   }""")
]
for idx, (old, new) in enumerate(pairs, 3):
    count = s.count(old)
    if count == 0:
        print(f"VK_ANDROID_DIAGNOSTIC_ANCHOR_SKIPPED_{idx}")
        continue
    s = s.replace(old, new)
    print(f"VK_ANDROID_DIAGNOSTIC_ANCHOR_{idx}_APPLIED={count}")

final_defs = list(definition.finditer(s))
if len(final_defs) != 1:
    raise SystemExit(f"FATAL: final source has {len(final_defs)} AHB properties definitions")
final_start = final_defs[0].start()
final_open = final_defs[0].end() - 1
depth = 0
final_end = -1
for pos in range(final_open, len(s)):
    if s[pos] == "{":
        depth += 1
    elif s[pos] == "}":
        depth -= 1
        if depth == 0:
            final_end = pos + 1
            break
if final_end < 0:
    raise SystemExit("FATAL: final AHB properties body is unbalanced")
final_ahb = s[final_start:final_end]
required_final = [
    'K60_AHB_GRALLOC_ROUTE',
    'K60_DV_AHB_BASIC',
    'u_gralloc_get_buffer_basic_info(selected_ugralloc, &gr_handle, &info)',
    'u_gralloc_get_buffer_color_info(selected_ugralloc, &gr_handle, &color_info)',
]
for item in required_final:
    if item not in final_ahb:
        raise SystemExit(f"FATAL: final AHB function missing required code: {item}")
if 'u_gralloc_get_buffer_basic_info(vk_android_get_ugralloc()' in final_ahb:
    raise SystemExit("FATAL: final AHB basic-info call still uses AUTO provider")
if 'u_gralloc_get_buffer_color_info(vk_android_get_ugralloc()' in final_ahb:
    raise SystemExit("FATAL: final AHB color-info call still uses AUTO provider")
if 'K60_NV12_MAPPER4_ROUTE_DISPATCH' not in s or 'K60_NV12_MAPPER4_PROVIDER_CREATE' not in s:
    raise SystemExit("FATAL: QCOM provider selector helper is missing")
print("K60_FINAL_AHB_QCOM_ROUTING=PASS")

for marker in ["K60_DV_QCOM_P010_NORMALIZED", "K60_DV_EXPLICIT_REJECT", "k60_qcom_p010_ubwc", "K60_QCOM_NV12_NORMALIZED", "K60_QCOM_NV12_LAYOUT_INVALID"]:
    if marker not in s:
        raise SystemExit(f"FATAL: expected patch marker missing from build recipe: {marker}")
print("VK_ANDROID_PATCH_RECIPE_VALIDATION=PASS")
p.write_text(s, encoding="utf-8")
print("K60_DV_VK_ANDROID_DIAGNOSTICS=PASS")
PYVKDIAG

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
expected = required | {
    "src/freedreno/common/freedreno_devices.py",
    "src/util/u_gralloc/u_gralloc.c",
    "src/util/u_gralloc/u_gralloc_imapper4_api.cpp",
    "src/vulkan/runtime/vk_android.c",
    "src/util/u_gralloc/u_gralloc_internal.c",
    "src/util/u_gralloc/u_gralloc_qcom.c",
}
missing = sorted(expected - changed)
unexpected = sorted(changed - expected)
if missing or unexpected:
    raise SystemExit(
        "Mesa source diff validation failed; "
        + "missing: " + (", ".join(missing) if missing else "[]")
        + "; unexpected: " + (", ".join(unexpected) if unexpected else "[]")
    )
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
print("Mesa source validation OK: 8 MR files + 5 scoped Gralloc/FD730 source files; P010 hardware/Vulkan markers present.")
PY


# 3.3. Handle Qualcomm's P010_UBWC metadata representation.
# HIDL Mapper4 reports HAL 0x124 as DRM_FORMAT_NV12 + QCOM_COMPRESSED|DX.
# QCOM_TIGHT is the distinct TP10 packing and must NOT be treated as P010.
python3 - "$MESA/src/freedreno/vulkan/tu_image.cc" <<'PY'
import pathlib, re, sys

tu_image = pathlib.Path(sys.argv[1])
s = tu_image.read_text(encoding="utf-8")
if "DRM_FORMAT_MOD_QCOM_DX" not in s:
    anchor = '#include "drm-uapi/drm_fourcc.h"\n'
    if s.count(anchor) != 1:
        raise SystemExit(f"{tu_image}: drm_fourcc include anchor mismatch")
    s = s.replace(
        anchor,
        anchor + '#ifndef DRM_FORMAT_MOD_QCOM_DX\n#define DRM_FORMAT_MOD_QCOM_DX fourcc_mod_code(QCOM, 0x2)\n#endif\n',
        1,
    )

# Accept the QCOM DX variant alongside ordinary UBWC for P010 AHB images.
pattern = re.compile(
    r'if\s*\(\s*mod_info->pDrmFormatModifiers\[i\]\s*==\s*DRM_FORMAT_MOD_QCOM_COMPRESSED'
    r'(?:\s*&&\s*!compression_disabled)?\s*\)\s*'
    r'modifier\s*=\s*DRM_FORMAT_MOD_QCOM_COMPRESSED\s*;'
)
m = list(pattern.finditer(s))
if len(m) != 1:
    raise SystemExit(f"tu_image modifier-list selector: expected one match, got {len(m)}")
has_compression_disabled = "compression_disabled" in s
guard = " && !compression_disabled" if has_compression_disabled else ""
replacement = """const uint64_t candidate_modifier = mod_info->pDrmFormatModifiers[i];
            if ((candidate_modifier == DRM_FORMAT_MOD_QCOM_COMPRESSED ||
                 candidate_modifier == (DRM_FORMAT_MOD_QCOM_COMPRESSED | DRM_FORMAT_MOD_QCOM_DX))""" + guard + """)
               modifier = candidate_modifier;"""
s = pattern.sub(replacement, s, count=1)

explicit_pattern = re.compile(
    r'assert\s*\(\s*modifier\s*==\s*DRM_FORMAT_MOD_LINEAR\s*\|\|\s*'
    r'modifier\s*==\s*DRM_FORMAT_MOD_QCOM_COMPRESSED\s*\)\s*;'
)
m = list(explicit_pattern.finditer(s))
if len(m) != 1:
    raise SystemExit(f"tu_image explicit-modifier validator: expected one match, got {len(m)}")
explicit_guard = """
          if (modifier != DRM_FORMAT_MOD_LINEAR &&
              modifier != DRM_FORMAT_MOD_QCOM_COMPRESSED &&
              modifier != (DRM_FORMAT_MOD_QCOM_COMPRESSED | DRM_FORMAT_MOD_QCOM_DX))
             return vk_error(device, VK_ERROR_FORMAT_NOT_SUPPORTED);"""
s = explicit_pattern.sub(explicit_guard, s, count=1)

s = re.sub(
    r'assert\s*\(\s*modifier\s*!=\s*DRM_FORMAT_MOD_QCOM_COMPRESSED\s*\|\|\s*!compression_disabled\s*\)\s*;',
    'assert((modifier != DRM_FORMAT_MOD_QCOM_COMPRESSED && modifier != '
    '(DRM_FORMAT_MOD_QCOM_COMPRESSED | DRM_FORMAT_MOD_QCOM_DX)) || !compression_disabled);',
    s,
    count=1,
)
force_ubwc_pat = re.compile(
    r'if\s*\(\s*modifier\s*==\s*DRM_FORMAT_MOD_QCOM_COMPRESSED\s*\)\s*'
    r'\{\s*assert\s*\(\s*!force_linear_tile\s*\)\s*;\s*'
    r'ubwc_enabled\s*=\s*true\s*;\s*force_ubwc\s*=\s*true\s*;\s*\}'
)
if len(list(force_ubwc_pat.finditer(s))) != 1:
    raise SystemExit("tu_image force_ubwc block mismatch")
s = force_ubwc_pat.sub(
    'if (modifier == DRM_FORMAT_MOD_QCOM_COMPRESSED ||\n'
    '          modifier == (DRM_FORMAT_MOD_QCOM_COMPRESSED | DRM_FORMAT_MOD_QCOM_DX)) {\n'
    '         assert(!force_linear_tile);\n'
    '         ubwc_enabled = true;\n'
    '         force_ubwc = true;\n'
    '      }',
    s,
    count=1,
)
s = "\n".join(line.rstrip() for line in s.splitlines()) + "\n"
tu_image.write_text(s, encoding="utf-8")
print("TURNIP_P010_QCOM_DX_MODIFIER=PASS")
PY
grep -q 'DRM_FORMAT_MOD_QCOM_COMPRESSED | DRM_FORMAT_MOD_QCOM_DX' "$MESA/src/freedreno/vulkan/tu_image.cc" || die "Turnip QCOM UBWC|DX support missing"
grep -q 'K60_DV_QCOM_P010_NORMALIZED' "$MESA/src/vulkan/runtime/vk_android.c" || die "HAL 0x124 P010 plane normalization patch missing"
grep -q 'K60_DV_EXPLICIT_REJECT' "$MESA/src/vulkan/runtime/vk_android.c" || die "HAL 0x124 max-plane guard patch missing"
grep -q 'k60_qcom_p010_ubwc' "$MESA/src/vulkan/runtime/vk_android.c" || die "HAL 0x124 zero-offset exception missing"
grep -q 'case DRM_FORMAT_P010:' "$MESA/src/vulkan/runtime/vk_android.c" || die "Upstream P010 AHB format resolver missing"
grep -q 'VK_FORMAT_G10X6_B10X6R10X6_2PLANE_420_UNORM_3PACK16' "$MESA/src/vulkan/runtime/vk_android.c" || die "Upstream Vulkan P010 mapping missing"

grep -q 'drm_fourcc == DRM_FORMAT_P010' "$MESA/src/util/u_gralloc/u_gralloc_internal.c" || die "QCOM P010 gralloc mapping missing"
grep -q 'hnd->hal_format == 0x124' "$MESA/src/util/u_gralloc/u_gralloc_qcom.c" || die "QCOM P010 legacy FD0 guard missing"


grep -q 'DRM_FORMAT_MOD_QCOM_COMPRESSED | DRM_FORMAT_MOD_QCOM_DX' "$MESA/src/freedreno/vulkan/tu_image.cc" || die "Turnip QCOM UBWC|DX support missing"
grep -q 'K60_QCOM_NV12_MULTIPLANAR_STITCH' "$MESA/src/freedreno/vulkan/tu_image.cc" || die "Turnip QCOM NV12 UBWC plane stitching missing"
grep -q 'VK_FORMAT_G8_B8R8_2PLANE_420_UNORM' "$MESA/src/freedreno/vulkan/tu_image.cc" || die "Turnip NV12 multiplanar format route missing"
grep -q 'drm_fourcc == DRM_FORMAT_P010' "$MESA/src/util/u_gralloc/u_gralloc_internal.c" || die "QCOM P010 Gralloc mapping missing"
echo "DV_MINIMAL_PATCH_VALIDATION=PASS"
git -C "$MESA" diff --check





# Strict allowlist: no global Gralloc/provider-order or unrelated source edits.
python3 - "$MESA" <<'PYALLOW'
import subprocess, sys
root = sys.argv[1]
actual = set(subprocess.check_output(
    ["git", "-C", root, "diff", "--name-only"], text=True
).splitlines())
allowed = {
    "src/freedreno/ci/freedreno-a702-fails.txt",
    "src/freedreno/vulkan/tu_clear_blit.cc",
    "src/freedreno/fdl/freedreno_layout.h",
    "src/freedreno/vulkan/tu_image.cc",
    "src/freedreno/fdl/fd6_layout.c",
    "src/freedreno/vulkan/tu_formats.cc",
    "src/freedreno/fdl/fd6_format_table.c",
    "src/freedreno/fdl/fd6_view.cc",
    "src/freedreno/common/freedreno_devices.py",
    "src/util/u_gralloc/u_gralloc_internal.c",
    "src/util/u_gralloc/u_gralloc_qcom.c",
    "src/util/u_gralloc/u_gralloc.c",
    "src/util/u_gralloc/u_gralloc_imapper4_api.cpp",
    "src/vulkan/runtime/vk_android.c",
}
if actual != allowed:
    print("Unexpected source diff set.", file=sys.stderr)
    print("Missing:", sorted(allowed - actual), file=sys.stderr)
    print("Unexpected:", sorted(actual - allowed), file=sys.stderr)
    raise SystemExit(1)
print("STRICT_SOURCE_ALLOWLIST=PASS (13 P010/DV/Mapper4/FD730-specific source files only)")
PYALLOW
git -C "$MESA" diff --stat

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

# Keep the baseline Gralloc provider path, but use Android platform libc++.
# This is a link/runtime ABI requirement, not Mapper4 integration: the device's
# platform libc++ exports std::__1, whereas the NDK defaults to std::__ndk1.
VNDK_ROOT="$WORK/android-vndk-v34-arm64"
VNDK_ARCHIVE="$WORK/android-vndk-v34-arm64.tar.gz"
VNDK_SHARED=""
if [[ ! -d "$VNDK_ROOT" ]]; then
    rm -rf "$VNDK_ROOT"
    curl -fL --retry 3 --retry-delay 2 "$VNDK_ARCHIVE_URL" -o "$VNDK_ARCHIVE"
    mkdir -p "$VNDK_ROOT"
    tar -xzf "$VNDK_ARCHIVE" -C "$VNDK_ROOT"
    rm -f "$VNDK_ARCHIVE"
fi
# The VNDK archive contains multiple ABI variants. Select ELF64 AArch64,
# never the first libc++.so (which may be the 32-bit ARM variant).
LIBCPP_SO=""
while IFS= read -r -d '' candidate; do
    if "$NDK_BIN/llvm-readelf" -h "$candidate" 2>/dev/null | grep -q 'Class:.*ELF64' &&
       "$NDK_BIN/llvm-readelf" -h "$candidate" 2>/dev/null | grep -q 'Machine:.*AArch64'; then
        LIBCPP_SO="$candidate"
        break
    fi
done < <(find "$VNDK_ROOT" -type f -name 'libc++.so' -print0)
if [[ -z "$LIBCPP_SO" || ! -s "$LIBCPP_SO" ]]; then
    echo "VNDK_ARCHIVE_LAYOUT:"
    find "$VNDK_ROOT" -type f -name 'libc++.so' -exec file {} \; || true
    die "Android VNDK archive contains no ELF64 AArch64 libc++.so"
fi
VNDK_SHARED="$(dirname "$LIBCPP_SO")"
echo "ANDROID_PLATFORM_LIBCPP=$LIBCPP_SO"
LIBCPP_CONFIG="$NDK_SYSROOT/usr/include/c++/v1/__config_site"
[[ -s "$LIBCPP_CONFIG" ]] || die "NDK libc++ config-site header missing"
python3 - "$LIBCPP_CONFIG" <<'PYLIB'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
old = "#define _LIBCPP_ABI_NAMESPACE __ndk1"
new = "#define _LIBCPP_ABI_NAMESPACE __1"
if s.count(old) != 1:
    raise SystemExit(f"NDK libc++ ABI namespace anchor mismatch: {s.count(old)}")
p.write_text(s.replace(old, new, 1), encoding="utf-8")
print("LIBCPP_PLATFORM_ABI_NAMESPACE=std::__1")
PYLIB
LIBCPP_AVAILABILITY="$NDK_SYSROOT/usr/include/c++/v1/__availability"
python3 - "$LIBCPP_AVAILABILITY" <<'PYAV'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
old = "#  define _LIBCPP_AVAILABILITY_HAS_VERBOSE_ABORT 1"
new = "#  define _LIBCPP_AVAILABILITY_HAS_VERBOSE_ABORT 0"
if old in s:
    s = s.replace(old, new, 1)
p.write_text(s, encoding="utf-8")
print("LIBCPP_VERBOSE_ABORT_PLATFORM_FALLBACK=PASS")
PYAV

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
MAPPER_PCDIR="$WORK/minimal-pkgconfig"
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


MAPPER_PCDIR="$WORK/minimal-pkgconfig"
mkdir -p "$MAPPER_PCDIR"
export PKG_CONFIG_PATH="$MAPPER_PCDIR${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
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
strip = '$NDK_BIN/llvm-strip'
pkg-config = 'pkg-config'
c = ['$CC']
cpp = ['$CXX', '-fno-exceptions', '-fno-unwind-tables', '-fno-asynchronous-unwind-tables', '-nostdlib++']
c_ld = '$NDK_BIN/ld.lld'
cpp_ld = '$NDK_BIN/ld.lld'

[built-in options]
cpp_link_args = ['-L$VNDK_SHARED', '-Wl,-rpath-link,$VNDK_SHARED', '-lc++']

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

# 5. Build Turnip with format-scoped Gralloc dispatch: HAL 0x124 and
# HAL 0x7fa30c06 select lazy Mapper4 metadata; all other formats retain the
# Mesa upstream fallback. HAL 0x7fa30c06 is diagnostic-only and returns
# -ENOTSUP after logging raw plane layouts. No global provider reorder.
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
# Verify that both scoped vendor paths are compiled without changing global
# AUTO provider order.
grep -q 'u_gralloc_qcom' "$MESA/build/build.ninja" || die "QCOM Gralloc provider is absent"
grep -q 'u_gralloc_imapper4_api.cpp' "$MESA/build/build.ninja" || die "IMapper4 provider source is absent"
grep -q 'USE_IMAPPER4_METADATA_API' "$MESA/build/build.ninja" || die "IMapper4 metadata API macro is absent"
grep -q 'k60_hybrid_create' "$MESA/src/util/u_gralloc/u_gralloc.c" || die "K60 format-aware dispatcher source is absent"
echo "SCOPED_MAPPER4_BUILD_GRAPH=PASS"

# Build only the deliverable Vulkan HAL target; Mesa test executables are excluded.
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
# NDK's C++ driver may leave an unnecessary libc++_shared.so DT_NEEDED entry
# alongside the explicitly selected Android platform libc++.so. This build
# uses std::__1 exclusively; the target ROM supplies libc++.so, not an app
# private NDK runtime. Remove only that redundant DT_NEEDED and verify ABI.
if "$READELF" -d "$LIB" | grep -Fq 'Shared library: [libc++_shared.so]'; then
    patchelf --remove-needed libc++_shared.so "$LIB"
fi
if "$READELF" -d "$LIB" | grep -Fq 'Shared library: [libc++_shared.so]'; then
    die "Unexpected libc++_shared.so runtime dependency remains"
fi
if "$NDK_BIN/llvm-nm" -D --undefined-only "$LIB" | grep -q '__ndk1'; then
    die "Unexpected std::__ndk1 ABI import; platform libc++.so uses std::__1"
fi
"$READELF" -d "$LIB" | grep -Fq 'Shared library: [libc++.so]' || die "Android platform libc++.so dependency missing"
echo "ANDROID_CXX_RUNTIME=PASS (platform libc++.so only; no libc++_shared.so)"
echo "ANDROID_HAL_SYMBOLS=PASS (HMI present; ICD vk_icdGetInstanceProcAddr intentionally not required)"

cp "$LIB" "$OUT/vulkan.adreno.so"
cp "$LIB" "$OUT/libvulkan_freedreno.so"

# The NV12 probe is useful only if both raw-layout format and per-plane
# markers are present in the actual Android HAL binary.
strings "$OUT/vulkan.adreno.so" | grep -Fq 'K60_NV12_MAPPER4_RAW_LAYOUTS' || die "NV12 raw-layout marker missing from final ELF"
strings "$OUT/vulkan.adreno.so" | grep -Fq 'K60_NV12_MAPPER4_RAW_PLANE' || die "NV12 raw-plane marker missing from final ELF"
strings "$OUT/vulkan.adreno.so" | grep -Fq 'K60_DV_MAPPER4_GET' || die "Mapper4 metadata diagnostic marker missing from final ELF"
echo "NV12_MAPPER4_RAW_DIAGNOSTICS_ELF=PASS"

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
Gralloc: format-aware AUTO dispatcher; HAL 0x124 and HAL 0x7fa30c06 select lazy IMapper4 metadata; HAL 0x7fa30c06 is diagnostic-only and returns -ENOTSUP after raw layout logging. All other HAL formats use Mesa upstream fallback. Android platform libc++.so linked for std::__1 ABI.
Mesa commit: $ACTUAL
FD730 Gen1 quirk: has_scalar_predicates=False; has_early_preamble=False (source-level equivalent of baseline d625286f).
Turnip P010 source: Mesa MR !45721 ($P010_MR_PATCH)
NDK: $NDK_VERSION
ELF validation: AArch64 + Android HAL HMI + exact SONAME vulkan.adreno.so passed; IMapper4 build graph enabled.
Scoped routing: HAL 0x124 selects Mapper4; HAL 0x7fa30c06 also selects Mapper4, but only to record its raw FourCC, modifier, and decoded plane layouts before returning -ENOTSUP. No NV12 UBWC import or FDL stitching is attempted until the actual layout and FD semantics are verified. All other HAL formats retain Mesa upstream fallback.

HAL 0x124 Mapper4 FourCC NV12 is strictly converted to DRM_FORMAT_P010; any other reported FourCC is rejected. Its four hardware layout entries must all reference native_handle FD0; FD1 remains the private Qualcomm metadata sidecar. The Vulkan explicit-layout boundary retains the first two data pitches, reports two logical planes with offsets 0,0, and bypasses the generic disjoint-plane heuristic only for this exact HAL/FourCC/modifier case. Turnip then uses fdl6_layout_multiplanar_image() to calculate the UV metadata/data offsets. HAL 0x7fa30c06 is deliberately not imported by this diagnostic build; its Mapper4 metadata is logged and the provider returns -ENOTSUP.
Package note: Android Vulkan HAL driver payload for vulkan.adreno.so; standalone payload only, not a replacement for the user's complete KernelSU module.
INFO
(
  cd "$OUT"
  zip -9 -q "K60_Turnip_P010_Mesa27.0_8e3d04e.zip" vulkan.adreno.so build-info.txt
)
echo "BUILD_RESULT=PASS"
echo "DRIVER_SHA256=$(sha256sum "$OUT/vulkan.adreno.so" | awk '{print $1}')"

