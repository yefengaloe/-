#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$ROOT/work-dv-minimal"
OUT="$ROOT/out-dv-minimal"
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

# 2.2. Preserve the exact QCOM DX modifier for HAL 0x124.
# Mapper4 inspection on the target reports QCOM_COMPRESSED | QCOM_DX for
# HAL_PIXEL_FORMAT_YCbCr_420_P010_UBWC. The legacy QCOM provider previously
# exposed only QCOM_COMPRESSED, silently dropping the DX bit before Vulkan
# AHB import. Scope this correction to HAL 0x124 only.
python3 - "$MESA/src/util/u_gralloc/u_gralloc_qcom.c" <<'PYDX'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
include = '#include "drm-uapi/drm_fourcc.h"\n'
if s.count(include) != 1:
    raise SystemExit(f"QCOM DX include anchor mismatch: {s.count(include)}")
if "#ifndef DRM_FORMAT_MOD_QCOM_DX" not in s:
    s = s.replace(
        include,
        include + '#ifndef DRM_FORMAT_MOD_QCOM_DX\n#define DRM_FORMAT_MOD_QCOM_DX fourcc_mod_code(QCOM, 0x2)\n#endif\n',
        1,
    )
old = """   if (!err && out_flag)
      out->modifier = DRM_FORMAT_MOD_QCOM_COMPRESSED;
   else
      out->modifier = DRM_FORMAT_MOD_LINEAR;
"""
new = """   if (!err && out_flag) {
      out->modifier = DRM_FORMAT_MOD_QCOM_COMPRESSED;
      if (hnd->hal_format == 0x124)
         out->modifier |= DRM_FORMAT_MOD_QCOM_DX;
   } else {
      /* HAL 0x124 is P010_UBWC. Never silently reinterpret it as linear. */
      if (hnd->hal_format == 0x124) {
         mesa_loge("HAL 0x124 P010_UBWC did not report UBWC metadata");
         return -EINVAL;
      }
      out->modifier = DRM_FORMAT_MOD_LINEAR;
   }
"""
if s.count(old) != 1:
    raise SystemExit(f"QCOM UBWC modifier assignment anchor mismatch: {s.count(old)}")
s = s.replace(old, new, 1)
if s.count("out->modifier |= DRM_FORMAT_MOD_QCOM_DX") != 1:
    raise SystemExit("QCOM DX modifier patch validation failed")
p.write_text(s, encoding="utf-8")
print("QCOM_P010_UBWC_DX_MODIFIER=PASS (HAL 0x124 only; non-UBWC fallback rejected)")
PYDX

grep -q 'out->modifier |= DRM_FORMAT_MOD_QCOM_DX' "$MESA/src/util/u_gralloc/u_gralloc_qcom.c" || die "QCOM HAL 0x124 DX modifier propagation missing"


# 2.3. Diagnostic-only instrumentation for HAL 0x124. This does not alter
# return values, metadata, plane layout, provider order, or import behavior.
python3 - "$MESA/src/util/u_gralloc/u_gralloc_qcom.c" <<'PYDIAG'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
old = """   err = gr->perform(gr->perform_handle, GRALLOC_MODULE_PERFORM_GET_UBWC_FLAG,
                     hnd->handle, &out_flag);
"""
new = old + """   if (hnd->hal_format == 0x124)
      mesa_loge("K60_DV_AHB_DIAG_V1 stage=UBWC_QUERY err=%d out_flag=%d numFds=%d numInts=%d pixel_stride=%d",
                err, out_flag, hnd->handle ? hnd->handle->numFds : -1,
                hnd->handle ? hnd->handle->numInts : -1, hnd->pixel_stride);
"""
if s.count(old) != 1:
    raise SystemExit(f"UBWC query anchor mismatch: {s.count(old)}")
