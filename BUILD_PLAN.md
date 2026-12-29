# Redmi K60 Turnip P010 investigation build

Target device: Redmi K60 / mondrian / SM8475 / Adreno 730.
Android target: API 35, ARM64, Bionic, KGSL.
Mesa base: 8e3d04e2f43534626f4da7ebb71e363e4bc3071c (27.0.0-devel).

## Confirmed build limitation

The current build recipe uses `-Dandroid-stub=true`. Mesa's top-level `meson.build` sets both `dep_android_mapper4` and `dep_android_ui` to `null_dep` when this option is enabled. The resulting library therefore does **not** compile `u_gralloc_imapper4_api.cpp` or `u_gralloc_imapper5_api.cpp`; it only contains the CrOS, libdrm, legacy QCOM, and fallback Gralloc backends.

The earlier description that this artifact supported "legacy Qualcomm Gralloc + Mapper 4.0" was incorrect. Do not treat the current artifact as a complete Mapper 4.0 / modern QTI AHardwareBuffer fix.

## P010 and UBWC requirements

1. The legacy Qualcomm `perform(GET_YUV_PLANE_INFO)` path can identify HAL P010 / P010_UBWC using the YCbCr plane information. The local `0x11f` / `0x124` table entries only affect this legacy path.
2. The Qualcomm Gralloc4 metadata path is different. Qualcomm's reference `GetDRMFormat()` maps `HAL_PIXEL_FORMAT_YCbCr_420_P010_UBWC` to `DRM_FORMAT_NV12` with `DRM_FORMAT_MOD_QCOM_COMPRESSED | DRM_FORMAT_MOD_QCOM_DX`. A Mapper4-enabled Mesa build must preserve and interpret the DX modifier, including selecting the 10-bit Vulkan P010 external format where appropriate.
3. Turnip's current Android AHB image modifier path must be checked for acceptance of `QCOM_COMPRESSED | QCOM_DX`; the existing explicit-modifier validation only handles the uncombined linear and QCOM-compressed values.

The P010 Vulkan/FDL changes from Mesa MR !45721 are necessary for hardware P010 support, but are not sufficient to implement the modern Qualcomm Gralloc4 AHB path.

## Current investigation status

- The device probe identifies the loaded ICD as Mesa Turnip.
- A 128x128 HAL `0x124` AHardwareBuffer can be allocated by the platform.
- `vkGetAndroidHardwareBufferPropertiesANDROID` with format properties returns `VK_ERROR_INVALID_EXTERNAL_HANDLE` on the current build.
- A follow-up probe compares the same AHB query with no format-property pNext chain against the full query. This separates raw AHB/DMA-BUF import from Gralloc format metadata resolution.

A standalone driver artifact is not automatically a replacement for the user's complete KernelSU module. Do not repack or install a new driver until the Mapper4 metadata path and Turnip modifier handling are built and validated.
