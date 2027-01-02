#include <aidl/android/hardware/graphics/common/PlaneLayout.h>
#include <android/hardware/graphics/mapper/4.0/IMapper.h>
#include <android/hardware_buffer.h>
#include <cutils/native_handle.h>
#include <dlfcn.h>
#include <errno.h>
#include <gralloctypes/Gralloc4.h>
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include <string>
#include <vector>

using android::hardware::graphics::mapper::V4_0::Error;
using android::hardware::graphics::mapper::V4_0::IMapper;
using MetadataType = IMapper::MetadataType;

using get_native_handle_fn = const native_handle_t *(*)(const AHardwareBuffer *);

static Error
get_metadata(const android::sp<IMapper> &mapper,
             const native_handle_t *handle,
             const MetadataType &type,
             android::hardware::hidl_vec<uint8_t> *metadata)
{
   Error error = Error::NONE;
   auto *native_handle = const_cast<native_handle_t *>(handle);
   auto ret = mapper->get(native_handle, type,
      [&](const auto &get_error, const auto &get_metadata) {
         error = get_error;
         *metadata = get_metadata;
      });
   if (!ret.isOk())
      error = Error::NO_RESOURCES;
   return error;
}

static void
print_fd(const char *prefix, int index, int fd)
{
   struct stat st = {};
   printf("%s_FD_%d=%d", prefix, index, fd);
   if (fd >= 0 && fstat(fd, &st) == 0) {
      printf(" DEV=%" PRIu64 " INO=%" PRIu64 " SIZE=%" PRId64,
             (uint64_t)st.st_dev, (uint64_t)st.st_ino, (int64_t)st.st_size);
      off_t end = lseek(fd, 0, SEEK_END);
      if (end >= 0)
         printf(" LSEEK_SIZE=%" PRId64, (int64_t)end);
      else
         printf(" LSEEK_ERRNO=%d", errno);
   } else {
      printf(" FSTAT_ERRNO=%d", errno);
   }
   printf("\n");
}

