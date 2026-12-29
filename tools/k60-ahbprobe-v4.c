#define VK_USE_PLATFORM_ANDROID_KHR 1
#include <android/hardware_buffer.h>
#include <vulkan/vulkan.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>

static int has_extension(const VkExtensionProperties *props, uint32_t count,
                         const char *name)
{
    for (uint32_t i = 0; i < count; ++i) {
        if (strcmp(props[i].extensionName, name) == 0)
            return 1;
    }
    return 0;
}

static void print_loaded_vulkan_modules(void)
{
    FILE *maps = fopen("/proc/self/maps", "r");
    if (!maps) {
        printf("VK_MAPS_RESULT=OPEN_FAILED errno=%d\n", errno);
        return;
    }

    printf("VK_MAPS_BEGIN=1\n");
    char line[1024];
    int found = 0;
    while (fgets(line, sizeof(line), maps)) {
        if (strstr(line, "vulkan.adreno") ||
            strstr(line, "libvulkan_freedreno") ||
            strstr(line, "vulkan.turnip") ||
            strstr(line, "/libvulkan.so")) {
            printf("VK_MAP=%s", line);
            found++;
        }
    }
    fclose(maps);
    printf("VK_MAPS_MATCH_COUNT=%d\n", found);
    printf("VK_MAPS_END=1\n");
}

static void print_driver_properties(VkPhysicalDevice physical,
                                    const VkPhysicalDeviceProperties *basic,
                                    int driver_properties_supported)
{
    printf("DEVICE_VENDOR_ID=0x%04x\n", basic->vendorID);
    printf("DEVICE_ID=0x%04x\n", basic->deviceID);
    printf("DEVICE_DRIVER_VERSION_RAW=%u\n", basic->driverVersion);

    if (!driver_properties_supported) {
        printf("DEVICE_DRIVER_PROPERTIES=UNSUPPORTED\n");
        return;
    }

    VkPhysicalDeviceDriverProperties driver = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES,
        .pNext = NULL,
    };
    VkPhysicalDeviceProperties2 properties = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2,
        .pNext = &driver,
    };
    vkGetPhysicalDeviceProperties2(physical, &properties);

    printf("DEVICE_DRIVER_ID=%u\n", (unsigned)driver.driverID);
    printf("DEVICE_DRIVER_NAME=%s\n", driver.driverName);
    printf("DEVICE_DRIVER_INFO=%s\n", driver.driverInfo);
    printf("DEVICE_CONFORMANCE_VERSION=%u.%u.%u.%u\n",
           driver.conformanceVersion.major,
           driver.conformanceVersion.minor,
           driver.conformanceVersion.subminor,
           driver.conformanceVersion.patch);
}

static uint32_t first_set_bit(uint32_t bits)
{
    for (uint32_t i = 0; i < 32; ++i) {
        if (bits & (1u << i))
            return i;
    }
    return UINT32_MAX;
}

