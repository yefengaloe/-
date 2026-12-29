#define VK_USE_PLATFORM_ANDROID_KHR 1
#include <android/hardware_buffer.h>
#include <vulkan/vulkan.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

static int has_extension(const VkExtensionProperties *props, uint32_t count,
                         const char *name)
{
    for (uint32_t i = 0; i < count; ++i) {
        if (strcmp(props[i].extensionName, name) == 0)
            return 1;
    }
    return 0;
}

static void probe_ahb(PFN_vkGetAndroidHardwareBufferPropertiesANDROID get_props,
                      VkDevice device, uint32_t hal_format)
{
    AHardwareBuffer_Desc desc = {
        .width = 128,
        .height = 128,
        .layers = 1,
        .format = hal_format,
        .usage = AHARDWAREBUFFER_USAGE_GPU_SAMPLED_IMAGE |
                 AHARDWAREBUFFER_USAGE_GPU_COLOR_OUTPUT,
        .stride = 0,
    };

    printf("\n===== AHB_HAL_FORMAT_0x%03x =====\n", hal_format);
#if __ANDROID_API__ >= 29
    printf("AHB_IS_SUPPORTED=%d\n", AHardwareBuffer_isSupported(&desc));
#endif

    AHardwareBuffer *buffer = NULL;
    int alloc_result = AHardwareBuffer_allocate(&desc, &buffer);
    printf("AHB_ALLOC_RESULT=%d\n", alloc_result);
    if (alloc_result != 0 || buffer == NULL) {
        printf("AHB_ALLOC_ERRNO_TEXT=%s\n",
               strerror(alloc_result < 0 ? -alloc_result : alloc_result));
        return;
    }

    AHardwareBuffer_Desc actual = {0};
    AHardwareBuffer_describe(buffer, &actual);
    printf("AHB_DESC width=%u height=%u layers=%u format=0x%x stride=%u usage=0x%llx\n",
           actual.width, actual.height, actual.layers, actual.format,
           actual.stride, (unsigned long long)actual.usage);

    /* First isolate raw AHB/DMA-BUF import from Gralloc format metadata. */
    const native_handle_t *native = AHardwareBuffer_getNativeHandle(buffer);
    printf("NATIVE_HANDLE_FDS=%d INTS=%d\n",
           native ? native->numFds : -1, native ? native->numInts : -1);
    if (native && native->numFds > 0) {
        int fd = native->data[0];
        struct stat st = {0};
        int stat_result = fstat(fd, &st);
        printf("NATIVE_FD0=%d FSTAT_RESULT=%d MODE=0%o SIZE=%lld\n",
               fd, stat_result, stat_result == 0 ? (unsigned)st.st_mode : 0,
               stat_result == 0 ? (long long)st.st_size : -1LL);
        int max_ints = native->numInts < 8 ? native->numInts : 8;
        for (int i = 0; i < max_ints; ++i)
            printf("NATIVE_INT_%d=0x%x\n", i, (unsigned)native->data[native->numFds + i]);
    }

    VkAndroidHardwareBufferPropertiesANDROID raw_props = {
        .sType = VK_STRUCTURE_TYPE_ANDROID_HARDWARE_BUFFER_PROPERTIES_ANDROID,
        .pNext = NULL,
    };
    VkResult raw_vr = get_props(device, buffer, &raw_props);
    printf("AHB_VK_RAW_PROPERTIES_RESULT=%d\n", raw_vr);
    if (raw_vr == VK_SUCCESS) {
        printf("AHB_VK_RAW_ALLOCATION_SIZE=%llu\n",
               (unsigned long long)raw_props.allocationSize);
        printf("AHB_VK_RAW_MEMORY_TYPE_BITS=0x%x\n", raw_props.memoryTypeBits);
    }

    /* Then request format properties; this is where Mesa invokes u_gralloc. */
    VkAndroidHardwareBufferFormatPropertiesANDROID format_props = {
        .sType = VK_STRUCTURE_TYPE_ANDROID_HARDWARE_BUFFER_FORMAT_PROPERTIES_ANDROID,
        .pNext = NULL,
    };
    VkAndroidHardwareBufferPropertiesANDROID props = {
        .sType = VK_STRUCTURE_TYPE_ANDROID_HARDWARE_BUFFER_PROPERTIES_ANDROID,
        .pNext = &format_props,
    };

    VkResult vr = get_props(device, buffer, &props);
    printf("AHB_VK_FORMAT_PROPERTIES_RESULT=%d\n", vr);
    if (vr == VK_SUCCESS) {
        printf("AHB_VK_FORMAT=%d\n", format_props.format);
        printf("AHB_VK_EXTERNAL_FORMAT=0x%llx\n",
               (unsigned long long)format_props.externalFormat);
        printf("AHB_VK_FORMAT_FEATURES=0x%llx\n",
               (unsigned long long)format_props.formatFeatures);
        printf("AHB_VK_ALLOCATION_SIZE=%llu\n",
               (unsigned long long)props.allocationSize);
        printf("AHB_VK_MEMORY_TYPE_BITS=0x%x\n", props.memoryTypeBits);
        printf("AHB_VK_YCBCR_MODEL=%d RANGE=%d X_SITING=%d Y_SITING=%d\n",
               format_props.suggestedYcbcrModel,
               format_props.suggestedYcbcrRange,
               format_props.suggestedXChromaOffset,
               format_props.suggestedYChromaOffset);
    }

    AHardwareBuffer_release(buffer);
}

