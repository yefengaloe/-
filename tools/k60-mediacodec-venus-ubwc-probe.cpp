#include <aidl/android/hardware/graphics/common/PlaneLayout.h>
#include <android/hardware/graphics/mapper/4.0/IMapper.h>
#include <android/hardware_buffer.h>
#include <android/native_window.h>
#include <media/NdkImage.h>
#include <media/NdkImageReader.h>
#include <media/NdkMediaCodec.h>
#include <media/NdkMediaExtractor.h>
#include <media/NdkMediaFormat.h>
#include <cutils/native_handle.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <gralloctypes/Gralloc4.h>
#include <inttypes.h>
#include <stdint.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include <string>
#include <vector>

using android::hardware::graphics::mapper::V4_0::Error;
using android::hardware::graphics::mapper::V4_0::IMapper;
using MetadataType = IMapper::MetadataType;
using get_native_handle_fn = const native_handle_t *(*)(const AHardwareBuffer *);

static Error get_metadata(const android::sp<IMapper> &mapper,
                          const native_handle_t *handle,
                          const MetadataType &type,
                          android::hardware::hidl_vec<uint8_t> *metadata)
{
   Error error = Error::NONE;
   auto ret = mapper->get(const_cast<native_handle_t *>(handle), type,
      [&](const auto &get_error, const auto &get_metadata) {
         error = get_error;
         *metadata = get_metadata;
      });
   if (!ret.isOk())
      error = Error::NO_RESOURCES;
   return error;
}

static void print_fd(int index, int fd)
{
   struct stat st = {};
   printf("FD_%d=%d", index, fd);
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
   puts("");
}

static int dump_buffer(const android::sp<IMapper> &mapper,
                       get_native_handle_fn get_handle,
                       AImage *image, int frame)
{
   AHardwareBuffer *buffer = nullptr;
   media_status_t st = AImage_getHardwareBuffer(image, &buffer);
   printf("FRAME_%d_AIMAGE_GET_AHB=%d\n", frame, st);
   if (st != AMEDIA_OK || !buffer)
      return -1;

   AHardwareBuffer_Desc desc = {};
   AHardwareBuffer_describe(buffer, &desc);
   printf("FRAME_%d_AHB_DESC width=%u height=%u layers=%u format=0x%x stride=%u usage=0x%" PRIx64 "\n",
          frame, desc.width, desc.height, desc.layers, desc.format,
          desc.stride, (uint64_t)desc.usage);

   const native_handle_t *handle = get_handle(buffer);
   if (!handle || handle->numFds < 0 || handle->numFds > 32 ||
       handle->numInts < 0 || handle->numInts > 4096) {
      printf("FRAME_%d_NATIVE_HANDLE=INVALID\n", frame);
      return -1;
   }

   printf("FRAME_%d_NATIVE_HANDLE_VERSION=%d NUM_FDS=%d NUM_INTS=%d\n",
          frame, handle->version, handle->numFds, handle->numInts);
   for (int i = 0; i < handle->numInts; ++i)
      printf("FRAME_%d_INT_%d=0x%08x\n", frame, i,
             (uint32_t)handle->data[handle->numFds + i]);
   for (int i = 0; i < handle->numFds; ++i)
      print_fd(i, handle->data[i]);

   android::hardware::hidl_vec<uint8_t> encoded;
   uint32_t fourcc = 0;
   Error error = get_metadata(mapper, handle,
      android::gralloc4::MetadataType_PixelFormatFourCC, &encoded);
   printf("FRAME_%d_FOURCC_GET_ERROR=%d\n", frame, (int)error);
   if (error == Error::NONE) {
      auto rc = android::gralloc4::decodePixelFormatFourCC(encoded, &fourcc);
      printf("FRAME_%d_FOURCC_DECODE=%d VALUE=0x%08x\n", frame, rc, fourcc);
   }

   encoded.resize(0);
   uint64_t modifier = 0;
   error = get_metadata(mapper, handle,
      android::gralloc4::MetadataType_PixelFormatModifier, &encoded);
   printf("FRAME_%d_MODIFIER_GET_ERROR=%d\n", frame, (int)error);
   if (error == Error::NONE) {
      auto rc = android::gralloc4::decodePixelFormatModifier(encoded, &modifier);
      printf("FRAME_%d_MODIFIER_DECODE=%d VALUE=0x%016" PRIx64 "\n",
             frame, rc, modifier);
   }

   encoded.resize(0);
   uint64_t allocation_size = 0;
   error = get_metadata(mapper, handle,
      android::gralloc4::MetadataType_AllocationSize, &encoded);
   printf("FRAME_%d_ALLOCATION_SIZE_GET_ERROR=%d\n", frame, (int)error);
   if (error == Error::NONE) {
      auto rc = android::gralloc4::decodeAllocationSize(encoded, &allocation_size);
      printf("FRAME_%d_ALLOCATION_SIZE_DECODE=%d VALUE=%" PRIu64 "\n",
             frame, rc, allocation_size);
   }

   encoded.resize(0);
   error = get_metadata(mapper, handle,
      android::gralloc4::MetadataType_PlaneLayouts, &encoded);
   printf("FRAME_%d_PLANES_GET_ERROR=%d\n", frame, (int)error);
   if (error == Error::NONE) {
      std::vector<aidl::android::hardware::graphics::common::PlaneLayout> layouts;
      auto rc = android::gralloc4::decodePlaneLayouts(encoded, &layouts);
      printf("FRAME_%d_PLANES_DECODE=%d COUNT=%zu\n", frame, rc, layouts.size());
      for (size_t i = 0; rc == android::OK && i < layouts.size(); ++i) {
         const auto &p = layouts[i];
         printf("FRAME_%d_PLANE_%zu offset=%" PRId64 " stride=%" PRId64
                " total_size=%" PRId64 " width_samples=%" PRId64
                " height_samples=%" PRId64 " sample_increment_bits=%" PRId64 "\n",
                frame, i, p.offsetInBytes, p.strideInBytes, p.totalSizeInBytes,
                p.widthInSamples, p.heightInSamples, p.sampleIncrementInBits);
         for (size_t j = 0; j < p.components.size(); ++j) {
            const auto &c = p.components[j];
            printf("FRAME_%d_PLANE_%zu_COMPONENT_%zu name=%s value=%" PRId64
                   " offset_bits=%" PRId64 " size_bits=%" PRId64 "\n",
                   frame, i, j, c.type.name.c_str(), c.type.value,
                   c.offsetInBits, c.sizeInBits);
         }
      }
   }
   return 0;
}

