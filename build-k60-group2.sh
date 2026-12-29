#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$ROOT/work"
OUT="$ROOT/out"
MESA_REPO="https://gitlab.freedesktop.org/mesa/mesa.git"
MESA_REF="8e3d04e2f43534626f4da7ebb71e363e4bc3071c"
NDK_VERSION="r27d"
ANDROID_API="35"
VNDK_TAG="android-15.0.0_r27"
VNDK_ARCHIVE_URL="https://android.googlesource.com/platform/prebuilts/vndk/v34/+archive/refs/tags/$VNDK_TAG/arm64.tar.gz"
VNDK_TAG="android-15.0.0_r27"
VNDK_ARCHIVE_URL="https://android.googlesource.com/platform/prebuilts/vndk/v34/+archive/refs/tags/$VNDK_TAG/arm64.tar.gz"
mkdir -p "$WORK" "$OUT"
WORK="$(cd "$WORK" && pwd)"
OUT="$(cd "$OUT" && pwd)"

die() { echo "ERROR: $*" >&2; exit 1; }
log() { echo "::group::$*"; }

command -v git >/dev/null || die "git missing"
command -v curl >/dev/null || die "curl missing"
command -v unzip >/dev/null || die "unzip missing"
command -v zip >/dev/null || die "zip missing"
command -v meson >/dev/null || die "meson missing"
command -v ninja >/dev/null || die "ninja missing"
command -v glslangValidator >/dev/null || die "glslangValidator missing"
command -v patchelf >/dev/null || die "patchelf missing"
command -v tar >/dev/null || die "tar missing"
command -v pkg-config >/dev/null || die "pkg-config missing"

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


# Group 2 item 3: Android 15 Mapper4 AIDL v4 enum compatibility.
# 3.4. Keep Mesa 27's Mapper4 source compatible with Android 15 AIDL v4.
# ChromaSiting values 4/5 were added to the later AIDL v5 API; Android 15
# VNDK v34 exposes AIDL v4 headers, so spell those stable numeric values
# explicitly rather than referring to enumerators absent from the v34 header.
python3 - "$MESA/src/util/u_gralloc/u_gralloc_imapper4_api.cpp" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
replacements = {
    "case ChromaSiting::COSITED_VERTICAL:": "case static_cast<ChromaSiting>(4):",
    "case ChromaSiting::COSITED_BOTH:": "case static_cast<ChromaSiting>(5):",
}
for old, new in replacements.items():
    if s.count(old) != 1:
        raise SystemExit(f"Expected one Android 16-only enum reference: {old}; found {s.count(old)}")
    s = s.replace(old, new, 1)
p.write_text(s, encoding="utf-8")
print("MAPPER4_CHROMA_SITING_AIDL_V4_COMPAT=PASS")
PY
grep -q 'static_cast<ChromaSiting>(4)' "$MESA/src/util/u_gralloc/u_gralloc_imapper4_api.cpp" || die "AIDL v4 ChromaSiting compatibility patch missing"
grep -q 'static_cast<ChromaSiting>(5)' "$MESA/src/util/u_gralloc/u_gralloc_imapper4_api.cpp" || die "AIDL v4 ChromaSiting compatibility patch missing"

# Group 2 item 4: HAL 0x124 Mapper4 four-plane primary FD mapping.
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


# Group 2 source-scope guard: only the Mapper4 implementation and its Meson
# build dependency may differ from the pinned upstream Mesa tree.
python3 - "$MESA" <<'PY'
import pathlib, subprocess, sys
root = pathlib.Path(sys.argv[1])
changed = set(subprocess.check_output(
    ["git", "-C", str(root), "diff", "--name-only"], text=True
).splitlines())
expected = {
    "meson.build",
    "src/util/u_gralloc/u_gralloc_imapper4_api.cpp",
}
if changed != expected:
    raise SystemExit(
        "GROUP2_SOURCE_SCOPE_FAIL: unexpected=" + ", ".join(sorted(changed - expected)) +
        "; missing=" + ", ".join(sorted(expected - changed))
    )

mapper = (root / "src/util/u_gralloc/u_gralloc_imapper4_api.cpp").read_text()
required = [
    "static_cast<ChromaSiting>(4)",
    "static_cast<ChromaSiting>(5)",
    "if (hnd->hal_format == 0x124)",
    "layouts.size() != 4",
    "out->fds[i] = hnd->handle->data[0]",
]
for token in required:
    if token not in mapper:
        raise SystemExit("GROUP2_PATCH_CONTENT_FAIL: " + token)

# Confirm that Group 1 and Group 3 runtime changes are absent.
checks = {
    "src/util/u_gralloc/u_gralloc_internal.c": (
        "{0x11f, YCbCr, 4, DRM_FORMAT_P010}",
        "{0x124, YCbCr, 4, DRM_FORMAT_P010}",
    ),
    "src/vulkan/runtime/vk_android.c": (
        "QCOM P010_UBWC HAL 0x124 mapped to Vulkan P010",
        "qcom_p010_ubwc",
    ),
    "src/freedreno/vulkan/tu_image.cc": (
        "qcom_p010_ahb_dx",
        "plane_layouts[i + 2].offset",
    ),
    "src/freedreno/vulkan/tu_device.cc": (
        "TU_MAX_DRM_FORMAT_MODIFIER_PLANES",
    ),
    "src/freedreno/vulkan/tu_image.h": (
        "TU_MAX_DRM_FORMAT_MODIFIER_PLANES",
    ),
}
for rel, tokens in checks.items():
    data = (root / rel).read_text()
    for token in tokens:
        if token in data:
            raise SystemExit("GROUP1_OR_GROUP3_PATCH_LEAK: " + rel + ": " + token)