s = s.replace(old, new, 1)
old = """   ret = gr->perform(gr->perform_handle,
                     GRALLOC_MODULE_PERFORM_GET_YUV_PLANE_INFO,
                     hnd->handle, &ycbcr);
"""
new = old + """   if (hnd->hal_format == 0x124) {
      if (ret == 0)
         mesa_loge("K60_DV_AHB_DIAG_V1 stage=YUV_PLANE_QUERY ret=0 y=%p cb=%p cr=%p ystride=%zu cstride=%zu chroma_step=%zu",
                   (void *)ycbcr.y, (void *)ycbcr.cb, (void *)ycbcr.cr,
                   ycbcr.ystride, ycbcr.cstride, ycbcr.chroma_step);
      else
         mesa_loge("K60_DV_AHB_DIAG_V1 stage=YUV_PLANE_QUERY ret=%d", ret);
   }
"""
if s.count(old) != 1:
    raise SystemExit(f"YUV query anchor mismatch: {s.count(old)}")
s = s.replace(old, new, 1)
old = """   ret = bufferinfo_from_ycbcr(&ycbcr, hnd, out);
   if (ret)
      return ret;
"""
new = """   ret = bufferinfo_from_ycbcr(&ycbcr, hnd, out);
   if (hnd->hal_format == 0x124) {
      if (ret == 0)
         mesa_loge("K60_DV_AHB_DIAG_V1 stage=YCBCR_DECODE ret=0 fourcc=0x%x planes=%u offsets=%d,%d,%d strides=%u,%u,%u",
                   out->drm_fourcc, out->num_planes,
                   out->offsets[0], out->offsets[1], out->offsets[2],
                   out->strides[0], out->strides[1], out->strides[2]);
      else
         mesa_loge("K60_DV_AHB_DIAG_V1 stage=YCBCR_DECODE ret=%d", ret);
   }
   if (ret)
      return ret;
"""
if s.count(old) != 1:
    raise SystemExit(f"YCBCR decode anchor mismatch: {s.count(old)}")
s = s.replace(old, new, 1)
expected = {
    "stage=UBWC_QUERY err=%d": 1,
    "stage=YUV_PLANE_QUERY ret=0": 1,
    "stage=YUV_PLANE_QUERY ret=%d": 1,
    "stage=YCBCR_DECODE ret=0": 1,
    "stage=YCBCR_DECODE ret=%d": 1,
}
for marker, wanted in expected.items():
    count = s.count(marker)
    if count != wanted:
        raise SystemExit("Diagnostic marker validation failed for %s: expected %d, got %d" % (marker, wanted, count))
p.write_text(s, encoding="utf-8")
print("K60_DV_AHB_DIAG_V1=PASS (three independent stage markers; no behavior changes)")
PYDIAG

# 2.4. Trace the real AHB path inside Mesa Vulkan runtime. This is diagnostic
# only: no format, modifier, memory, or return-value behavior is changed.
python3 - "$MESA/src/vulkan/runtime/vk_android.c" <<'PYAHB'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
# Use Android's native logger directly so this diagnostic is independent of
# Mesa's configurable logger backend. The same liblog dependency is already
# required by Mesa's Android logger implementation.
include_anchor = '#include "vk_android.h"\n'
if s.count(include_anchor) != 1:
    raise SystemExit(f"Android logger include anchor mismatch: {s.count(include_anchor)}")
