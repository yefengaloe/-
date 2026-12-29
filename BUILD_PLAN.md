# Redmi K60 Turnip P010_UBWC AHardwareBuffer fix

## Run46: restore Mesa 27.0 generic image behavior

Run46 is based on the pinned upstream Mesa commit above and keeps the P010/Mapper4/AHB compatibility work described in this plan. The generic Turnip image path is narrowed back toward upstream behavior:

- The upstream `QCOM_COMPRESSED` modifier selection and force-UBWC behavior remain unchanged.
- `QCOM_COMPRESSED | QCOM_DX` is accepted only when the Vulkan image is a P010 two-plane image backed by an AndroidHardwareBuffer. Both modifier-list and explicit-modifier paths apply this gate.
- The Android external-format resolver maps NV12 to P010 only for HAL format `0x124` with the exact device-observed combined DX UBWC modifier. Other NV12 buffers are not reinterpreted as P010 merely because their modifier contains DX.
- HAL `0x124` with an unexpected modifier fails closed. The TP10/QCOM_TIGHT path remains rejected.
- Mapper4 four-plane FD0 handling, exact four-plane layout validation, the four-entry AHB modifier-layout scratch array, and the AHB/P010 FDL metadata-offset remap remain in place.

This is a source-level regression narrowing, not yet a device-validated fix for the System UI artifacts. CI build success will establish that the source patch applies and compiles; it cannot prove SurfaceFlinger runtime behavior or Dolby Vision playback. The device must still be tested with the existing rollback path.

Target: Redmi K60 / mondrian / SM8475 / Adreno 730  
Android: 15 / API 35 / ARM64 / KGSL  
Mesa base: `8e3d04e2f43534626f4da7ebb71e363e4bc3071c` (27.0.0-devel)  
P010 hardware support: Mesa MR !45721  
Build toolchain: NDK r27d + Android 15 VNDK v34 (HIDL Mapper4 + Gralloc4 metadata)

## Device-observed K60 HAL 0x124 layout

A read-only Mapper4 probe ran on the actual device using a 128x128 `HAL_PIXEL_FORMAT_YCbCr_420_P010_UBWC` AHardwareBuffer. Mapper4 returned:

- DRM fourcc: `DRM_FORMAT_NV12` (`0x3231564e`)
- DRM modifier: `0x0500000000000003` = `QCOM_COMPRESSED | QCOM_DX`
- Plane count: 4
- Native handle FDs: FD0 size 57344; FD1 size 32768; distinct DMA-BUF objects.
- Plane 0: offset 4096, stride 256, size 32768; Y image data.
- Plane 1: offset 40960, stride 256, size 16384; UV image data.
- Plane 2: offset 0, stride 64, size 4096; QTI metadata component; Y UBWC metadata.
- Plane 3: offset 36864, stride 64, size 4096; QTI metadata component; UV UBWC metadata.

The four logical DRM modifier planes all belong to the primary image allocation FD0. FD1 is Qualcomm Gralloc's private `fd_metadata` sidecar, not the backing storage for the four DRM modifier planes. The regions in FD0 match:
`[0,4096) Y metadata`, `[4096,36864) Y data`, `[36864,40960) UV metadata`, `[40960,57344) UV data`.

## Implemented code path

1. HAL 0x124 is decoded as P010 UBWC using `DRM_FORMAT_NV12` plus `QCOM_COMPRESSED | QCOM_DX`.
2. Keep Mesa's upstream Android Gralloc provider order: CrOS, Mapper4, libdrm, QCOM legacy, fallback. When Mapper4 is available it remains the primary metadata provider for all AHardwareBuffers; HAL `0x124` receives the narrowly scoped four-plane FD0 handling directly inside the Mapper4 provider. Do not wrap Mapper4 inside QCOM or move QCOM ahead of Mapper4 globally.
3. For HAL 0x124, Mapper4 metadata plane FD entries are all mapped to native-handle FD0. The generic Mapper4 `offset == 0` FD-switch heuristic is not used for this vendor-specific format.
4. The common Vulkan Android layout helper permits the four-plane zero-offset signature only when HAL format, DRM fourcc, combined modifier, plane count, per-plane FDs and offset pattern all match. The four FDs must all equal native-handle FD0. Other disjoint/zero-offset layouts remain rejected.
5. The AHB modifier-layout scratch array is four entries. The Vulkan P010 image itself remains two logical planes; `TU_MAX_PLANE_COUNT` and `tu_image.layout[3]` storage are not enlarged.
6. FDL receives the QTI metadata offsets (planes 2 and 3) paired with the image pitches (planes 0 and 1):
   - Y: metadata offset 0, data offset computed by FDL as 4096.
   - UV: metadata offset 36864, data offset computed by FDL as 40960.
7. This FDL remapping is additionally scoped to Android HardwareBuffer images, combined DX UBWC modifier, P010 Vulkan format and a non-null explicit plane layout. Normal explicit-layout P010 images are not affected.
8. `QCOM_TIGHT` / TP10 remains explicitly rejected rather than reinterpreted as P010.