static void probe_import_image(VkPhysicalDevice physical, VkDevice device,
                               AHardwareBuffer *buffer,
                               const VkAndroidHardwareBufferPropertiesANDROID *ahb_props,
                               const VkAndroidHardwareBufferFormatPropertiesANDROID *format_props)
{
    VkResult vr;
    VkImage image = VK_NULL_HANDLE;
    VkDeviceMemory memory = VK_NULL_HANDLE;
    VkImageView image_view = VK_NULL_HANDLE;
    VkSampler sampler = VK_NULL_HANDLE;
    VkSamplerYcbcrConversion conversion = VK_NULL_HANDLE;

    VkExternalFormatANDROID external_format = {
        .sType = VK_STRUCTURE_TYPE_EXTERNAL_FORMAT_ANDROID,
        .pNext = NULL,
        .externalFormat = format_props->externalFormat,
    };

    VkPhysicalDeviceExternalImageFormatInfo external_image_info = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_IMAGE_FORMAT_INFO,
        .pNext = NULL,
        .handleType =
            VK_EXTERNAL_MEMORY_HANDLE_TYPE_ANDROID_HARDWARE_BUFFER_BIT_ANDROID,
    };
    VkPhysicalDeviceImageFormatInfo2 image_format_info = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_FORMAT_INFO_2,
        .pNext = &external_image_info,
        .format = VK_FORMAT_UNDEFINED,
        .type = VK_IMAGE_TYPE_2D,
        .tiling = VK_IMAGE_TILING_OPTIMAL,
        .usage = VK_IMAGE_USAGE_SAMPLED_BIT,
        .flags = 0,
    };
    VkExternalImageFormatProperties external_image_props = {
        .sType = VK_STRUCTURE_TYPE_EXTERNAL_IMAGE_FORMAT_PROPERTIES,
        .pNext = NULL,
    };
    VkImageFormatProperties2 image_format_props = {
        .sType = VK_STRUCTURE_TYPE_IMAGE_FORMAT_PROPERTIES_2,
        .pNext = &external_image_props,
    };

    vr = vkGetPhysicalDeviceImageFormatProperties2(
        physical, &image_format_info, &image_format_props);
    printf("AHB_EXTERNAL_IMAGE_FORMAT_QUERY=%d\n", vr);
    if (vr == VK_SUCCESS) {
        printf("AHB_EXTERNAL_IMAGE_FEATURES=0x%x\n",
               external_image_props.externalMemoryProperties.externalMemoryFeatures);
        printf("AHB_EXTERNAL_IMAGE_COMPATIBLE_TYPES=0x%x\n",
               external_image_props.externalMemoryProperties.compatibleHandleTypes);
    }

    VkExternalMemoryImageCreateInfo external_memory_info = {
        .sType = VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO,
        .pNext = &external_format,
        .handleTypes =
            VK_EXTERNAL_MEMORY_HANDLE_TYPE_ANDROID_HARDWARE_BUFFER_BIT_ANDROID,
    };
    VkImageCreateInfo image_create_info = {
        .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
        .pNext = &external_memory_info,
        .flags = 0,
        .imageType = VK_IMAGE_TYPE_2D,
        .format = VK_FORMAT_UNDEFINED,
        .extent = {128, 128, 1},
        .mipLevels = 1,
        .arrayLayers = 1,
        .samples = VK_SAMPLE_COUNT_1_BIT,
        .tiling = VK_IMAGE_TILING_OPTIMAL,
        .usage = VK_IMAGE_USAGE_SAMPLED_BIT,
        .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
        .queueFamilyIndexCount = 0,
        .pQueueFamilyIndices = NULL,
        .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED,
    };

    vr = vkCreateImage(device, &image_create_info, NULL, &image);
    printf("AHB_VK_IMAGE_CREATE_RESULT=%d\n", vr);
    if (vr != VK_SUCCESS)
        goto cleanup;

    VkImageMemoryRequirementsInfo2 requirements_info = {
        .sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_REQUIREMENTS_INFO_2,
        .pNext = NULL,
        .image = image,
    };
    VkMemoryDedicatedRequirements dedicated_requirements = {
        .sType = VK_STRUCTURE_TYPE_MEMORY_DEDICATED_REQUIREMENTS,
        .pNext = NULL,
    };
    VkMemoryRequirements2 requirements = {
        .sType = VK_STRUCTURE_TYPE_MEMORY_REQUIREMENTS_2,
        .pNext = &dedicated_requirements,
    };
    vkGetImageMemoryRequirements2(device, &requirements_info, &requirements);

    uint32_t compatible_bits =
        ahb_props->memoryTypeBits & requirements.memoryRequirements.memoryTypeBits;
    uint32_t memory_type_index = first_set_bit(compatible_bits);
    printf("AHB_VK_IMAGE_REQUIREMENT_SIZE=%llu\n",
           (unsigned long long)requirements.memoryRequirements.size);
    printf("AHB_VK_IMAGE_REQUIREMENT_BITS=0x%x\n",
           requirements.memoryRequirements.memoryTypeBits);
    printf("AHB_VK_DEDICATED_REQUIRED=%u PREFERRED=%u\n",
           dedicated_requirements.requiresDedicatedAllocation,
           dedicated_requirements.prefersDedicatedAllocation);
    printf("AHB_VK_IMPORT_MEMORY_TYPE_BITS=0x%x\n", compatible_bits);

    if (memory_type_index == UINT32_MAX) {
        printf("AHB_VK_IMPORT_MEMORY_RESULT=-1000000000\n");
        goto cleanup;
    }

    VkImportAndroidHardwareBufferInfoANDROID import_info = {
        .sType = VK_STRUCTURE_TYPE_IMPORT_ANDROID_HARDWARE_BUFFER_INFO_ANDROID,
        .pNext = NULL,
        .buffer = buffer,
    };
    VkMemoryDedicatedAllocateInfo dedicated_info = {
        .sType = VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO,
        .pNext = &import_info,
        .image = image,
        .buffer = VK_NULL_HANDLE,
    };
    VkMemoryAllocateInfo allocate_info = {
        .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
        .pNext = &dedicated_info,
        .allocationSize = ahb_props->allocationSize,
        .memoryTypeIndex = memory_type_index,
    };

    vr = vkAllocateMemory(device, &allocate_info, NULL, &memory);
    printf("AHB_VK_IMPORT_MEMORY_RESULT=%d\n", vr);
    if (vr != VK_SUCCESS)
        goto cleanup;

    vr = vkBindImageMemory(device, image, memory, 0);
    printf("AHB_VK_BIND_IMAGE_RESULT=%d\n", vr);
    if (vr != VK_SUCCESS)
        goto cleanup;

    VkSamplerYcbcrConversionCreateInfo conversion_info = {
        .sType = VK_STRUCTURE_TYPE_SAMPLER_YCBCR_CONVERSION_CREATE_INFO,
        .pNext = &external_format,
        .format = VK_FORMAT_UNDEFINED,
        .ycbcrModel = format_props->suggestedYcbcrModel,
        .ycbcrRange = format_props->suggestedYcbcrRange,
        .components = format_props->samplerYcbcrConversionComponents,
        .xChromaOffset = format_props->suggestedXChromaOffset,
        .yChromaOffset = format_props->suggestedYChromaOffset,
        .chromaFilter = VK_FILTER_NEAREST,
        .forceExplicitReconstruction = VK_FALSE,
    };
    vr = vkCreateSamplerYcbcrConversion(
        device, &conversion_info, NULL, &conversion);
    printf("AHB_VK_YCBCR_CONVERSION_RESULT=%d\n", vr);
    if (vr != VK_SUCCESS)
        goto cleanup;

    VkSamplerYcbcrConversionInfo conversion_chain = {
        .sType = VK_STRUCTURE_TYPE_SAMPLER_YCBCR_CONVERSION_INFO,
        .pNext = NULL,
        .conversion = conversion,
    };
    VkImageViewCreateInfo view_info = {
        .sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
        .pNext = &conversion_chain,
        .flags = 0,
        .image = image,
        .viewType = VK_IMAGE_VIEW_TYPE_2D,
        .format = VK_FORMAT_UNDEFINED,
        .components = {
            VK_COMPONENT_SWIZZLE_IDENTITY,
            VK_COMPONENT_SWIZZLE_IDENTITY,
            VK_COMPONENT_SWIZZLE_IDENTITY,
            VK_COMPONENT_SWIZZLE_IDENTITY,
        },
        .subresourceRange = {
            .aspectMask = VK_IMAGE_ASPECT_COLOR_BIT,
            .baseMipLevel = 0,
            .levelCount = 1,
            .baseArrayLayer = 0,
            .layerCount = 1,
        },
    };
    vr = vkCreateImageView(device, &view_info, NULL, &image_view);
    printf("AHB_VK_IMAGE_VIEW_RESULT=%d\n", vr);
    if (vr != VK_SUCCESS)
        goto cleanup;

    VkSamplerCreateInfo sampler_info = {
        .sType = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO,
        .pNext = &conversion_chain,
        .flags = 0,
        .magFilter = VK_FILTER_NEAREST,
        .minFilter = VK_FILTER_NEAREST,
        .mipmapMode = VK_SAMPLER_MIPMAP_MODE_NEAREST,
        .addressModeU = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
        .addressModeV = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
        .addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
        .mipLodBias = 0.0f,
        .anisotropyEnable = VK_FALSE,
        .maxAnisotropy = 1.0f,
        .compareEnable = VK_FALSE,
        .compareOp = VK_COMPARE_OP_ALWAYS,
        .minLod = 0.0f,
        .maxLod = 0.0f,
        .borderColor = VK_BORDER_COLOR_FLOAT_OPAQUE_BLACK,
        .unnormalizedCoordinates = VK_FALSE,
    };
    vr = vkCreateSampler(device, &sampler_info, NULL, &sampler);
    printf("AHB_VK_SAMPLER_RESULT=%d\n", vr);
    if (vr == VK_SUCCESS)
        printf("AHB_VK_IMPORT_OBJECTS_RESULT=PASS\n");