int main()
{
   puts("K60_AHB_VENUS_UBWC_PROBE_VERSION=1");

   auto mapper = IMapper::getService();
   printf("MAPPER4_SERVICE=%s\n", mapper ? "AVAILABLE" : "MISSING");
   if (!mapper)
      return 10;

   AHardwareBuffer_Desc request = {};
   request.width = 128;
   request.height = 128;
   request.layers = 1;
   request.format = 0x7fa30c06;
   request.usage = AHARDWAREBUFFER_USAGE_GPU_SAMPLED_IMAGE |
                   AHARDWAREBUFFER_USAGE_GPU_COLOR_OUTPUT;

   printf("AHB_IS_SUPPORTED=%d\n", AHardwareBuffer_isSupported(&request));
   AHardwareBuffer *buffer = nullptr;
   int alloc_result = AHardwareBuffer_allocate(&request, &buffer);
   printf("AHB_ALLOC_RESULT=%d\n", alloc_result);
   if (alloc_result != 0 || !buffer)
      return 11;

   AHardwareBuffer_Desc actual = {};
   AHardwareBuffer_describe(buffer, &actual);
   printf("AHB_DESC width=%u height=%u layers=%u format=0x%x stride=%u usage=0x%" PRIx64 "\n",
          actual.width, actual.height, actual.layers, actual.format,
          actual.stride, (uint64_t)actual.usage);

   void *nativewindow = dlopen("libnativewindow.so", RTLD_NOW | RTLD_LOCAL);
   if (!nativewindow)
      nativewindow = dlopen("libandroid.so", RTLD_NOW | RTLD_LOCAL);
   auto get_handle = nativewindow
      ? reinterpret_cast<get_native_handle_fn>(
           dlsym(nativewindow, "AHardwareBuffer_getNativeHandle"))
      : nullptr;
   printf("AHB_NATIVE_HANDLE_API=%s\n", get_handle ? "AVAILABLE" : "MISSING");
   if (!get_handle) {
      AHardwareBuffer_release(buffer);
      if (nativewindow)
         dlclose(nativewindow);
      return 12;
   }

   const native_handle_t *handle = get_handle(buffer);
   if (!handle || handle->numFds < 0 || handle->numFds > 32 ||
       handle->numInts < 0 || handle->numInts > 4096) {
      puts("AHB_NATIVE_HANDLE=INVALID");
      AHardwareBuffer_release(buffer);
      dlclose(nativewindow);
      return 13;
   }

   printf("AHB_NATIVE_HANDLE_VERSION=%d NUM_FDS=%d NUM_INTS=%d\n",
          handle->version, handle->numFds, handle->numInts);
   for (int i = 0; i < handle->numInts; ++i)
      printf("AHB_INT_%d=0x%08x\n", i, (uint32_t)handle->data[handle->numFds + i]);
   for (int i = 0; i < handle->numFds; ++i)
      print_fd("AHB", i, handle->data[i]);

   android::hardware::hidl_vec<uint8_t> encoded;
   uint32_t fourcc = 0;
   Error error = get_metadata(mapper, handle,
      android::gralloc4::MetadataType_PixelFormatFourCC, &encoded);
   printf("MAPPER4_FOURCC_GET_ERROR=%d\n", static_cast<int>(error));
   if (error == Error::NONE) {
      auto status = android::gralloc4::decodePixelFormatFourCC(encoded, &fourcc);
      printf("MAPPER4_FOURCC_DECODE_STATUS=%d VALUE=0x%08x\n",
             status, fourcc);
   }

   encoded.resize(0);
   uint64_t modifier = 0;
   error = get_metadata(mapper, handle,
      android::gralloc4::MetadataType_PixelFormatModifier, &encoded);
   printf("MAPPER4_MODIFIER_GET_ERROR=%d\n", static_cast<int>(error));
   if (error == Error::NONE) {
      auto status = android::gralloc4::decodePixelFormatModifier(encoded, &modifier);
      printf("MAPPER4_MODIFIER_DECODE_STATUS=%d VALUE=0x%016" PRIx64 "\n",
             status, modifier);
   }

   encoded.resize(0);
   uint64_t allocation_size = 0;
   error = get_metadata(mapper, handle,
      android::gralloc4::MetadataType_AllocationSize, &encoded);
   printf("MAPPER4_ALLOCATION_SIZE_GET_ERROR=%d\n", static_cast<int>(error));
   if (error == Error::NONE) {
      auto status = android::gralloc4::decodeAllocationSize(encoded, &allocation_size);
      printf("MAPPER4_ALLOCATION_SIZE_DECODE_STATUS=%d VALUE=%" PRIu64 "\n",
             status, allocation_size);
   }

   encoded.resize(0);
   error = get_metadata(mapper, handle,
      android::gralloc4::MetadataType_PlaneLayouts, &encoded);
   printf("MAPPER4_PLANE_LAYOUTS_GET_ERROR=%d\n", static_cast<int>(error));
   if (error == Error::NONE) {
      std::vector<aidl::android::hardware::graphics::common::PlaneLayout> layouts;
      auto status = android::gralloc4::decodePlaneLayouts(encoded, &layouts);
      printf("MAPPER4_PLANE_LAYOUTS_DECODE_STATUS=%d COUNT=%zu\n",
             status, layouts.size());

      int fd_index = 0;
      for (size_t i = 0; status == android::OK && i < layouts.size(); ++i) {
         const auto &p = layouts[i];
         /*
          * HAL 0x7fa30c06 is a single-FD Qualcomm UBWC allocation.
          * Its zero-offset metadata plane is not a second FD boundary.
          * Do not apply the generic zero-offset heuristic to this format.
          */
         if (actual.format != 0x7fa30c06 &&
             p.offsetInBytes == 0 && i > 0)
            ++fd_index;

         printf("PLANE_%zu offset=%" PRId64 " stride=%" PRId64
                " total_size=%" PRId64 " width_samples=%" PRId64
                " height_samples=%" PRId64 " sample_increment_bits=%" PRId64
                " fd_index=%d",
                i, p.offsetInBytes, p.strideInBytes, p.totalSizeInBytes,
                p.widthInSamples, p.heightInSamples, p.sampleIncrementInBits,
                fd_index);
         if (fd_index >= 0 && fd_index < handle->numFds) {
            struct stat st = {};
            int fd = handle->data[fd_index];
            if (fstat(fd, &st) == 0)
               printf(" fd=%d fd_dev=%" PRIu64 " fd_ino=%" PRIu64
                      " fd_size=%" PRId64,
                      fd, (uint64_t)st.st_dev, (uint64_t)st.st_ino,
                      (int64_t)st.st_size);
            else
               printf(" fd=%d fd_fstat_errno=%d", fd, errno);
         } else {
            printf(" fd=INVALID");
         }
         printf("\n");

         for (size_t j = 0; j < p.components.size(); ++j) {
            const auto &c = p.components[j];
            printf("PLANE_%zu_COMPONENT_%zu name=%s value=%" PRId64
                   " offset_bits=%" PRId64 " size_bits=%" PRId64 "\n",
                   i, j, c.type.name.c_str(), c.type.value,
                   c.offsetInBits, c.sizeInBits);
         }
      }
   }

   puts("K60_AHB_VENUS_UBWC_PROBE_DONE=1");
   AHardwareBuffer_release(buffer);
   dlclose(nativewindow);
   return 0;
}
