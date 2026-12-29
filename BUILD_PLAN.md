# Redmi K60 Turnip P010 regression isolation

Target: Redmi K60 / mondrian / SM8475 / Adreno 730  
Android: 15 / API 35 / ARM64 / KGSL  
Pinned Mesa baseline: `8e3d04e2f43534626f4da7ebb71e363e4bc3071c` (27.0.0-devel)

## Test method

All candidates are built from the same pinned Mesa 27.0 source. Test them incrementally so each candidate adds exactly one pair of changes to the previous passing candidate. Do not merge the experimental branches into `main` until the device regression is isolated.

| Group | Changes | Status |
|---|---|---|
| Group 1 | (1) Qualcomm HAL 0x11f/0x124 P010 recognition, including the K60 HAL 0x124 + exact QCOM_COMPRESSED|QCOM_DX AHB-to-Vulkan-P010 mapping; (2) Mesa MR !45721 Turnip/Freedreno P010 hardware-format support | Current candidate |
| Group 2 | (3) Android 15 Mapper4 AIDL v4 compatibility; (4) HAL 0x124 four-plane FD0 mapping, keeping FD1 as private metadata | Not included yet |
| Group 3 | (5) K60 four-plane UBWC layout validation and four-plane modifier scratch capacity; (6) FDL Y/UV metadata-offset remapping | Not included yet |

Group 1 intentionally excludes the Mapper4 AIDL v4 compatibility patch, the four-plane FD0 mapping, the special four-plane validation/scratch-array changes, and the FDL metadata-offset remapping. It uses the pinned Mesa Android-stub Gralloc build path, with no VNDK Mapper4 provider injection.

The Group 1 build recipe verifies the exact changed Mesa source-file set. Only the Qualcomm P010 recognition files and the eight files from MR !45721 are allowed to differ from the pinned upstream commit.

## Device test for Group 1

For this first test, do not play Dolby Vision. Test ordinary UI paths only:
1. Boot and unlock.
2. Open several apps and return to the launcher.
3. Open Recents and switch apps.
4. Pull down Quick Settings / notification shade.
5. Repeat app launch/close cycles and observe black frames or horizontal bands.

Record separately whether the launcher transition, Recents, Quick Settings, and app content are normal. Keep the currently recoverable driver ready for rollback.

A successful CI build proves patch application, compilation and ELF packaging only. It does not prove runtime correctness on the K60.