s = s.replace(include_anchor, include_anchor + '\n#include <android/log.h>\n#define K60_AHB_DIAG(...) __android_log_print(ANDROID_LOG_ERROR, "K60_DV_AHB_DIAG_V3", __VA_ARGS__)\n', 1)
repls = [
("""   AHardwareBuffer_describe(buffer, &desc);

   /* Verify description. */""",
"""   AHardwareBuffer_describe(buffer, &desc);
   const bool k60_diag = desc.format == 0x124;
   if (k60_diag)
      mesa_loge("K60_DV_AHB_DIAG_V2 stage=AHB_DESC width=%u height=%u layers=%u format=0x%x stride=%u usage=0x%" PRIx64,
                desc.width, desc.height, desc.layers, desc.format,
                desc.stride, desc.usage);

   /* Verify description. */"""),
("""   if (!gpu_usage)""",
"""   if (k60_diag && !gpu_usage)
      mesa_loge("K60_DV_AHB_DIAG_V2 stage=GPU_USAGE result=FAIL usage=0x%" PRIx64, desc.usage);
   if (!gpu_usage)"""),
("""   if (desc.layers > 1)""",
"""   if (k60_diag && desc.layers > 1)
      mesa_loge("K60_DV_AHB_DIAG_V2 stage=LAYERS result=FAIL layers=%u", desc.layers);
   if (desc.layers > 1)"""),
("""   if (u_gralloc_get_buffer_basic_info(vk_android_get_ugralloc(), &gr_handle,
                                       &info) != 0) {
      mesa_loge("Failed to get u_gralloc_buffer_basic_info");
      return VK_ERROR_INVALID_EXTERNAL_HANDLE;
   }""",
"""   int basic_ret = u_gralloc_get_buffer_basic_info(vk_android_get_ugralloc(), &gr_handle,
                                                   &info);
   if (k60_diag) {
      if (basic_ret == 0)
         mesa_loge("K60_DV_AHB_DIAG_V2 stage=BASIC_INFO ret=0 fourcc=0x%x modifier=0x%" PRIx64 " planes=%d offsets=%d,%d,%d,%d strides=%d,%d,%d,%d",
                   info.drm_fourcc, info.modifier, info.num_planes,
                   info.offsets[0], info.offsets[1], info.offsets[2], info.offsets[3],
                   info.strides[0], info.strides[1], info.strides[2], info.strides[3]);
      else
         mesa_loge("K60_DV_AHB_DIAG_V2 stage=BASIC_INFO ret=%d", basic_ret);
   }
   if (basic_ret != 0) {
      mesa_loge("Failed to get u_gralloc_buffer_basic_info");
      return VK_ERROR_INVALID_EXTERNAL_HANDLE;
   }"""),
("""   if (u_gralloc_get_buffer_color_info(vk_android_get_ugralloc(), &gr_handle,
                                       &color_info) != 0) {
      mesa_loge("Failed to get u_gralloc_buffer_color_info");
      return VK_ERROR_INVALID_EXTERNAL_HANDLE;
   }""",
"""   int color_ret = u_gralloc_get_buffer_color_info(vk_android_get_ugralloc(), &gr_handle,
                                                   &color_info);
   if (k60_diag) {
      if (color_ret == 0)
         mesa_loge("K60_DV_AHB_DIAG_V2 stage=COLOR_INFO ret=0 colorspace=%d range=%d h_siting=%d v_siting=%d",
                   color_info.yuv_color_space, color_info.sample_range,
                   color_info.horizontal_siting, color_info.vertical_siting);
      else
         mesa_loge("K60_DV_AHB_DIAG_V2 stage=COLOR_INFO ret=%d", color_ret);
   }
   if (color_ret != 0) {
      mesa_loge("Failed to get u_gralloc_buffer_color_info");
      return VK_ERROR_INVALID_EXTERNAL_HANDLE;
   }"""),
("""   result = device->dispatch_table.GetMemoryFdPropertiesKHR(
      device_h, VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT, handle->data[0],
      &fd_props);
   if (result != VK_SUCCESS)
      return result;""",
"""   result = device->dispatch_table.GetMemoryFdPropertiesKHR(
      device_h, VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT, handle->data[0],
      &fd_props);
   if (handle && handle->numFds > 0) {
      AHardwareBuffer_Desc diag_desc;
      AHardwareBuffer_describe(buffer, &diag_desc);
      if (diag_desc.format == 0x124) {
         if (result == VK_SUCCESS) {
            mesa_loge("K60_DV_AHB_DIAG_V2 stage=FD_PROPERTIES ret=%d fd0=%d numFds=%d allocationSize=%" PRIu64 " memoryTypeBits=0x%x",
                      result, handle->data[0], handle->numFds,
                      pProperties->allocationSize, fd_props.memoryTypeBits);
         } else {
            mesa_loge("K60_DV_AHB_DIAG_V2 stage=FD_PROPERTIES ret=%d fd0=%d numFds=%d",
                      result, handle->data[0], handle->numFds);
         }
      }
   }
   if (result != VK_SUCCESS)
      return result;""")
]
for old, new in repls:
    count=s.count(old)
    if count != 1:
        raise SystemExit("AHB instrumentation anchor mismatch (%d): %s" % (count, old[:100]))
    s=s.replace(old,new,1)

