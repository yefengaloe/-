# Redmi K60 Turnip P010 / P010_UBWC investigation

Target device: Redmi K60 / mondrian / SM8475 / Adreno 730.
Android target: API 35, ARM64, Bionic, KGSL.
Mesa base: 8e3d04e2f43534626f4da7ebb71e363e4bc3071c (27.0.0-devel).

## Runtime evidence

The device can allocate an AHardwareBuffer with HAL format `0x124` (Qualcomm P010_UBWC). The Vulkan AHB property queries, including the format-properties chain, succeed. `vkCreateImage` succeeds, while `vkAllocateMemory` returns `VK_ERROR_INVALID_EXTERNAL_HANDLE`.

The native handle contains two distinct dma-buf FDs. FD 0 is 57344 bytes, matching the Vulkan AHB allocation size; FD 1 is 32768 bytes. Qualcomm's Gralloc implementation allocates FD 1 separately for its ordinary `MetaData_t` sideband. It is not the UBWC image-metadata storage and must not be imported as an image plane.

## Root cause in the source path

Qualcomm Mapper4 reports four inline plane-layout sections for P010_UBWC, in this order: Y data, UV data, Y metadata, UV metadata. The image data and UBWC metadata sections are all inside FD 0.

Mesa's generic Mapper4 implementation increments `fd_index` whenever a non-first plane has offset zero. For Qualcomm's Y-metadata section, that heuristic mistakes the inline zero offset for a new dma-buf and assigns the metadata records to FD 1. The Vulkan common helper also rejects any zero-offset plane as disjoint. The Turnip image layout path separately creates explicit Y/UV plane FDL layouts but does not stitch the UV layout after Y for this imported single-BO UBWC arrangement.

## Narrow P010_UBWC handling added on the feature branch

Only the exact combination HAL `0x124`, DRM `NV12`, and modifier `QCOM_COMPRESSED | QCOM_DX` is special-cased:

1. Mapper4 validates the expected four-entry Qualcomm layout signature, then reports two logical Vulkan planes with both FDs referencing native-handle FD 0. It uses only the Y and UV pixel-plane pitches. FD 1 remains untouched.
2. The common Vulkan helper permits zero offsets only when the format/modifier match the Qualcomm P010_UBWC special case, there are exactly two planes, and both planes reference the same valid FD. Other disjoint imports remain rejected.
3. Turnip calls the existing `fdl6_layout_multiplanar_image()` helper for this external P010 format. That helper stitches UV after Y's UBWC metadata and pixel data, preserving the correct inline offsets used by FDL texture views.

The patch deliberately does not increase `TU_MAX_PLANE_COUNT`, import FD 1, remove the general disjoint-plane check, or add a background/runtime workaround.

## Validation status

The feature-branch CI build must pass all source guards and compile the Android ARM64 Vulkan HAL before any device test. A successful build is not proof that the Dolby Vision path is fixed; device validation must still confirm AHB memory import and playback without SurfaceFlinger RenderEngine aborts. Keep the known-good driver as rollback baseline until that test is complete.