print("GROUP2_SOURCE_SCOPE=PASS (runtime patch limited to Mapper4 AIDL v4 + HAL 0x124 FD0)")
PY
git -C "$MESA" diff --check
echo "GROUP2_PATCH_VALIDATION=PASS"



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


# Audit the exact uploaded baseline from the repository before emitting a new HAL.
BASELINE_SO="$ROOT/vulkan.adreno.so"
EXPECTED_BASELINE_SHA256="cb0b54491729a5d88d54872efe9669f061c10118380a9869659dd0ea650f2a16"
[[ -s "$BASELINE_SO" ]] || die "User-uploaded original vulkan.adreno.so is missing"
BASELINE_SHA256="$(sha256sum "$BASELINE_SO" | awk '{print $1}')"
[[ "$BASELINE_SHA256" == "$EXPECTED_BASELINE_SHA256" ]] || die "Uploaded baseline SHA-256 mismatch: $BASELINE_SHA256"
"$NDK_BIN/llvm-readelf" -h "$BASELINE_SO" | grep -q 'AArch64' || die "Uploaded baseline is not ELF AArch64"
"$NDK_BIN/llvm-nm" -D --defined-only "$BASELINE_SO" | awk '{print $NF}' | grep -Fxq 'HMI' || die "Uploaded baseline does not export HMI"
echo "USER_UPLOADED_BASELINE_AUDIT=PASS"
echo "USER_BASELINE_SO_SHA256=$BASELINE_SHA256"
echo "USER_BASELINE_SO_SIZE=$(stat -c %s "$BASELINE_SO")"
"$NDK_BIN/llvm-readelf" -n "$BASELINE_SO" | grep -F 'Build ID' || true

# Build only the Vulkan HAL shared object, with the real Android 15 Mapper4
# implementation enabled. No Group 1 or Group 3 patches are applied.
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
echo "GROUP2_MAPPER4_BUILD_GRAPH=PASS"
ninja -C "$MESA/build" -j2 src/freedreno/vulkan/libvulkan_freedreno.so
ninja -C "$MESA/build" -j2 install

# Validate the produced HAL and its runtime dependencies.
LIB="$(find "$WORK/install" -type f -name 'libvulkan_freedreno.so' -print -quit)"
[[ -n "$LIB" && -s "$LIB" ]] || die "libvulkan_freedreno.so was not installed"
READELF="$NDK_BIN/llvm-readelf"
"$READELF" -h "$LIB" | grep -q 'AArch64' || die "Output is not ELF AArch64"
"$NDK_BIN/llvm-nm" -D --defined-only "$LIB" | awk '{print $NF}' | grep -Fxq 'HMI' || die "Android Vulkan HAL HMI missing"
"$READELF" -d "$LIB" | grep -q 'SONAME' || die "ELF SONAME missing"
if "$READELF" -d "$LIB" | grep -Fq 'Shared library: [libc++_shared.so]'; then
    die "HAL depends on app-private libc++_shared.so"
fi
if ! "$READELF" -d "$LIB" | grep -Fq 'Shared library: [libc++.so]'; then
    die "Mapper4 platform libc++.so dependency is missing"
fi
echo "ANDROID_CXX_RUNTIME=PASS (platform libc++.so; no libc++_shared.so)"
echo "ANDROID_HAL_SYMBOLS=PASS (HMI)"

cp "$LIB" "$OUT/vulkan.adreno.so"
cp "$LIB" "$OUT/libvulkan_freedreno.so"
patchelf --set-soname vulkan.adreno.so "$OUT/vulkan.adreno.so"
"$READELF" -d "$OUT/vulkan.adreno.so" | grep -Fq 'Library soname: [vulkan.adreno.so]' || die "Android HAL SONAME mismatch"
echo "ANDROID_HAL_SONAME=PASS (vulkan.adreno.so)"

cat > "$OUT/build-info.txt" <<INFO
Device target: Redmi K60 / mondrian / SM8475 / Adreno 730
Android target API: $ANDROID_API
ABI: arm64-v8a (AArch64)
Kernel backend: KGSL
Original user-uploaded baseline SHA-256: $BASELINE_SHA256
Original user-uploaded baseline size: $(stat -c %s "$BASELINE_SO")
Mesa source baseline: $ACTUAL (27.0.0-devel)
NDK: $NDK_VERSION
Android build interface: Android 15 VNDK v34 / Mapper4 and Gralloc4 metadata API
Group 2 runtime modifications only:
  (3) Mapper4 Android 15 AIDL v4 ChromaSiting enum compatibility.
  (4) HAL 0x124 Mapper4 four-plane FD mapping: all four plane FDs use native_handle FD0.
Excluded: Group 1 P010 format recognition and MR !45721; Group 3 four-plane vk_android validation, scratch-array capacity, and FDL Y/UV metadata offset remapping.
C++ runtime: platform libc++.so (std::__1 ABI); no libc++_shared.so dependency.
The uploaded original .so is audited as the baseline reference; this output is rebuilt from the pinned Mesa source because source-level changes cannot be safely applied by editing ELF bytes.
Package: standalone Android Vulkan HAL payload, not a full KernelSU module.
INFO
(
  cd "$OUT"
  zip -9 -q "K60_Turnip_Group2_Mesa27.0_8e3d04e.zip" vulkan.adreno.so build-info.txt
)
echo "BUILD_RESULT=PASS"
echo "DRIVER_SHA256=$(sha256sum "$OUT/vulkan.adreno.so" | awk '{print $1}')"