# Route all previous V2 stage records through Android liblog directly.
s = s.replace('mesa_loge("K60_DV_AHB_DIAG_V2 ', 'K60_AHB_DIAG("K60_DV_AHB_DIAG_V3 ')

# Mark the exported common API entry before any pNext parsing. This answers
# whether Skia's vkGetAndroidHardwareBufferPropertiesANDROID call reaches us.
api_anchor = """VkResult
vk_common_GetAndroidHardwareBufferPropertiesANDROID(
   VkDevice device_h, const struct AHardwareBuffer *buffer,
   VkAndroidHardwareBufferPropertiesANDROID *pProperties)
{
   VK_FROM_HANDLE(vk_device, device, device_h);"""
api_replacement = """VkResult
vk_common_GetAndroidHardwareBufferPropertiesANDROID(
   VkDevice device_h, const struct AHardwareBuffer *buffer,
   VkAndroidHardwareBufferPropertiesANDROID *pProperties)
{
   AHardwareBuffer_Desc k60_api_desc;
   AHardwareBuffer_describe(buffer, &k60_api_desc);
   const bool k60_api_diag = k60_api_desc.format == 0x124;
   if (k60_api_diag) {
      const native_handle_t *k60_api_handle = AHardwareBuffer_getNativeHandle(buffer);
      K60_AHB_DIAG("K60_DV_AHB_DIAG_V3 stage=API_ENTRY width=%u height=%u layers=%u format=0x%x stride=%u usage=0x%" PRIx64 " handle=%p numFds=%d pNext=%p",
                   k60_api_desc.width, k60_api_desc.height, k60_api_desc.layers,
                   k60_api_desc.format, k60_api_desc.stride, k60_api_desc.usage,
                   (const void *)k60_api_handle,
                   k60_api_handle ? k60_api_handle->numFds : -1,
                   pProperties ? pProperties->pNext : NULL);
   }

   VK_FROM_HANDLE(vk_device, device, device_h);"""
if s.count(api_anchor) != 1:
    raise SystemExit(f"AHB API entry anchor mismatch: {s.count(api_anchor)}")
s = s.replace(api_anchor, api_replacement, 1)

query_anchor = """   if (format_prop2) {
      result = get_ahb_buffer_format_properties2(device, buffer, format_prop2);
      if (result != VK_SUCCESS)
         return result;
   }"""
query_replacement = """   if (k60_api_diag)
      K60_AHB_DIAG("K60_DV_AHB_DIAG_V3 stage=QUERY_CHAIN format1=%d format2=%d resolve=%d",
                   format_prop != NULL, format_prop2 != NULL, format_resolve != NULL);
   if (format_prop2) {
      result = get_ahb_buffer_format_properties2(device, buffer, format_prop2);
      if (k60_api_diag)
         K60_AHB_DIAG("K60_DV_AHB_DIAG_V3 stage=FORMAT_PROPERTIES ret=%d", result);
      if (result != VK_SUCCESS)
         return result;
   }"""
if s.count(query_anchor) != 1:
    raise SystemExit(f"AHB format query anchor mismatch: {s.count(query_anchor)}")
s = s.replace(query_anchor, query_replacement, 1)

# Mark the later layout callback too: Skia can pass the properties query and
# still fail while Turnip constructs/imports the explicit DRM image layout.
layout_anchor = """   AHardwareBuffer_describe(ahardware_buffer, &description);

   struct u_gralloc_buffer_handle gr_handle = {"""
layout_replacement = """   AHardwareBuffer_describe(ahardware_buffer, &description);
   if (description.format == 0x124)
      K60_AHB_DIAG("K60_DV_AHB_DIAG_V3 stage=AHB_LAYOUT_ENTRY width=%u height=%u format=0x%x stride=%u",
                   description.width, description.height, description.format,
                   description.stride);

   struct u_gralloc_buffer_handle gr_handle = {"""
if s.count(layout_anchor) != 1:
    raise SystemExit(f"AHB layout anchor mismatch: {s.count(layout_anchor)}")
