# Redmi K60 Turnip P010 build

Target device: Redmi K60 / mondrian / SM8475 / Adreno 730.
Android target: API 35, ARM64, Bionic, KGSL.
Mesa base: 8e3d04e2f43534626f4da7ebb71e363e4bc3071c (27.0.0-devel).
Required display compatibility: legacy Qualcomm Gralloc + Mapper 4.0; do not enable an IMapper5-only backend.

The build must apply two independent fixes:
1. Recognize Qualcomm HAL P010 (0x11f) and P010 UBWC (0x124) as DRM_FORMAT_P010 and treat the format as two logical planes while preserving the Qualcomm modifier query.
2. Apply Mesa Turnip P010 Vulkan/FDL support from MR !45721.

The build is not considered usable until the exact base commit is checked, both patches apply cleanly, the Android ARM64 library compiles, and ELF architecture plus required Vulkan entry points are verified.

A standalone driver artifact is not automatically a replacement for the user's complete KernelSU module. Module repacking must preserve the existing module contents and ID.
