// CElgatoUSB.c - ep0 control transfers + hotplug for the elgato 4k x
//
// everything here is plain IOKit user space: no kext, no root, no entitlements, no elgato dylibs
// the trick is just never calling USBDeviceOpen() so UVCAssistant keeps its exclusive claim on the
// video interfaces and we only poke the extension unit thru the default control pipe

#include "CElgatoUSB.h"

#include <Block.h>
#include <string.h>
#include <stdio.h>
#include <mach/mach.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/usb/IOUSBLib.h>

// the modern class name, w/ the legacy one as a fallback for older registries
#ifndef kIOUSBHostDeviceClassName
#define kIOUSBHostDeviceClassName "IOUSBHostDevice"
#endif

struct celgato_usb_device {
    IOCFPlugInInterface **plugin;
    IOUSBDeviceInterface320 **iface;
    celgato_usb_device_info info;
};

#define CELGATO_MAX_PIDS 16

struct celgato_usb_monitor {
    IONotificationPortRef port;
    io_iterator_t added_iter;
    io_iterator_t removed_iter;
    dispatch_queue_t queue;
    bool destroyed;
    uint16_t vendor_id;
    uint16_t pids[CELGATO_MAX_PIDS];
    size_t pid_count;
    celgato_usb_hotplug_handler handler;
};

// --- registry helpers -------------------------------------------------------------------------

static bool read_u32_property(io_service_t service, CFStringRef key, uint32_t *out) {
    CFTypeRef value = IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0);
    if (value == NULL) {
        return false;
    }
    bool ok = false;
    if (CFGetTypeID(value) == CFNumberGetTypeID()) {
        SInt64 wide = 0;
        ok = CFNumberGetValue((CFNumberRef)value, kCFNumberSInt64Type, &wide);
        if (ok) {
            *out = (uint32_t)wide;
        }
    }
    CFRelease(value);
    return ok;
}

static void read_string_property(io_service_t service, CFStringRef key, char *buffer, size_t capacity) {
    if (capacity == 0) {
        return;
    }
    buffer[0] = '\0';
    CFTypeRef value = IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0);
    if (value == NULL) {
        return;
    }
    if (CFGetTypeID(value) == CFStringGetTypeID()) {
        if (!CFStringGetCString((CFStringRef)value, buffer, (CFIndex)capacity, kCFStringEncodingUTF8)) {
            buffer[0] = '\0';
        }
    }
    CFRelease(value);
}

static bool pid_matches(uint16_t pid, const uint16_t *pids, size_t count) {
    // zero pids == accept anything from the vendor (handy for future 4k x revisions)
    if (count == 0) {
        return true;
    }
    for (size_t i = 0; i < count; i++) {
        if (pids[i] == pid) {
            return true;
        }
    }
    return false;
}

static uint64_t registry_id_of(io_service_t service) {
    uint64_t entry_id = 0;
    if (IORegistryEntryGetRegistryEntryID(service, &entry_id) != KERN_SUCCESS) {
        return 0;
    }
    return entry_id;
}

static bool service_matches(io_service_t service, uint16_t vendor_id, const uint16_t *pids, size_t count, uint16_t *out_pid) {
    uint32_t vid = 0, pid = 0;
    if (!read_u32_property(service, CFSTR(kUSBVendorID), &vid)) {
        return false;
    }
    if (!read_u32_property(service, CFSTR(kUSBProductID), &pid)) {
        return false;
    }
    if ((uint16_t)vid != vendor_id || !pid_matches((uint16_t)pid, pids, count)) {
        return false;
    }
    if (out_pid != NULL) {
        *out_pid = (uint16_t)pid;
    }
    return true;
}

// walks every usb device of one class and returns the match (+1 retained) or IO_OBJECT_NULL
// location_id 0 == any, then the lowest location id wins so two cards never swap places between calls
static io_service_t find_service_for_class(const char *class_name, uint16_t vendor_id, const uint16_t *pids, size_t count,
                                           uint32_t location_id) {
    CFMutableDictionaryRef matching = IOServiceMatching(class_name);
    if (matching == NULL) {
        return IO_OBJECT_NULL;
    }
    io_iterator_t iter = IO_OBJECT_NULL;
    // IOServiceGetMatchingServices eats the matching dict ref, no CFRelease needed
    if (IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) != KERN_SUCCESS) {
        return IO_OBJECT_NULL;
    }
    io_service_t found = IO_OBJECT_NULL;
    uint32_t found_location = 0;
    io_service_t service;
    while ((service = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
        uint32_t location = 0;
        bool keep = false;
        if (service_matches(service, vendor_id, pids, count, NULL)) {
            read_u32_property(service, CFSTR(kUSBDevicePropertyLocationID), &location);
            if (location_id != 0) {
                keep = found == IO_OBJECT_NULL && location == location_id;
            } else {
                keep = found == IO_OBJECT_NULL || location < found_location;
            }
        }
        if (keep) {
            if (found != IO_OBJECT_NULL) {
                IOObjectRelease(found);
            }
            found = service; // keep the ref, caller releases
            found_location = location;
        } else {
            IOObjectRelease(service);
        }
    }
    IOObjectRelease(iter);
    return found;
}