s = s.replace(layout_anchor, layout_replacement, 1)

required={
"K60_DV_AHB_DIAG_V3 stage=API_ENTRY": 1,
"K60_DV_AHB_DIAG_V3 stage=QUERY_CHAIN": 1,
"K60_DV_AHB_DIAG_V3 stage=FORMAT_PROPERTIES": 1,
"K60_DV_AHB_DIAG_V3 stage=AHB_DESC": 1,
"K60_DV_AHB_DIAG_V3 stage=BASIC_INFO": 2,
"K60_DV_AHB_DIAG_V3 stage=COLOR_INFO": 2,
"K60_DV_AHB_DIAG_V3 stage=FD_PROPERTIES": 2,
"K60_DV_AHB_DIAG_V3 stage=AHB_LAYOUT_ENTRY": 1,
}
for marker, expected in required.items():
    count=s.count(marker)
    if count != expected:
        raise SystemExit("diagnostic marker count mismatch for %s: expected %d, got %d" % (marker, expected, count))
p.write_text(s,encoding="utf-8")
print("K60_DV_AHB_DIAG_V3=PASS (direct Android log; API entry, format query, Gralloc stages, FD properties, layout entry)")
PYAHB

# 2.4. V4 diagnostics: identify the selected Gralloc provider and the exact
# fallback failure point. Diagnostic-only; no provider order or return values change.
python3 - "$MESA/src/util/u_gralloc/u_gralloc.c" "$MESA/src/util/u_gralloc/u_gralloc_fallback.c" "$MESA/src/util/u_gralloc/u_gralloc_qcom.c" <<'PYV4'
import pathlib, re, sys

u_path, f_path, q_path = map(pathlib.Path, sys.argv[1:])
u = u_path.read_text(encoding="utf-8")
f = f_path.read_text(encoding="utf-8")
q = q_path.read_text(encoding="utf-8")

# Direct Android liblog avoids dependence on Mesa's logger routing.
for path, source in ((u_path, u), (f_path, f), (q_path, q)):
    if "#include <android/log.h>" not in source:
        source = '#include <android/log.h>\\n#define K60_V4_LOG(...) __android_log_print(ANDROID_LOG_ERROR, "K60_DV_AHB_DIAG_V4", __VA_ARGS__)\\n' + source
    else:
        source = source.replace("#include <android/log.h>", '#include <android/log.h>\\n#define K60_V4_LOG(...) __android_log_print(ANDROID_LOG_ERROR, "K60_DV_AHB_DIAG_V4", __VA_ARGS__)', 1)
    if path == u_path: u = source
    elif path == f_path: f = source
    else: q = source

def sub_once(text, pattern, replacement, label):
    out, n = re.subn(pattern, replacement, text, count=1, flags=re.M)
    if n != 1:
        raise SystemExit(f"{label}: expected one source match, got {n}")
    return out

