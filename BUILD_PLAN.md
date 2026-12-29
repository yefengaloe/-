# Redmi K60 Turnip P010_UBWC AHardwareBuffer fix

Target: Redmi K60 / mondrian / SM8475 / Adreno 730  
Android: 15 / API 35 / ARM64 / KGSL  
Mesa base: `8e3d04e2f43534626f4da7ebb71e363e4bc3071c` (27.0.0-devel)  
P010 hardware support: Mesa MR !45721  
Build toolchain: NDK r27d + Android 15 VNDK v34 (AIDL/HIDL Mapper4)

## Device-observed K60 HAL 0x124 layout

A read-only Mapper4 probe ran on the actual device using a 128x128 `HAL_PIXEL_FORMAT_YCbCr_420_P010_UBWC` AHardwareBuffer. Mapper4 returned:

- DRM fourcc: `DRM_FORMAT_NV12` (`0x3231564e`)
- DRM modifier: `0x0500000000000003` = `QCOM_COMPRESSED | QCOM_DX`
- Plane count: 4
- Native handle FDs: FD0 size 57344; FD1 size 32768; distinct DMA-BUF objects.
- Plane 0: offset 4096, stride 256, size 32768; Y data.
- Plane 1: offset 40960, stride 256, size 16384; UV data.
- Plane 2: offset 0, stride 64, size 4096; QTI metadata component; Y UBWC metadata.
- Plane 3: offset 36864, stride 64, size 4096; QTI metadata component; UV UBWC metadata.

The four logical DRM planes all belong to the primary image allocation FD0. In Qualcomm's private handle, FD1 is the separate `fd_metadata` sidecar used for private `MetaData_t`; it is not the backing storage for DRM modifier planes. The four image-plane regions exactly cover FD0:
`[0,4096) metadata Y`, `[4096,36864) Y data`, `[36864,40960) metadata UV`, `[40960,57344) UV data`.

## Fix implemented in the build recipe

1. Keep the Qualcomm P010 UBWC four-plane metadata from Mapper4, including the combined DX modifier.
2. In the Mapper4 provider, HAL 0x124 maps all four `u_gralloc_buffer_basic_info.fds[]` entries to native-handle FD0. This avoids Mesa's generic `offset == 0` FD-switch heuristic incorrectly assigning QTI metadata planes to FD1.
3. In the common Vulkan Android layout helper, allow the zero-offset plane only for the narrowly validated HAL 0x124 + NV12 + QCOM_COMPRESSED|QCOM_DX + four-plane signature, with all plane FDs equal to FD0. Other disjoint/zero-offset layouts remain rejected.
4. Keep `TU_MAX_PLANE_COUNT=3` and `tu_image.layout[3]` unchanged: the Vulkan P010 image still has two logical image planes. Add a separate four-entry scratch capacity only for Android DRM modifier layout metadata.
5. For this QCOM P010 DX layout, pass the QTI metadata-plane offsets (planes 2 and 3) and the image-plane pitches (planes 0 and 1) to FDL. FDL then derives the UBWC metadata regions and image data offsets:
   - Y: metadata offset 0, data offset 4096.
   - UV: metadata offset 36864, data offset 40960.
6. Continue to reject the different `QCOM_TIGHT` / TP10 representation; do not reinterpret it as P010.

No second image BO or extra UBWC IOVA is created. FD1 remains the vendor-private Gralloc metadata sidecar.

## Build status

The GitHub Actions build completed successfully for the above patch set:

- Android AArch64 build: PASS.
- Mapper4 source and dependency in Meson build graph: PASS.
- QCOM P010 four-plane path patch checks: PASS.
- Android Vulkan HAL `HMI` symbol and ELF checks: PASS.
- Driver SHA-256: `bea28588d33346a9ae580baa7a275d46410a8a34aa6e6eeb6a95e7a4d5ef6aba`.

This confirms source application, compilation, and ELF packaging only. It does **not** yet prove successful import/sampling on the K60 or a fix for the original Dolby Vision RenderEngine crash. Device-side Vulkan AHB import, image binding, sampler creation, and an actual Bilibili Dolby Vision playback test remain outstanding.

## Rollback and delivery note

The build output is a standalone Android Vulkan HAL payload (`vulkan.adreno.so`) plus build metadata, not a complete KernelSU module. Preserve the current known-good vendor/Turnip driver and use a controlled rollback path before any device-side test. Do not treat the CI artifact as a ready-to-flash full module.