static int64_t now_ms()
{
   struct timespec ts = {};
   clock_gettime(CLOCK_MONOTONIC, &ts);
   return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

int main(int argc, char **argv)
{
   puts("K60_MEDIACODEC_UBWC_PROBE_VERSION=1");
   if (argc < 2) {
      puts("USAGE: k60-mediacodec-venus-ubwc-probe /path/to/video [max_frames]");
      return 2;
   }
   const char *path = argv[1];
   int max_frames = argc > 2 ? atoi(argv[2]) : 8;
   if (max_frames < 1 || max_frames > 32)
      max_frames = 8;
   printf("INPUT_PATH=%s\nMAX_FRAMES=%d\n", path, max_frames);

   auto mapper = IMapper::getService();
   printf("MAPPER4_SERVICE=%s\n", mapper ? "AVAILABLE" : "MISSING");
   if (!mapper)
      return 10;

   void *nativewindow = dlopen("libnativewindow.so", RTLD_NOW | RTLD_LOCAL);
   if (!nativewindow)
      nativewindow = dlopen("libandroid.so", RTLD_NOW | RTLD_LOCAL);
   auto get_handle = nativewindow
      ? reinterpret_cast<get_native_handle_fn>(
           dlsym(nativewindow, "AHardwareBuffer_getNativeHandle"))
      : nullptr;
   printf("AHB_NATIVE_HANDLE_API=%s\n", get_handle ? "AVAILABLE" : "MISSING");
   if (!get_handle)
      return 11;

   AMediaExtractor *extractor = AMediaExtractor_new();
   if (!extractor)
      return 12;
   int source_fd = open(path, O_RDONLY | O_CLOEXEC);
   if (source_fd < 0) {
      printf("SOURCE_OPEN_FAILED errno=%d (%s)\n", errno, strerror(errno));
      return 13;
   }
   struct stat source_stat = {};
   if (fstat(source_fd, &source_stat) != 0 || source_stat.st_size <= 0) {
      printf("SOURCE_FSTAT_FAILED errno=%d (%s) size=%" PRId64 "\n",
             errno, strerror(errno), (int64_t)source_stat.st_size);
      close(source_fd);
      return 13;
   }
   printf("SOURCE_FD_OPEN=OK SIZE=%" PRId64 "\n", (int64_t)source_stat.st_size);
   media_status_t status = AMediaExtractor_setDataSourceFd(
      extractor, source_fd, 0, (int64_t)source_stat.st_size);
   printf("EXTRACTOR_SET_SOURCE_FD=%d\n", status);
   if (status != AMEDIA_OK) {
      close(source_fd);
      return 13;
   }

   ssize_t video_track = -1;
   AMediaFormat *track_format = nullptr;
   const char *mime = nullptr;
   size_t tracks = AMediaExtractor_getTrackCount(extractor);
   printf("TRACK_COUNT=%zu\n", tracks);
   for (size_t i = 0; i < tracks; ++i) {
      AMediaFormat *fmt = AMediaExtractor_getTrackFormat(extractor, i);
      if (fmt && AMediaFormat_getString(fmt, AMEDIAFORMAT_KEY_MIME, &mime) &&
          mime && strncmp(mime, "video/", 6) == 0) {
         video_track = (ssize_t)i;
         track_format = fmt;
         break;
      }
      if (fmt)
         AMediaFormat_delete(fmt);
   }
   printf("VIDEO_TRACK=%zd\n", video_track);
   if (video_track < 0 || !track_format)
      return 14;

   int32_t width = 0, height = 0;
   AMediaFormat_getInt32(track_format, AMEDIAFORMAT_KEY_WIDTH, &width);
   AMediaFormat_getInt32(track_format, AMEDIAFORMAT_KEY_HEIGHT, &height);
   printf("VIDEO_MIME=%s WIDTH=%d HEIGHT=%d\n", mime, width, height);
   if (width <= 0 || height <= 0)
      return 15;
   AMediaExtractor_selectTrack(extractor, (size_t)video_track);

   AImageReader *reader = nullptr;
   uint64_t usage = AHARDWAREBUFFER_USAGE_GPU_SAMPLED_IMAGE;
   status = AImageReader_newWithUsage(width, height, AIMAGE_FORMAT_PRIVATE,
                                      usage, 4, &reader);
   printf("IMAGE_READER_CREATE=%d FORMAT=PRIVATE USAGE=0x%" PRIx64 "\n",
          status, usage);
   if (status != AMEDIA_OK || !reader)
      return 16;
   ANativeWindow *window = nullptr;
   status = AImageReader_getWindow(reader, &window);
   printf("IMAGE_READER_GET_WINDOW=%d\n", status);
   if (status != AMEDIA_OK || !window)
      return 17;

   AMediaCodec *codec = AMediaCodec_createDecoderByType(mime);
   if (!codec)
      return 18;
   media_status_t configure = AMediaCodec_configure(codec, track_format,
                                                     window, nullptr, 0);
   printf("CODEC_CONFIGURE=%d\n", configure);
   AMediaFormat_delete(track_format);
   if (configure != AMEDIA_OK)
      return 19;
   status = AMediaCodec_start(codec);
   printf("CODEC_START=%d\n", status);
   if (status != AMEDIA_OK)
      return 20;

   int frames = 0, input_eos = 0, output_eos = 0;
   int64_t deadline = now_ms() + 30000;
   while (frames < max_frames && !output_eos && now_ms() < deadline) {
      if (!input_eos) {
         ssize_t in = AMediaCodec_dequeueInputBuffer(codec, 10000);
         if (in >= 0) {
            size_t capacity = 0;
            uint8_t *dst = AMediaCodec_getInputBuffer(codec, (size_t)in, &capacity);
            ssize_t sample = AMediaExtractor_readSampleData(extractor, dst, capacity);
            if (sample < 0) {
               AMediaCodec_queueInputBuffer(codec, (size_t)in, 0, 0, 0,
                                            AMEDIACODEC_BUFFER_FLAG_END_OF_STREAM);
               input_eos = 1;
            } else {
               int64_t pts = AMediaExtractor_getSampleTime(extractor);
               uint32_t flags = AMediaExtractor_getSampleFlags(extractor);
               AMediaCodec_queueInputBuffer(codec, (size_t)in, 0,
                                             (size_t)sample, pts, flags);
               AMediaExtractor_advance(extractor);
            }
         }
      }

      AMediaCodecBufferInfo info = {};
      ssize_t out = AMediaCodec_dequeueOutputBuffer(codec, &info, 10000);
      if (out >= 0) {
         if (info.flags & AMEDIACODEC_BUFFER_FLAG_END_OF_STREAM) {
            output_eos = 1;
            AMediaCodec_releaseOutputBuffer(codec, (size_t)out, false);
         } else {
            media_status_t rel = AMediaCodec_releaseOutputBuffer(codec,
                                                                  (size_t)out, true);
            printf("OUTPUT_FRAME_RELEASE index=%zd status=%d pts_us=%" PRId64 "\n",
                   out, rel, info.presentationTimeUs);
            usleep(100000);
            AImage *image = nullptr;
            media_status_t acquire = AImageReader_acquireNextImage(reader, &image);
            printf("IMAGE_ACQUIRE status=%d\n", acquire);
            if (acquire == AMEDIA_OK && image) {
               ++frames;
               printf("FRAME_BEGIN=%d\n", frames);
               dump_buffer(mapper, get_handle, image, frames);
               printf("FRAME_END=%d\n", frames);
               AImage_delete(image);
            }
         }
      } else if (out == AMEDIACODEC_INFO_OUTPUT_FORMAT_CHANGED) {
         AMediaFormat *of = AMediaCodec_getOutputFormat(codec);
         if (of) {
            printf("OUTPUT_FORMAT=%s\n", AMediaFormat_toString(of));
            AMediaFormat_delete(of);
         }
      }
   }
   printf("FRAMES_CAPTURED=%d INPUT_EOS=%d OUTPUT_EOS=%d TIMEOUT=%d\n",
          frames, input_eos, output_eos, now_ms() >= deadline);
   AMediaCodec_stop(codec);
   AMediaCodec_delete(codec);
   AImageReader_delete(reader);
   AMediaExtractor_delete(extractor);
   close(source_fd);
   if (nativewindow)
      dlclose(nativewindow);
   puts("K60_MEDIACODEC_UBWC_PROBE_DONE=1");
   return frames > 0 ? 0 : 21;
}
