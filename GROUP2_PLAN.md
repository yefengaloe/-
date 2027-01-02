# Redmi K60 Turnip — Group 2 isolated candidate

Target: Redmi K60 / mondrian / SM8475 / Adreno 730  
Android: 15 / API 35 / ARM64 / KGSL  
Original reference binary: `vulkan.adreno.so` from repository `main`  
Reference SHA-256: `cb0b54491729a5d88d54872efe9669f061c10118380a9869659dd0ea650f2a16`  
Mesa source baseline used for rebuild: `8e3d04e2f43534626f4da7ebb71e363e4bc3071c` (27.0.0-devel)

## Scope

This branch is an isolated **Group 2 only** candidate. It does not inherit Group 1 runtime patches from the Group 1 branch. The original uploaded binary is retained unchanged and SHA-256 audited by CI. Since items 3 and 4 modify C++ source behavior, the candidate is relinked from the pinned Mesa source rather than modified by byte-patching the ELF.

1. Android 15 Mapper4 AIDL v4 compatibility: adjust the two later ChromaSiting enum cases to stable numeric enum casts so the Android 15 VNDK v34 headers compile.
2. HAL `0x124` four-plane FD0 mapping: preserve the Mapper4-reported four layouts, but bind all four plane FD entries to native-handle FD0. FD1 remains the private Gralloc metadata sidecar.

## Explicit exclusions

- Group 1: Qualcomm HAL `0x11f / 0x124` P010 format recognition and Mesa MR !45721.
- Group 3: K60-specific four-plane `vk_android` layout validation, four-plane modifier scratch array, and FDL Y/UV metadata-offset remapping.
- No global Gralloc provider reordering or QCOM-first wrapper. Upstream Mapper4-before-QCOM order is validated unchanged.

## Build and validation

The build uses Android 15 VNDK v34 headers/libraries and platform libc++ ABI for the real Mapper4 provider. CI verifies the original uploaded binary's exact SHA-256, the exact runtime source patch allowlist, the Mapper4 source in the Meson build graph, AArch64/HMI/SONAME, and absence of `libc++_shared.so`.

A successful CI build does not prove device runtime stability. Device testing should focus on launcher transitions, app launch/switching, Recents, Quick Settings, notification shade, and ordinary app rendering. Keep the known-good original driver ready for rollback. Do not test Dolby Vision in this stage.