static io_service_t find_service(uint16_t vendor_id, const uint16_t *pids, size_t count, uint32_t location_id) {
    io_service_t service = find_service_for_class(kIOUSBHostDeviceClassName, vendor_id, pids, count, location_id);
    if (service == IO_OBJECT_NULL) {
        service = find_service_for_class(kIOUSBDeviceClassName, vendor_id, pids, count, location_id);
    }
    return service;
}

// --- device ------------------------------------------------------------------------------------

int32_t celgato_usb_device_open(uint16_t vendor_id,
                                const uint16_t *product_ids,
                                size_t product_id_count,
                                uint32_t location_id,
                                celgato_usb_device **out_device) {
    *out_device = NULL;
    io_service_t service = find_service(vendor_id, product_ids, product_id_count, location_id);
    if (service == IO_OBJECT_NULL) {
        return kIOReturnNoDevice;
    }

    celgato_usb_device *device = calloc(1, sizeof(*device));
    if (device == NULL) {
        IOObjectRelease(service);
        return kIOReturnNoMemory;
    }

    uint32_t value = 0;
    if (read_u32_property(service, CFSTR(kUSBVendorID), &value)) device->info.vendor_id = (uint16_t)value;
    if (read_u32_property(service, CFSTR(kUSBProductID), &value)) device->info.product_id = (uint16_t)value;
    if (read_u32_property(service, CFSTR(kUSBDeviceReleaseNumber), &value)) device->info.bcd_device = (uint16_t)value;
    if (read_u32_property(service, CFSTR(kUSBDevicePropertyLocationID), &value)) device->info.location_id = value;
    if (read_u32_property(service, CFSTR("Device Speed"), &value)) device->info.speed = value;
    device->info.registry_entry_id = registry_id_of(service);
    read_string_property(service, CFSTR(kUSBSerialNumberString), device->info.serial, sizeof(device->info.serial));
    read_string_property(service, CFSTR(kUSBProductString), device->info.product_name, sizeof(device->info.product_name));

    SInt32 score = 0;
    IOCFPlugInInterface **plugin = NULL;
    kern_return_t kr = IOCreatePlugInInterfaceForService(service,
                                                         kIOUSBDeviceUserClientTypeID,
                                                         kIOCFPlugInInterfaceID,
                                                         &plugin,
                                                         &score);
    IOObjectRelease(service);
    if (kr != KERN_SUCCESS || plugin == NULL) {
        free(device);
        return kr != KERN_SUCCESS ? kr : kIOReturnError;
    }

    IOUSBDeviceInterface320 **iface = NULL;
    HRESULT hr = (*plugin)->QueryInterface(plugin,
                                           CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID320),
                                           (LPVOID *)&iface);
    if (hr != S_OK || iface == NULL) {
        IODestroyPlugInInterface(plugin);
        free(device);
        return kIOReturnUnsupported;
    }

    // intentionally NOT calling (*iface)->USBDeviceOpen(iface) here, see header comment
    device->plugin = plugin;
    device->iface = iface;
    *out_device = device;
    return kIOReturnSuccess;
}

void celgato_usb_device_close(celgato_usb_device *device) {
    if (device->iface != NULL) {
        (*device->iface)->Release(device->iface);
        device->iface = NULL;
    }
    if (device->plugin != NULL) {
        IODestroyPlugInInterface(device->plugin);
        device->plugin = NULL;
    }
    free(device);
}

void celgato_usb_device_get_info(const celgato_usb_device *device, celgato_usb_device_info *out_info) {
    *out_info = device->info;
}

