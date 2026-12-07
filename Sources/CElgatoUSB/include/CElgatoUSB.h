// CElgatoUSB - tiny c shim for talking to the elgato 4k x over usb ep0
//
// why c and not pure swift: IOUSBLib's uuids are c macros (CFUUIDGetConstantUUIDWithBytes) that swift
// can't import, and the IOUSBDeviceInterface320 vtable is way less error prone when the compiler checks it
//
// big deal: we never call USBDeviceOpen(). UVCAssistant (and sometimes elgato studio) hold the device,
// but class requests to the uvc extension unit on ep0 still go through w/o opening it

#ifndef CELGATOUSB_H
#define CELGATOUSB_H

#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>
#include <dispatch/dispatch.h>

#pragma clang assume_nonnull begin

#ifdef __cplusplus
extern "C" {
#endif

// opaque handles, swift sees these as OpaquePointer
typedef struct celgato_usb_device celgato_usb_device;
typedef struct celgato_usb_monitor celgato_usb_monitor;

// static-ish facts about the matched device, handy for the diagnostics panel
typedef struct celgato_usb_device_info {
    uint16_t vendor_id;
    uint16_t product_id;
    uint16_t bcd_device;
    uint32_t location_id;
    uint32_t speed;           // raw "Device Speed" from the registry (4 = superspeed+ on the 4k x)
    uint64_t registry_entry_id; // unique per enumeration, a replug (or a second card) gets a new one
    char serial[64];
    char product_name[64];
} celgato_usb_device_info;

// finds the usb device w/ vendor_id + any of product_ids and grabs its IOUSBDeviceInterface320
// location_id 0 == any (lowest location id wins so the pick is stable), otherwise only that port
// returns 0 (kIOReturnSuccess) or an IOReturn code. *out_device is only set on success
int32_t celgato_usb_device_open(uint16_t vendor_id,
                                const uint16_t *product_ids,
                                size_t product_id_count,
                                uint32_t location_id,
                                celgato_usb_device *_Nullable *_Nonnull out_device);

// drops the interface + plugin refs. safe to call once per successful open
void celgato_usb_device_close(celgato_usb_device *device);

void celgato_usb_device_get_info(const celgato_usb_device *device, celgato_usb_device_info *out_info);

// raw ep0 control transfer (setup packet + optional data stage), always the DeviceRequestTO flavour so a
// wedged card can't block the caller forever (timeout_ms 0 == 500)
// direction comes from bm_request_type bit 7, data may be null when length == 0
// a short OUT data stage is kIOReturnUnderrun, an IN stage that claims more than length is kIOReturnOverrun
// returns IOReturn, out_transferred gets wLenDone (clamped to length) when non-null
int32_t celgato_usb_control_request(celgato_usb_device *device,
                                    uint8_t bm_request_type,
                                    uint8_t b_request,
                                    uint16_t w_value,
                                    uint16_t w_index,
                                    void *_Nullable data,
                                    uint16_t length,
                                    uint32_t *_Nullable out_transferred,
                                    uint32_t timeout_ms);

// cheap registry check, no plugin creation. location_id 0 == any
bool celgato_usb_device_is_present(uint16_t vendor_id, const uint16_t *product_ids, size_t product_id_count,
                                   uint32_t location_id);

// is this exact enumeration (celgato_usb_device_info.registry_entry_id) still in the registry
bool celgato_usb_registry_entry_is_present(uint64_t registry_entry_id);

// mach_error_string wrapper so swift can show something readable
const char *celgato_usb_error_string(int32_t code);

// hotplug: handler fires on `queue` for every arrival / removal of a matching device
// only changes after create are reported, check the initial state w/ celgato_usb_device_is_present
// product_id + registry_entry_id are 0 when a removed service couldn't be read anymore
// `queue` must be serial and it owns the monitor: create, destroy and every callback happen on it
typedef void (^celgato_usb_hotplug_handler)(bool arrived, uint16_t product_id, uint64_t registry_entry_id) __attribute__((swift_attr("@Sendable")));

celgato_usb_monitor *_Nullable celgato_usb_monitor_create(uint16_t vendor_id,
                                                          const uint16_t *product_ids,
                                                          size_t product_id_count,
                                                          dispatch_queue_t queue,
                                                          celgato_usb_hotplug_handler handler);

// must run on the monitor's queue (asserted). safe from inside the handler: no callback fires after it
// returns, and the memory is freed on a later turn of the queue
void celgato_usb_monitor_destroy(celgato_usb_monitor *monitor);

#ifdef __cplusplus
}
#endif

#pragma clang assume_nonnull end

#endif // CELGATOUSB_H