No second image BO or extra UBWC IOVA is created. FD1 remains the vendor-private Gralloc metadata sidecar.

## Latest CI result

Latest source commit: `637287851b1c970e6775cc4bbca742651f5c1d49`  
GitHub Actions run: [#39](https://github.com/yefengaloe/-/actions/runs/52604424779) — successful.  
Checks: patch validation, QCOM P010 FD mapping, exact four-plane validation, separate AHB scratch capacity, AHB-only FDL remapping, Mapper4 build graph, Android AArch64 ELF, Android HAL `HMI` symbol and SONAME all passed.

Final `vulkan.adreno.so` SHA-256:

`5bbe938aa140230b21468b573b652b908a187c05079ee10f670123f78a0f1a2b`

The artifact is a standalone Android Vulkan HAL payload, not a full KernelSU module. It has not yet been installed and validated on the K60. CI success proves source application, cross-compilation and ELF checks; it does not prove runtime AHB memory import, image binding, view/sampler creation, real buffer sampling or resolution of the original Bilibili Dolby Vision RenderEngine crash.

## Stable-driver reproduction after reverting the first candidate

A K60 AHB probe v4 was run after reverting to the previously working system driver. It confirms the currently mapped HAL is the Mesa Turnip driver from the pinned base commit, not Qualcomm's stock driver:

- Mapped module: `/vendor/lib64/hw/vulkan.adreno.so`
- `DEVICE_NAME=Turnip Adreno (TM) 725`
- `DEVICE_API=1.4.370`
- `DEVICE_DRIVER_ID=18`
- `DEVICE_DRIVER_NAME=turnip Mesa driver`
- `DEVICE_DRIVER_INFO=Mesa 27.0.0-devel (git-8e3d04e2f4)`
- `AHB_VK_RAW_PROPERTIES_RESULT=0`; allocation size 57344; memory type bits 0x7.
- For HAL `0x124`, `AHB_VK_FORMAT_PROPERTIES_RESULT=-1000072003` (`VK_ERROR_INVALID_EXTERNAL_HANDLE`).

This reproduces the failure on the known-good/base Turnip driver. Mesa's AHB format-properties path first validates GPU usage and layer count, then for an unknown HAL format calls `u_gralloc_get_buffer_basic_info()`; if successful it maps DRM fourcc, then calls `u_gralloc_get_buffer_color_info()`. Either metadata query can return this error. The next diagnostic is logcat capture around this exact v4 call to distinguish the basic-info failure from the color-info failure. The existing P010 AHB patch specifically routes HAL `0x11f/0x124` metadata queries through Mapper4, leaving normal QCOM buffers on the QCOM provider.

Important correction to driver-loading analysis: AOSP's Vulkan loader constructs the HAL filename as `vulkan.<property>.so`, opens that module in the SP-HAL namespace, then checks the `HMI` symbol and `HWVULKAN_HARDWARE_MODULE_ID`. The inspected loader source does not enforce that ELF DT_SONAME must equal the HAL filename. Therefore, the SONAME patch in the candidate is a packaging consistency improvement, not a proven explanation for the prior black-screen regression. The prior probe reporting Qualcomm Adreno 730 / Vulkan 1.1.128 means it did not execute the expected Turnip path; the precise reason remains unproven.

## Next device validation

After staging this exact binary through a recoverable driver override and confirming its active SHA-256, rerun the existing `k60-ahbprobe-v3` against HAL `0x124`. Required success results are:

- `AHB_VK_FORMAT_PROPERTIES_RESULT=0`
- `AHB_VK_IMAGE_CREATE_RESULT=0`
- `AHB_VK_IMPORT_MEMORY_RESULT=0`
- `AHB_VK_BIND_IMAGE_RESULT=0`
- `AHB_VK_YCBCR_CONVERSION_RESULT=0`
- `AHB_VK_IMAGE_VIEW_RESULT=0`
- `AHB_VK_SAMPLER_RESULT=0`

Only after these pass should the next step be a controlled Bilibili Dolby Vision playback test with logcat capture. Preserve the known-good driver for rollback. Do not replace vendor files directly or treat the standalone artifact as an installable KernelSU module.


## Regression correction for the next candidate

The first device-tested candidate used an experimental QCOM-first provider order and a hybrid QCOM-to-Mapper4 wrapper. It passed the small P010 AHB import probe and stopped the Bilibili Dolby Vision soft reboot, but the user still observed System UI rendering failures (icons enlarge without completing the launch transition; Recents and Quick Settings render black). The global provider-order change is the leading suspect because it changes metadata lookup for ordinary AHardwareBuffers as well as video buffers. The next build restores Mesa's upstream Mapper4-first order and removes both experimental QCOM-first/hybrid patches. This revised source has not yet been rebuilt or device-tested; do not install the previous QCOM-first artifact for further UI validation.