int32_t celgato_usb_control_request(celgato_usb_device *device,
                                    uint8_t bm_request_type,
                                    uint8_t b_request,
                                    uint16_t w_value,
                                    uint16_t w_index,
                                    void *data,
                                    uint16_t length,
                                    uint32_t *out_transferred,
                                    uint32_t timeout_ms) {
    if (device->iface == NULL) {
        return kIOReturnNotAttached;
    }
    if (length > 0 && data == NULL) {
        return kIOReturnBadArgument;
    }

    // only ever the timeout flavour: DeviceRequestTO doesn't need USBDeviceOpen either (IOUSBLib docs),
    // and the plain DeviceRequest has no timeout at all, so one wedged card could hang the queue forever
    IOUSBDevRequestTO request;
    memset(&request, 0, sizeof(request));
    request.bmRequestType = bm_request_type;
    request.bRequest = b_request;
    request.wValue = w_value;
    request.wIndex = w_index;
    request.wLength = length;
    request.pData = data;
    request.noDataTimeout = timeout_ms == 0 ? 500 : timeout_ms;
    request.completionTimeout = timeout_ms == 0 ? 500 : timeout_ms;

    IOReturn kr = (*device->iface)->DeviceRequestTO(device->iface, &request);
    uint32_t done = request.wLenDone;

    if (kr == kIOReturnSuccess) {
        bool device_to_host = (bm_request_type & 0x80) != 0;
        if (done > length) {
            // never trust a count bigger than the buffer we handed over
            kr = kIOReturnOverrun;
            done = length;
        } else if (!device_to_host && done != length) {
            // a SET that only moved part of the packet left the card w/ a torn command
            kr = kIOReturnUnderrun;
        }
    }

    if (out_transferred != NULL) {
        *out_transferred = done;
    }
    return kr;
}

bool celgato_usb_device_is_present(uint16_t vendor_id, const uint16_t *product_ids, size_t product_id_count,
                                   uint32_t location_id) {
    io_service_t service = find_service(vendor_id, product_ids, product_id_count, location_id);
    if (service == IO_OBJECT_NULL) {
        return false;
    }
    IOObjectRelease(service);
    return true;
}

bool celgato_usb_registry_entry_is_present(uint64_t registry_entry_id) {
    if (registry_entry_id == 0) {
        return false;
    }
    CFMutableDictionaryRef matching = IORegistryEntryIDMatching(registry_entry_id);
    if (matching == NULL) {
        return false;
    }
    // consumes the dict
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, matching);
    if (service == IO_OBJECT_NULL) {
        return false;
    }
    IOObjectRelease(service);
    return true;
}

const char *celgato_usb_error_string(int32_t code) {
    return mach_error_string(code);
}

// --- hotplug -----------------------------------------------------------------------------------

