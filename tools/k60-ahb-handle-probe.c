#include <android/hardware_buffer.h>
#include <dlfcn.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

/* native_handle_t ABI view; AHardwareBuffer_getNativeHandle is VNDK-only,
 * so resolve it dynamically instead of linking against a private API.
 */
struct native_handle_view {
    int version;
    int numFds;
    int numInts;
    int data[];
};
typedef const struct native_handle_view *(*get_native_handle_fn)(
    const AHardwareBuffer *);

static void inspect_fd(const char *tag, int fd)
{
    struct stat st;
    if (fd < 0) {
        printf("%s_VALID=0\n", tag);
        return;
    }

    printf("%s_VALID=1\n", tag);
    if (fstat(fd, &st) == 0) {
        printf("%s_DEV=%llu\n", tag, (unsigned long long)st.st_dev);
        printf("%s_INO=%llu\n", tag, (unsigned long long)st.st_ino);
        printf("%s_MODE=0%o\n", tag, (unsigned int)st.st_mode);
        printf("%s_RDEV=%llu\n", tag, (unsigned long long)st.st_rdev);
    } else {
        printf("%s_FSTAT_ERRNO=%d TEXT=%s\n", tag, errno, strerror(errno));
    }

    off_t end = lseek(fd, 0, SEEK_END);
    if (end >= 0) {
        printf("%s_SIZE=%lld\n", tag, (long long)end);
    } else {
        printf("%s_LSEEK_ERRNO=%d TEXT=%s\n", tag, errno, strerror(errno));
    }
}

int main(void)
{
    printf("K60_AHB_HANDLE_PROBE_VERSION=1\n");

    AHardwareBuffer_Desc requested = {
        .width = 128,
        .height = 128,
        .layers = 1,
        .format = 0x124,
        .usage = AHARDWAREBUFFER_USAGE_GPU_SAMPLED_IMAGE |
                 AHARDWAREBUFFER_USAGE_GPU_COLOR_OUTPUT,
        .stride = 0,
    };

#if __ANDROID_API__ >= 29
    printf("AHB_IS_SUPPORTED=%d\n", AHardwareBuffer_isSupported(&requested));
#endif

    AHardwareBuffer *buffer = NULL;
    int result = AHardwareBuffer_allocate(&requested, &buffer);
    printf("AHB_ALLOC_RESULT=%d\n", result);
    if (result != 0 || buffer == NULL) {
        printf("AHB_ALLOC_ERRNO_TEXT=%s\n",
               strerror(result < 0 ? -result : result));
        return 1;
    }

    AHardwareBuffer_Desc actual = {0};
    AHardwareBuffer_describe(buffer, &actual);
    printf("AHB_DESC width=%u height=%u layers=%u format=0x%x stride=%u usage=0x%llx\n",
           actual.width, actual.height, actual.layers, actual.format,
           actual.stride, (unsigned long long)actual.usage);

    void *nativewindow = dlopen("libnativewindow.so", RTLD_NOW | RTLD_LOCAL);
    if (!nativewindow)
        nativewindow = dlopen("libandroid.so", RTLD_NOW | RTLD_LOCAL);
    get_native_handle_fn get_handle = nativewindow
        ? (get_native_handle_fn)dlsym(nativewindow, "AHardwareBuffer_getNativeHandle")
        : NULL;
    printf("AHB_NATIVE_HANDLE_API=%s\n", get_handle ? "AVAILABLE" : "MISSING");
    if (!get_handle) {
        const char *dl_error = dlerror();
        printf("AHB_NATIVE_HANDLE_DLSYM_ERROR=%s\n",
               dl_error ? dl_error : "unknown");
        if (nativewindow)
            dlclose(nativewindow);
        AHardwareBuffer_release(buffer);
        return 0;
    }

    const struct native_handle_view *handle = get_handle(buffer);
    if (!handle) {
        printf("AHB_NATIVE_HANDLE=NULL\n");
        dlclose(nativewindow);
        AHardwareBuffer_release(buffer);
        return 2;
    }

    printf("AHB_NATIVE_HANDLE_VERSION=%d\n", handle->version);
    printf("AHB_NATIVE_HANDLE_NUM_FDS=%d\n", handle->numFds);
    printf("AHB_NATIVE_HANDLE_NUM_INTS=%d\n", handle->numInts);

    if (handle->numFds < 0 || handle->numFds > 32 ||
        handle->numInts < 0 || handle->numInts > 4096) {
        printf("AHB_NATIVE_HANDLE_BOUNDS=INVALID\n");
        AHardwareBuffer_release(buffer);
        return 3;
    }

    printf("AHB_NATIVE_HANDLE_BOUNDS=VALID\n");
    for (int i = 0; i < handle->numFds; ++i) {
        char tag[32];
        snprintf(tag, sizeof(tag), "AHB_FD_%d", i);
        inspect_fd(tag, handle->data[i]);
    }

    for (int i = 0; i < handle->numFds; ++i) {
        for (int j = i + 1; j < handle->numFds; ++j) {
            struct stat a = {0}, b = {0};
            int ra = fstat(handle->data[i], &a);
            int rb = fstat(handle->data[j], &b);
            if (ra == 0 && rb == 0) {
                printf("AHB_FD_IDENTITY_%d_%d=%s\n", i, j,
                       (a.st_dev == b.st_dev && a.st_ino == b.st_ino)
                           ? "SAME_OBJECT" : "DISTINCT_OBJECTS");
            } else {
                printf("AHB_FD_IDENTITY_%d_%d=UNKNOWN\n", i, j);
            }
        }
    }

    dlclose(nativewindow);
    AHardwareBuffer_release(buffer);
    printf("K60_AHB_HANDLE_PROBE_DONE=1\n");
    return 0;
}
