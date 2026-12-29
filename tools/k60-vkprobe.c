#include <vulkan/vulkan.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const char *driver_id_name(VkDriverId id) {
    switch (id) {
    case VK_DRIVER_ID_QUALCOMM_PROPRIETARY: return "QUALCOMM_PROPRIETARY";
    case VK_DRIVER_ID_MESA_TURNIP: return "MESA_TURNIP";
    case VK_DRIVER_ID_MESA_RADV: return "MESA_RADV";
    case VK_DRIVER_ID_MESA_VENUS: return "MESA_VENUS";
    case VK_DRIVER_ID_MESA_LLVMPIPE: return "MESA_LLVMPIPE";
    case VK_DRIVER_ID_ARM_PROPRIETARY: return "ARM_PROPRIETARY";
    case VK_DRIVER_ID_GOOGLE_SWIFTSHADER: return "GOOGLE_SWIFTSHADER";
    default: return "OTHER_OR_UNKNOWN";
    }
}

static int has_extension(const VkExtensionProperties *props, uint32_t count,
                         const char *name) {
    for (uint32_t i = 0; i < count; ++i) {
        if (strcmp(props[i].extensionName, name) == 0) return 1;
    }
    return 0;
}

int main(void) {
    VkResult r;
    uint32_t loader_api = VK_API_VERSION_1_0;
    PFN_vkEnumerateInstanceVersion enumerate_version =
        (PFN_vkEnumerateInstanceVersion)vkGetInstanceProcAddr(
            VK_NULL_HANDLE, "vkEnumerateInstanceVersion");
    if (enumerate_version) {
        r = enumerate_version(&loader_api);
        if (r != VK_SUCCESS) loader_api = VK_API_VERSION_1_0;
    }

    printf("VKPROBE_VERSION=1\n");
    printf("LOADER_API=%u.%u.%u\n",
           VK_VERSION_MAJOR(loader_api), VK_VERSION_MINOR(loader_api),
           VK_VERSION_PATCH(loader_api));

    VkApplicationInfo app = {
        .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
        .pApplicationName = "K60 Vulkan Driver Probe",
        .applicationVersion = 1,
        .pEngineName = "vkprobe",
        .engineVersion = 1,
        .apiVersion = loader_api >= VK_API_VERSION_1_1
                          ? VK_API_VERSION_1_1 : VK_API_VERSION_1_0,
    };
    VkInstanceCreateInfo ci = {
        .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
        .pApplicationInfo = &app,
    };
    VkInstance instance = VK_NULL_HANDLE;
    r = vkCreateInstance(&ci, NULL, &instance);
    printf("CREATE_INSTANCE=%d\n", r);
    if (r != VK_SUCCESS) return 10;

    uint32_t count = 0;
    r = vkEnumeratePhysicalDevices(instance, &count, NULL);
    printf("ENUMERATE_PHYSICAL_DEVICES=%d COUNT=%u\n", r, count);
    if (r != VK_SUCCESS || count == 0) {
        vkDestroyInstance(instance, NULL);
        return 11;
    }

    VkPhysicalDevice *devices = calloc(count, sizeof(*devices));
    if (!devices) {
        vkDestroyInstance(instance, NULL);
        return 12;
    }
    r = vkEnumeratePhysicalDevices(instance, &count, devices);
    if (r != VK_SUCCESS) {
        free(devices);
        vkDestroyInstance(instance, NULL);
        return 13;
    }

    PFN_vkGetPhysicalDeviceProperties2 get_props2 =
        (PFN_vkGetPhysicalDeviceProperties2)vkGetInstanceProcAddr(
            instance, "vkGetPhysicalDeviceProperties2");
    if (!get_props2) {
        get_props2 = (PFN_vkGetPhysicalDeviceProperties2)vkGetInstanceProcAddr(
            instance, "vkGetPhysicalDeviceProperties2KHR");
    }

    for (uint32_t i = 0; i < count; ++i) {
        VkPhysicalDeviceProperties legacy = {0};
        vkGetPhysicalDeviceProperties(devices[i], &legacy);

        uint32_t ext_count = 0;
        VkResult er = vkEnumerateDeviceExtensionProperties(
            devices[i], NULL, &ext_count, NULL);
        VkExtensionProperties *exts = NULL;
        if (er == VK_SUCCESS && ext_count > 0) {
            exts = calloc(ext_count, sizeof(*exts));
            if (exts) {
                er = vkEnumerateDeviceExtensionProperties(
                    devices[i], NULL, &ext_count, exts);
            }
        }

        const int has_driver_props =
            exts && has_extension(exts, ext_count, "VK_KHR_driver_properties");
        const int has_ahb =
            exts && has_extension(exts, ext_count,
                                  "VK_ANDROID_external_memory_android_hardware_buffer");
        const int has_native_buffer =
            exts && has_extension(exts, ext_count, "VK_ANDROID_native_buffer");
        const int has_ycbcr =
            exts && has_extension(exts, ext_count,
                                  "VK_KHR_sampler_ycbcr_conversion");

        printf("\n===== PHYSICAL_DEVICE_%u =====\n", i);
        printf("DEVICE_NAME=%s\n", legacy.deviceName);
        printf("VENDOR_ID=0x%04x DEVICE_ID=0x%08x\n",
               legacy.vendorID, legacy.deviceID);
        printf("API_VERSION=%u.%u.%u\n",
               VK_VERSION_MAJOR(legacy.apiVersion),
               VK_VERSION_MINOR(legacy.apiVersion),
               VK_VERSION_PATCH(legacy.apiVersion));
        printf("DRIVER_VERSION_RAW=0x%08x (%u)\n",
               legacy.driverVersion, legacy.driverVersion);
        printf("DRIVER_VERSION_VK_DECODE=%u.%u.%u\n",
               VK_VERSION_MAJOR(legacy.driverVersion),
               VK_VERSION_MINOR(legacy.driverVersion),
               VK_VERSION_PATCH(legacy.driverVersion));
        printf("EXT_KHR_DRIVER_PROPERTIES=%d\n", has_driver_props);
        printf("EXT_ANDROID_AHB=%d\n", has_ahb);
        printf("EXT_ANDROID_NATIVE_BUFFER=%d\n", has_native_buffer);
        printf("EXT_KHR_SAMPLER_YCBCR_CONVERSION=%d\n", has_ycbcr);

        if (get_props2 && has_driver_props) {
            VkPhysicalDeviceDriverProperties driver = {
                .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES,
            };
            VkPhysicalDeviceProperties2 props2 = {
                .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2,
                .pNext = &driver,
            };
            get_props2(devices[i], &props2);
            printf("DRIVER_ID=%u (%s)\n",
                   (unsigned)driver.driverID, driver_id_name(driver.driverID));
            printf("DRIVER_NAME=%s\n", driver.driverName);
            printf("DRIVER_INFO=%s\n", driver.driverInfo);
            printf("CONFORMANCE_VERSION=%u.%u.%u.%u\n",
                   driver.conformanceVersion.major,
                   driver.conformanceVersion.minor,
                   driver.conformanceVersion.subminor,
                   driver.conformanceVersion.patch);
        } else {
            printf("DRIVER_PROPERTIES_QUERY=UNAVAILABLE\n");
        }
        free(exts);
    }

    free(devices);
    vkDestroyInstance(instance, NULL);
    puts("\nVKPROBE_DONE=1");
    return 0;
}