int main(void)
{
    printf("K60_AHB_PROBE_VERSION=1\n");

    VkApplicationInfo app = {
        .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
        .pApplicationName = "K60 AHardwareBuffer probe",
        .applicationVersion = 1,
        .pEngineName = "k60-ahbprobe",
        .engineVersion = 1,
        .apiVersion = VK_API_VERSION_1_1,
    };
    VkInstanceCreateInfo ici = {
        .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
        .pApplicationInfo = &app,
    };

    VkInstance instance = VK_NULL_HANDLE;
    VkResult vr = vkCreateInstance(&ici, NULL, &instance);
    printf("CREATE_INSTANCE=%d\n", vr);
    if (vr != VK_SUCCESS)
        return 10;

    uint32_t device_count = 0;
    vr = vkEnumeratePhysicalDevices(instance, &device_count, NULL);
    printf("ENUMERATE_PHYSICAL_DEVICES=%d COUNT=%u\n", vr, device_count);
    if (vr != VK_SUCCESS || device_count == 0) {
        vkDestroyInstance(instance, NULL);
        return 11;
    }

    VkPhysicalDevice *physical_devices =
        calloc(device_count, sizeof(*physical_devices));
    if (!physical_devices) {
        vkDestroyInstance(instance, NULL);
        return 12;
    }

    vr = vkEnumeratePhysicalDevices(instance, &device_count, physical_devices);
    if (vr != VK_SUCCESS) {
        free(physical_devices);
        vkDestroyInstance(instance, NULL);
        return 13;
    }

    VkPhysicalDevice physical = physical_devices[0];
    free(physical_devices);

    VkPhysicalDeviceProperties physical_props = {0};
    vkGetPhysicalDeviceProperties(physical, &physical_props);
    printf("DEVICE_NAME=%s\n", physical_props.deviceName);
    printf("DEVICE_API=%u.%u.%u\n",
           VK_VERSION_MAJOR(physical_props.apiVersion),
           VK_VERSION_MINOR(physical_props.apiVersion),
           VK_VERSION_PATCH(physical_props.apiVersion));

    uint32_t ext_count = 0;
    vr = vkEnumerateDeviceExtensionProperties(physical, NULL, &ext_count, NULL);
    if (vr != VK_SUCCESS || ext_count == 0) {
        printf("DEVICE_EXTENSION_ENUMERATION=%d COUNT=%u\n", vr, ext_count);
        vkDestroyInstance(instance, NULL);
        return 14;
    }

    VkExtensionProperties *extensions =
        calloc(ext_count, sizeof(*extensions));
    if (!extensions) {
        vkDestroyInstance(instance, NULL);
        return 15;
    }

    vr = vkEnumerateDeviceExtensionProperties(
        physical, NULL, &ext_count, extensions);
    if (vr != VK_SUCCESS) {
        free(extensions);
        vkDestroyInstance(instance, NULL);
        return 16;
    }

    const char *ahb_extension =
        VK_ANDROID_EXTERNAL_MEMORY_ANDROID_HARDWARE_BUFFER_EXTENSION_NAME;
    int has_ahb = has_extension(extensions, ext_count, ahb_extension);
    printf("EXT_AHARDWAREBUFFER=%d\n", has_ahb);
    free(extensions);

    if (!has_ahb) {
        vkDestroyInstance(instance, NULL);
        return 17;
    }

    VkFormat p010_format =
        VK_FORMAT_G10X6_B10X6R10X6_2PLANE_420_UNORM_3PACK16;
    VkFormatProperties p010_props = {0};
    vkGetPhysicalDeviceFormatProperties(physical, p010_format, &p010_props);
    printf("P010_VK_FORMAT=%d\n", p010_format);
    printf("P010_OPTIMAL_FEATURES=0x%x\n",
           p010_props.optimalTilingFeatures);
    printf("P010_LINEAR_FEATURES=0x%x\n",
           p010_props.linearTilingFeatures);

    VkPhysicalDeviceExternalImageFormatInfo external_info = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_IMAGE_FORMAT_INFO,
        .pNext = NULL,
        .handleType =
            VK_EXTERNAL_MEMORY_HANDLE_TYPE_ANDROID_HARDWARE_BUFFER_BIT_ANDROID,
    };
    VkPhysicalDeviceImageFormatInfo2 image_info = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_FORMAT_INFO_2,
        .pNext = &external_info,
        .format = p010_format,
        .type = VK_IMAGE_TYPE_2D,
        .tiling = VK_IMAGE_TILING_OPTIMAL,
        .usage = VK_IMAGE_USAGE_SAMPLED_BIT,
        .flags = 0,
    };
    VkExternalImageFormatProperties external_props = {
        .sType = VK_STRUCTURE_TYPE_EXTERNAL_IMAGE_FORMAT_PROPERTIES,
        .pNext = NULL,
    };
    VkImageFormatProperties2 image_props = {
        .sType = VK_STRUCTURE_TYPE_IMAGE_FORMAT_PROPERTIES_2,
        .pNext = &external_props,
    };
    vr = vkGetPhysicalDeviceImageFormatProperties2(
        physical, &image_info, &image_props);
    printf("P010_AHB_IMAGE_FORMAT_QUERY=%d\n", vr);
    if (vr == VK_SUCCESS) {
        printf("P010_AHB_EXTERNAL_FEATURES=0x%x\n",
               external_props.externalMemoryProperties.externalMemoryFeatures);
        printf("P010_AHB_COMPATIBLE_HANDLE_TYPES=0x%x\n",
               external_props.externalMemoryProperties.compatibleHandleTypes);
        printf("P010_AHB_EXPORT_FROM_IMPORTED=0x%x\n",
               external_props.externalMemoryProperties.exportFromImportedHandleTypes);
    }

    uint32_t queue_count = 0;
    vkGetPhysicalDeviceQueueFamilyProperties(physical, &queue_count, NULL);
    VkQueueFamilyProperties *queue_props =
        calloc(queue_count, sizeof(*queue_props));
    if (!queue_props || queue_count == 0) {
        free(queue_props);
        vkDestroyInstance(instance, NULL);
        return 18;
    }

    vkGetPhysicalDeviceQueueFamilyProperties(physical, &queue_count, queue_props);
    uint32_t queue_family = UINT32_MAX;
    for (uint32_t i = 0; i < queue_count; ++i) {
        if (queue_props[i].queueCount > 0) {
            queue_family = i;
            break;
        }
    }
    free(queue_props);

    if (queue_family == UINT32_MAX) {
        vkDestroyInstance(instance, NULL);
        return 19;
    }

    float priority = 1.0f;
    VkDeviceQueueCreateInfo qci = {
        .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
        .queueFamilyIndex = queue_family,
        .queueCount = 1,
        .pQueuePriorities = &priority,
    };
    VkDeviceCreateInfo dci = {
        .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
        .queueCreateInfoCount = 1,
        .pQueueCreateInfos = &qci,
        .enabledExtensionCount = 1,
        .ppEnabledExtensionNames = &ahb_extension,
    };
    VkDevice device = VK_NULL_HANDLE;
    vr = vkCreateDevice(physical, &dci, NULL, &device);
    printf("CREATE_DEVICE=%d\n", vr);
    if (vr != VK_SUCCESS) {
        vkDestroyInstance(instance, NULL);
        return 20;
    }

    PFN_vkGetAndroidHardwareBufferPropertiesANDROID get_props =
        (PFN_vkGetAndroidHardwareBufferPropertiesANDROID)
            vkGetDeviceProcAddr(device,
                "vkGetAndroidHardwareBufferPropertiesANDROID");
    printf("GET_AHB_PROPERTIES_FUNCTION=%s\n",
           get_props ? "AVAILABLE" : "MISSING");

    if (get_props) {
        probe_ahb(get_props, device, 0x11f);
        probe_ahb(get_props, device, 0x124);
    }

    vkDestroyDevice(device, NULL);
    vkDestroyInstance(instance, NULL);
    puts("K60_AHB_PROBE_DONE=1");
    return 0;
}