# Record provider probing, success/failure, cache reuse, and the selected
# provider's exact callback return. Mesa enum values: CROS=2, LIBDRM=3,
# QCOM=4, FALLBACK=5 (GRALLOC4=1; not built in this configuration).
u = sub_once(
    u,
    r"^(?P<i>[ \t]*)if \(u_gralloc_cache\[type\]\.u_gralloc != NULL\) \{\s*\n(?P=i)   u_gralloc_cache\[type\]\.refcount\+\+;",
    r'\g<i>if (u_gralloc_cache[type].u_gralloc != NULL) {\n'
    r'\g<i>   K60_V4_LOG("stage=PROVIDER_CACHE type=%d", '
    r'u_gralloc_cache[type].u_gralloc->type);\n'
    r'\g<i>   u_gralloc_cache[type].refcount++;',
    "provider cache marker"
)
u = sub_once(
    u,
    r"^(?P<i>[ \t]*)u_gralloc_cache\[type\]\.u_gralloc = u_grallocs\[i\]\.create\(\);$",
    r'\g<i>K60_V4_LOG("stage=PROVIDER_TRY type=%d index=%d", '
    r'u_grallocs[i].type, i);\n'
    r'\g<i>u_gralloc_cache[type].u_gralloc = u_grallocs[i].create();\n'
    r'\g<i>K60_V4_LOG("stage=PROVIDER_RESULT type=%d success=%d ptr=%p", '
    r'u_grallocs[i].type, u_gralloc_cache[type].u_gralloc != NULL, '
    r'(void *)u_gralloc_cache[type].u_gralloc);',
    "provider try/result markers"
)
u = sub_once(
    u,
    r"^(?P<i>[ \t]*)ret = gralloc->ops\.get_buffer_basic_info\(gralloc, hnd, &info\);$",
    r'\g<i>K60_V4_LOG("stage=BASIC_CALL provider=%d hal=0x%x pixel_stride=%d numFds=%d numInts=%d", '
    r'gralloc->type, hnd->hal_format, hnd->pixel_stride, '
    r'hnd->handle ? hnd->handle->numFds : -1, '
    r'hnd->handle ? hnd->handle->numInts : -1);\n'
    r'\g<i>ret = gralloc->ops.get_buffer_basic_info(gralloc, hnd, &info);\n'
    r'\g<i>K60_V4_LOG("stage=BASIC_RETURN provider=%d ret=%d", '
    r'gralloc->type, ret);',
    "basic callback markers"
)
u_path.write_text(u, encoding="utf-8")

# The fallback path has two silent -EINVAL exits before lock_ycbcr:
# zero recognized native FDs, or no legacy lock_ycbcr callback. Record those
# separately, then record lock_ycbcr and YCbCr-layout conversion results.
f = sub_once(
    f,
    r"^(?P<i>[ \t]*)num_fds = get_native_buffer_fds\(hnd->handle, fds\);\s*\n(?P=i)if \(num_fds == 0\)\s*\n(?P=i)   return -EINVAL;",
    r'\g<i>num_fds = get_native_buffer_fds(hnd->handle, fds);\n'
    r'\g<i>K60_V4_LOG("stage=FALLBACK_FDS count=%d hal=0x%x native_numFds=%d native_numInts=%d", '
    r'num_fds, hnd->hal_format, hnd->handle ? hnd->handle->numFds : -1, '
    r'hnd->handle ? hnd->handle->numInts : -1);\n'
    r'\g<i>if (num_fds == 0)\n'
    r'\g<i>   return -EINVAL;',
    "fallback native FD marker"
)
f = sub_once(
    f,
    r"^(?P<i>[ \t]*)if \(!gr_mod \|\| !gr_mod->lock_ycbcr\) \{\s*\n(?P=i)   return -EINVAL;\s*\n(?P=i)\}",
    r'\g<i>if (!gr_mod || !gr_mod->lock_ycbcr) {\n'
    r'\g<i>   K60_V4_LOG("stage=FALLBACK_LOCK_CALLBACK module_present=%d callback_present=%d", '
    r'gr_mod != NULL, gr_mod && gr_mod->lock_ycbcr != NULL);\n'
    r'\g<i>   return -EINVAL;\n'
    r'\g<i>}\n'
    r'\g<i>K60_V4_LOG("stage=FALLBACK_LOCK_CALLBACK available=1");',
    "fallback lock callback marker"
)
f = sub_once(
    f,
    r"^(?P<i>[ \t]*)ret = gr_mod->lock_ycbcr\(gr_mod, hnd->handle, 0, 0, 0, 0, 0, &ycbcr\);$",
    r'\g<i>ret = gr_mod->lock_ycbcr(gr_mod, hnd->handle, 0, 0, 0, 0, 0, &ycbcr);\n'
    r'\g<i>K60_V4_LOG("stage=FALLBACK_LOCK_YCBCR ret=%d", ret);',
    "fallback lock_ycbcr result marker"
)
f = sub_once(
    f,
    r"^(?P<i>[ \t]*)ret = bufferinfo_from_ycbcr\(&ycbcr, hnd, out\);\s*\n(?P=i)if \(ret\)\s*\n(?P=i)   return ret;",
    r'\g<i>ret = bufferinfo_from_ycbcr(&ycbcr, hnd, out);\n'
    r'\g<i>K60_V4_LOG("stage=FALLBACK_YCBCR_DECODE ret=%d fourcc=0x%x planes=%d chroma_step=%zu", '
    r'ret, out->drm_fourcc, out->num_planes, ycbcr.chroma_step);\n'
    r'\g<i>if (ret)\n'
    r'\g<i>   return ret;',
    "fallback YCbCr decode marker"
)
f_path.write_text(f, encoding="utf-8")