static void drain_iterator(celgato_usb_monitor *monitor, io_iterator_t iter, bool arrived) {
    io_service_t service;
    // re-check destroyed every round: the handler itself may tear the monitor down (and release iter)
    while (!monitor->destroyed && (service = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
        uint16_t pid = 0;
        uint64_t entry_id = registry_id_of(service);
        if (arrived) {
            if (service_matches(service, monitor->vendor_id, monitor->pids, monitor->pid_count, &pid)) {
                monitor->handler(true, pid, entry_id);
            }
        } else {
            // terminated services can still answer property reads most of the time, but if they
            // don't we report pid 0 and let the swift side re-check presence
            uint32_t raw_pid = 0;
            if (read_u32_property(service, CFSTR(kUSBProductID), &raw_pid)) {
                pid = (uint16_t)raw_pid;
                if (pid_matches(pid, monitor->pids, monitor->pid_count)) {
                    monitor->handler(false, pid, entry_id);
                }
            } else {
                monitor->handler(false, 0, entry_id);
            }
        }
        IOObjectRelease(service);
    }
}

static void arm_iterator(io_iterator_t iter) {
    io_service_t service;
    while ((service = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
        IOObjectRelease(service);
    }
}

static void on_added(void *refcon, io_iterator_t iter) {
    celgato_usb_monitor *monitor = (celgato_usb_monitor *)refcon;
    if (!monitor->destroyed) {
        drain_iterator(monitor, iter, true);
    }
}

static void on_removed(void *refcon, io_iterator_t iter) {
    celgato_usb_monitor *monitor = (celgato_usb_monitor *)refcon;
    if (!monitor->destroyed) {
        drain_iterator(monitor, iter, false);
    }
}

static CFMutableDictionaryRef make_vendor_matching(uint16_t vendor_id) {
    CFMutableDictionaryRef matching = IOServiceMatching(kIOUSBHostDeviceClassName);
    if (matching == NULL) {
        return NULL;
    }
    SInt32 vid = vendor_id;
    CFNumberRef number = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &vid);
    if (number != NULL) {
        CFDictionarySetValue(matching, CFSTR(kUSBVendorID), number);
        CFRelease(number);
    }
    return matching;
}

celgato_usb_monitor *celgato_usb_monitor_create(uint16_t vendor_id,
                                                const uint16_t *product_ids,
                                                size_t product_id_count,
                                                dispatch_queue_t queue,
                                                celgato_usb_hotplug_handler handler) {
    celgato_usb_monitor *monitor = calloc(1, sizeof(*monitor));
    if (monitor == NULL) {
        return NULL;
    }
    monitor->vendor_id = vendor_id;
    monitor->pid_count = product_id_count > CELGATO_MAX_PIDS ? CELGATO_MAX_PIDS : product_id_count;
    for (size_t i = 0; i < monitor->pid_count; i++) {
        monitor->pids[i] = product_ids[i];
    }
    monitor->handler = Block_copy(handler);
    dispatch_retain(queue);
    monitor->queue = queue;

    monitor->port = IONotificationPortCreate(kIOMainPortDefault);
    if (monitor->port == NULL) {
        Block_release(monitor->handler);
        dispatch_release(queue);
        free(monitor);
        return NULL;
    }
    IONotificationPortSetDispatchQueue(monitor->port, queue);

    // each IOServiceAddMatchingNotification call consumes one dict ref so we build two
    CFMutableDictionaryRef added_match = make_vendor_matching(vendor_id);
    CFMutableDictionaryRef removed_match = make_vendor_matching(vendor_id);
    kern_return_t kr_added = KERN_FAILURE;
    kern_return_t kr_removed = KERN_FAILURE;
    if (added_match != NULL) {
        kr_added = IOServiceAddMatchingNotification(monitor->port, kIOFirstMatchNotification, added_match,
                                                    on_added, monitor, &monitor->added_iter);
    }
    if (removed_match != NULL) {
        kr_removed = IOServiceAddMatchingNotification(monitor->port, kIOTerminatedNotification, removed_match,
                                                      on_removed, monitor, &monitor->removed_iter);
    }
    if (kr_added != KERN_SUCCESS || kr_removed != KERN_SUCCESS) {
        // nothing can have fired yet (the iterators aren't armed), so tear down right here
        if (monitor->added_iter != IO_OBJECT_NULL) IOObjectRelease(monitor->added_iter);
        if (monitor->removed_iter != IO_OBJECT_NULL) IOObjectRelease(monitor->removed_iter);
        IONotificationPortDestroy(monitor->port);
        Block_release(monitor->handler);
        dispatch_release(monitor->queue);
        free(monitor);
        return NULL;
    }

    // the iterators have to be drained once to arm them. we do it silently (no handler calls) so
    // nothing ever fires off-queue or after destroy - callers check the initial state w/ is_present
    arm_iterator(monitor->added_iter);
    arm_iterator(monitor->removed_iter);
    return monitor;
}

static void finalize_monitor(void *context) {
    celgato_usb_monitor *monitor = (celgato_usb_monitor *)context;
    dispatch_queue_t queue = monitor->queue;
    if (monitor->handler != NULL) {
        Block_release(monitor->handler);
    }
    free(monitor);
    dispatch_release(queue);
}

void celgato_usb_monitor_destroy(celgato_usb_monitor *monitor) {
    // single owner: the monitor's queue. that's what makes the destroyed flag + iterator release race free
    dispatch_assert_queue(monitor->queue);
    if (monitor->destroyed) {
        return;
    }
    monitor->destroyed = true;
    if (monitor->added_iter != IO_OBJECT_NULL) {
        IOObjectRelease(monitor->added_iter);
        monitor->added_iter = IO_OBJECT_NULL;
    }
    if (monitor->removed_iter != IO_OBJECT_NULL) {
        IOObjectRelease(monitor->removed_iter);
        monitor->removed_iter = IO_OBJECT_NULL;
    }
    if (monitor->port != NULL) {
        IONotificationPortDestroy(monitor->port);
        monitor->port = NULL;
    }
    // we might be inside drain_iterator (handler called destroy), so the struct has to outlive this
    // callback. a later turn of the same serial queue can't overlap it
    dispatch_async_f(monitor->queue, monitor, finalize_monitor);
}