cleanup:
    if (sampler != VK_NULL_HANDLE)
        vkDestroySampler(device, sampler, NULL);
    if (image_view != VK_NULL_HANDLE)
        vkDestroyImageView(device, image_view, NULL);
    if (conversion != VK_NULL_HANDLE)
        vkDestroySamplerYcbcrConversion(device, conversion, NULL);
    if (image != VK_NULL_HANDLE)
        vkDestroyImage(device, image, NULL);
    if (memory != VK_NULL_HANDLE)
        vkFreeMemory(device, memory, NULL);
}

static void probe_ahb(PFN_vkGetAndroidHardwareBufferPropertiesANDROID get_props,
                      VkPhysicalDevice physical, VkDevice device,
                      uint32_t hal_format)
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

        if (actual.format == 0x124 && format_props.externalFormat != 0)
            probe_import_image(physical, device, buffer, &props, &format_props);
    }

    AHardwareBuffer_release(buffer);
}

int main(void)
{
    printf("K60_AHB_PROBE_VERSION=4\n");

    VkApplicationInfo app = {
        .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
        .pApplicationName = "K60 AHardwareBuffer import probe",
        .applicationVersion = 3,
        .pEngineName = "k60-ahbprobe-v3",
        .engineVersion = 3,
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
    print_loaded_vulkan_modules();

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
    int has_driver_properties =
        has_extension(extensions, ext_count, "VK_KHR_driver_properties");
    printf("EXT_AHARDWAREBUFFER=%d\n", has_ahb);
    printf("EXT_DRIVER_PROPERTIES=%d\n", has_driver_properties);
    print_driver_properties(physical, &physical_props, has_driver_properties);
    free(extensions);

    if (!has_ahb) {
        vkDestroyInstance(instance, NULL);
        return 17;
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
        probe_ahb(get_props, physical, device, 0x11f);
        probe_ahb(get_props, physical, device, 0x124);
    }

    vkDestroyDevice(device, NULL);
    vkDestroyInstance(instance, NULL);
    puts("K60_AHB_PROBE_DONE=1");
    return 0;
}