# Explain why the QCOM provider is accepted or rejected during initialization.
q = sub_once(
    q,
    r"(?s)^(?P<i>[ \t]*)err = hw_get_module\(GRALLOC_HARDWARE_MODULE_ID,\s*\n(?P=i)\s*\(const hw_module_t \*\*\)&gr->gralloc_module\);",
    r'\g<i>err = hw_get_module(GRALLOC_HARDWARE_MODULE_ID,\n'
    r'\g<i>                    (const hw_module_t **)&gr->gralloc_module);\n'
    r'\g<i>K60_V4_LOG("stage=QCOM_HW_MODULE err=%d module=%p name=%s author=%s api=%u", '
    r'err, (void *)gr->gralloc_module, '
    r'gr->gralloc_module && gr->gralloc_module->name ? gr->gralloc_module->name : "(null)", '
    r'gr->gralloc_module && gr->gralloc_module->author ? gr->gralloc_module->author : "(null)", '
    r'gr->gralloc_module ? gr->gralloc_module->module_api_version : 0);',
    "QCOM hw_get_module result"
)
q = sub_once(
    q,
    r"^(?P<i>[ \t]*)if \(!match\)\s*\n(?P=i)   goto fail;",
    r'\g<i>if (!match) {\n'
    r'\g<i>   K60_V4_LOG("stage=QCOM_MODULE_MATCH result=0 name=%s author=%s", '
    r'gr->gralloc_module->name ? gr->gralloc_module->name : "(null)", '
    r'gr->gralloc_module->author ? gr->gralloc_module->author : "(null)");\n'
    r'\g<i>   goto fail;\n'
    r'\g<i>}\n'
    r'\g<i>K60_V4_LOG("stage=QCOM_MODULE_MATCH result=1");',
    "QCOM module identity result"
)
q = sub_once(
    q,
    r"^(?P<i>[ \t]*)err = gralloc1_open\(gr->gralloc_module, &gr->gralloc1_device\);$",
    r'\g<i>err = gralloc1_open(gr->gralloc_module, &gr->gralloc1_device);\n'
    r'\g<i>K60_V4_LOG("stage=QCOM_GRALLOC1_OPEN err=%d device=%p", '
    r'err, (void *)gr->gralloc1_device);',
    "QCOM gralloc1_open result"
)
q = sub_once(
    q,
    r"^(?P<i>[ \t]*)if \(!gr->perform\)\s*\n(?P=i)   goto fail;",
    r'\g<i>K60_V4_LOG("stage=QCOM_PERFORM_CALLBACK available=%d", '
    r'gr->perform != NULL);\n'
    r'\g<i>if (!gr->perform)\n'
    r'\g<i>   goto fail;',
    "QCOM perform callback result"
)
q = sub_once(
    q,
    r"(?s)^(?P<i>[ \t]*)err = gr->perform\(gr->perform_handle,\s*\n(?P=i)\s*GRALLOC_MODULE_PERFORM_GET_STRIDE,\s*\n(?P=i)\s*QCOM_GRALLOC_PROBE_WIDTH,\s*\n(?P=i)\s*QCOM_GRALLOC_PROBE_FORMAT,\s*\n(?P=i)\s*&out_stride\);",
    r'\g<i>err = gr->perform(gr->perform_handle,\n'
    r'\g<i>                    GRALLOC_MODULE_PERFORM_GET_STRIDE,\n'
    r'\g<i>                    QCOM_GRALLOC_PROBE_WIDTH,\n'
    r'\g<i>                    QCOM_GRALLOC_PROBE_FORMAT,\n'
    r'\g<i>                    &out_stride);\n'
    r'\g<i>K60_V4_LOG("stage=QCOM_STRIDE_PROBE err=%d out_stride=%d", '
    r'err, out_stride);',
    "QCOM stride probe result"
)
q_path.write_text(q, encoding="utf-8")
print("K60_DV_AHB_DIAG_V4=PASS (provider selection/callback + fallback FD/lock/decode + QCOM init rejection reasons)")
PYV4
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
grep -q 'case DRM_FORMAT_P010:' "$MESA/src/vulkan/runtime/vk_android.c" || die "Upstream P010 AHB format resolver missing"
grep -q 'VK_FORMAT_G10X6_B10X6R10X6_2PLANE_420_UNORM_3PACK16' "$MESA/src/vulkan/runtime/vk_android.c" || die "Upstream Vulkan P010 mapping missing"

grep -q 'drm_fourcc == DRM_FORMAT_P010' "$MESA/src/util/u_gralloc/u_gralloc_internal.c" || die "QCOM P010 gralloc mapping missing"
grep -q 'hnd->hal_format == 0x124' "$MESA/src/util/u_gralloc/u_gralloc_qcom.c" || die "QCOM P010 legacy FD0 guard missing"


grep -q 'DRM_FORMAT_MOD_QCOM_COMPRESSED | DRM_FORMAT_MOD_QCOM_DX' "$MESA/src/freedreno/vulkan/tu_image.cc" || die "Turnip QCOM UBWC|DX support missing"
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
    "src/util/u_gralloc/u_gralloc_internal.c",
    "src/util/u_gralloc/u_gralloc_qcom.c",
    "src/util/u_gralloc/u_gralloc.c",  # V4 provider selection and callback tracing
    "src/util/u_gralloc/u_gralloc_fallback.c",  # V4 fallback failure tracing
    "src/vulkan/runtime/vk_android.c",  # diagnostic-only AHB import tracing
}
if actual != allowed:
    print("Unexpected source diff set.", file=sys.stderr)
    print("Missing:", sorted(allowed - actual), file=sys.stderr)
    print("Unexpected:", sorted(actual - allowed), file=sys.stderr)
    raise SystemExit(1)
print("STRICT_SOURCE_ALLOWLIST=PASS (P010/DV source files plus diagnostic-only AHB tracing)")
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

# 5. Build Turnip using the baseline Android-stub / legacy QCOM Gralloc path.
# No Mapper4 provider, provider-order override, or image-layout compatibility patch is applied. Platform libc++ linkage is retained.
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
# Verify the baseline legacy QCOM provider is present and Mapper4 is not injected.
grep -q 'u_gralloc_qcom' "$MESA/build/build.ninja" || die "Baseline QCOM Gralloc provider is absent"
if grep -q 'u_gralloc_imapper4_api.cpp' "$MESA/build/build.ninja"; then
    die "Unexpected Mapper4 source in minimal baseline build"
fi
echo "BASELINE_QCOM_GRALLOC_ONLY=PASS"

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
Gralloc: baseline Android-stub provider configuration; no Mapper4 provider or priority override. Android platform libc++.so linked for std::__1 ABI.
Mesa commit: $ACTUAL
Turnip P010 source: Mesa MR !45721 ($P010_MR_PATCH)
NDK: $NDK_VERSION
ELF validation: AArch64 + Android HAL HMI + exact SONAME vulkan.adreno.so passed; 
QCOM HAL 0x124 uses the legacy Gralloc P010 path with an explicit FD0-only guard for its two logical planes; FD1 remains private metadata. For HAL 0x124 only, the legacy provider now preserves QCOM_COMPRESSED|QCOM_DX and refuses a silent linear fallback when UBWC is not reported. No global Mapper4 provider or FDL offset rewrite is applied.
Package note: Android Vulkan HAL driver payload for vulkan.adreno.so; standalone payload only, not a replacement for the user's complete KernelSU module.
INFO
(
  cd "$OUT"
  zip -9 -q "K60_Turnip_P010_Mesa27.0_8e3d04e.zip" vulkan.adreno.so build-info.txt
)
echo "BUILD_RESULT=PASS"
echo "DRIVER_SHA256=$(sha256sum "$OUT/vulkan.adreno.so" | awk '{print $1}')"

