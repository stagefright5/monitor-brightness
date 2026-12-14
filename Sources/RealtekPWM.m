#import "RealtekPWM.h"

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#include <dlfcn.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef CFTypeRef IOAVServiceRef;

extern IOAVServiceRef IOAVServiceCreateWithService(CFAllocatorRef allocator, io_service_t service);
extern IOReturn IOAVServiceReadI2C(IOAVServiceRef service, uint32_t chipAddress, uint32_t offset, void *outputBuffer, uint32_t outputBufferSize);
extern IOReturn IOAVServiceWriteI2C(IOAVServiceRef service, uint32_t chipAddress, uint32_t dataAddress, void *inputBuffer, uint32_t inputBufferSize);

typedef CFDictionaryRef (*CoreDisplayCreateInfoDictFn)(CGDirectDisplayID);

// Realtek RTD2xxx debug I2C slave (7-bit 0x35 = 8-bit 0x6A).
// Active when the monitor's OSD DDC/CI setting is off (common on portable monitors).
static const uint32_t kRTDDebugChipAddress = 0x35;
static const uint32_t kRTDSubCmdReadXData  = 0x3A;
static const uint32_t kRTDSubCmdWriteXData = 0x3B;

// Fixed silicon register addresses on Realtek RTD2556 / RTD2xxx scalers.
static const uint16_t kRegScalerID        = 0x0000; // 0xD0 on RTD2556
static const uint16_t kRegIICSetSlave     = 0xFF23; // Expected 0x6A in debug mode
static const uint16_t kRegIICSubIn        = 0xFF24; // Latches last sub-command (0x3A)
static const uint16_t kRegPWMEn           = 0xFF48; // Bit 0: PWM0 enable
static const uint16_t kRegPWMCk           = 0xFF49; // Bit 0: PWM0 clock enable
static const uint16_t kRegPWM0DutyHigh    = 0xFF4A; // PWM0 8-bit duty register
static const uint16_t kRegPWMDutyType     = 0xFF53; // Bit 0: 1 = active-low (255 - duty)
static const uint16_t kRegPWMCntMode      = 0xFF54; // Bit 0: 0 = 8-bit PWM0
static const uint16_t kRegPWMPinRelease   = 0xFFF2; // Bit 0: 0 = PWM0 pin routed (not released)

// ARZOPA (GWD 0x1EE4, model 0x0161, RTD2556) firmware OSD RAM addresses, verified
// dynamically against live hardware PWM state before every write.
static const uint32_t kArzopaVendorID     = 0x1EE4;
static const uint32_t kArzopaModelID      = 0x0161;
static const uint8_t  kRTD2556ScalerID    = 0xD0;
static const uint16_t kArzopaOsdDutyHi    = 0xDAC7; // 0x00 (high byte of usBacklight)
static const uint16_t kArzopaOsdDutyLo    = 0xDAC8; // 0x1E..0xFF (matches 255 - FF4A; drives monitor OSD)

// Realtek RTD2556 PercentToRealValue curve: min=0x1E (30), center=0x8E (142), max=0xFF (255).
// Matches ARZOPA's physical OSD buttons exactly and never blacks out the backlight at 0%.
static const int kPWMMinDuty    = 0x1E; // 30  (0%  -> FF4A = 0xE1)
static const int kPWMCenterDuty = 0x8E; // 142 (50% -> FF4A = 0x71)
static const int kPWMMaxDuty    = 0xFF; // 255 (100% -> FF4A = 0x00)

// Timing between I2C transactions. IOAVServiceReadI2C sends a 1-byte offset (0x00) before
// reading, so we also wait briefly after each read for the MCU main loop to clear it.
static const useconds_t kRTDSettleDelayUS   = 20000;
static const useconds_t kRTDPostReadDelayUS = 10000;
static const useconds_t kRTDBusyRetryDelayUS = 45000;

static int percentToDuty(int percent) {
    if (percent < 0) percent = 0;
    if (percent > 100) percent = 100;
    int duty;
    if (percent <= 50) {
        duty = (int)lround((double)kPWMMinDuty + (double)(kPWMCenterDuty - kPWMMinDuty) * (double)percent / 50.0);
    } else {
        duty = (int)lround((double)kPWMCenterDuty + (double)(kPWMMaxDuty - kPWMCenterDuty) * (double)(percent - 50) / 50.0);
    }
    if (duty < kPWMMinDuty) duty = kPWMMinDuty;
    if (duty > kPWMMaxDuty) duty = kPWMMaxDuty;
    return duty;
}

uint8_t rtd_pwm_percent_to_reg(int percent, bool inverted) {
    int duty = percentToDuty(percent);
    return (uint8_t)(inverted ? (255 - duty) : duty);
}

int rtd_pwm_reg_to_percent(uint8_t reg, bool inverted) {
    int duty = inverted ? (255 - (int)reg) : (int)reg;
    if (duty <= kPWMMinDuty) return 0;
    if (duty >= kPWMMaxDuty) return 100;
    int percent;
    if (duty <= kPWMCenterDuty) {
        percent = (int)lround((double)(duty - kPWMMinDuty) * 50.0 / (double)(kPWMCenterDuty - kPWMMinDuty));
    } else {
        percent = 50 + (int)lround((double)(duty - kPWMCenterDuty) * 50.0 / (double)(kPWMMaxDuty - kPWMCenterDuty));
    }
    if (percent < 0) percent = 0;
    if (percent > 100) percent = 100;
    return percent;
}

static CoreDisplayCreateInfoDictFn getCoreDisplayInfoFn(void) {
    static CoreDisplayCreateInfoDictFn fn = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fn = (CoreDisplayCreateInfoDictFn)dlsym(RTLD_DEFAULT, "CoreDisplay_DisplayCreateInfoDictionary");
    });
    return fn;
}

/// Extracts the framebuffer node name (e.g. "dispext0") from an IODisplayLocation path like:
/// "IOService:/AppleARMPE/arm-io@10F00000/AppleH15IO/dispext0@C0000000/IOMobileFramebufferShim"
static NSString *extractDispNodeName(NSString *ioLocation) {
    if (!ioLocation) return nil;
    NSArray<NSString *> *parts = [ioLocation componentsSeparatedByString:@"/"];
    for (NSInteger i = (NSInteger)parts.count - 1; i >= 0; i--) {
        NSString *part = parts[i];
        if ([part hasPrefix:@"dispext"]) {
            NSRange at = [part rangeOfString:@"@"];
            return at.location != NSNotFound ? [part substringToIndex:at.location] : part;
        }
    }
    return nil;
}

static bool isExternalProxy(io_service_t service) {
    CFTypeRef location = IORegistryEntryCreateCFProperty(service, CFSTR("Location"), kCFAllocatorDefault, 0);
    if (!location) return false;
    bool external = (CFGetTypeID(location) == CFStringGetTypeID()) &&
                    (CFStringCompare((CFStringRef)location, CFSTR("External"), 0) == kCFCompareEqualTo);
    CFRelease(location);
    return external;
}

typedef struct {
    IOAVServiceRef service;
    uint32_t vendorID;
    uint32_t modelID;
} DisplayHandle;

static DisplayHandle openDisplayForUUID(const char *displayUUID) {
    DisplayHandle handle = { .service = NULL, .vendorID = 0, .modelID = 0 };
    if (!displayUUID || displayUUID[0] == '\0') return handle;
    CoreDisplayCreateInfoDictFn createInfo = getCoreDisplayInfoFn();
    if (!createInfo) return handle;

    NSString *targetUUID = [NSString stringWithUTF8String:displayUUID];
    if (!targetUUID) return handle;

    CGDirectDisplayID displays[16];
    CGDisplayCount count = 0;
    if (CGGetOnlineDisplayList(16, displays, &count) != kCGErrorSuccess) return handle;

    NSString *ioLocation = nil;
    for (CGDisplayCount i = 0; i < count; i++) {
        if (CGDisplayIsBuiltin(displays[i])) continue;
        CFDictionaryRef info = createInfo(displays[i]);
        if (!info) continue;
        NSString *uuid = [(__bridge NSDictionary *)info objectForKey:@"kCGDisplayUUID"];
        NSString *loc = [(__bridge NSDictionary *)info objectForKey:@"IODisplayLocation"];
        if (uuid && loc && [uuid caseInsensitiveCompare:targetUUID] == NSOrderedSame) {
            ioLocation = [loc copy];
            handle.vendorID = CGDisplayVendorNumber(displays[i]);
            handle.modelID = CGDisplayModelNumber(displays[i]);
            CFRelease(info);
            break;
        }
        CFRelease(info);
    }
    if (!ioLocation) return handle;

    // Strategy 1: Match the external DCPAVServiceProxy whose EPIC parent name begins with "<dispextN>:".
    NSString *dispNode = extractDispNodeName(ioLocation);
    if (dispNode) {
        NSString *prefix = [dispNode stringByAppendingString:@":"];
        io_iterator_t iter = MACH_PORT_NULL;
        if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iter) == KERN_SUCCESS) {
            io_service_t service;
            while ((service = IOIteratorNext(iter)) != MACH_PORT_NULL) {
                if (isExternalProxy(service)) {
                    io_registry_entry_t parent = MACH_PORT_NULL;
                    if (IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent) == KERN_SUCCESS) {
                        io_name_t parentName;
                        if (IORegistryEntryGetName(parent, parentName) == KERN_SUCCESS) {
                            NSString *name = [NSString stringWithUTF8String:parentName];
                            if ([name hasPrefix:prefix]) {
                                handle.service = IOAVServiceCreateWithService(kCFAllocatorDefault, service);
                                IOObjectRelease(parent);
                                IOObjectRelease(service);
                                IOObjectRelease(iter);
                                return handle;
                            }
                        }
                        IOObjectRelease(parent);
                    }
                }
                IOObjectRelease(service);
            }
            IOObjectRelease(iter);
        }
    }

    // Strategy 2: Fallback matching m1ddc's IOMobileFramebuffer traversal order.
    io_service_t adapter = IORegistryEntryCopyFromPath(kIOMainPortDefault, (__bridge CFStringRef)ioLocation);
    if (adapter == MACH_PORT_NULL) return handle;

    uint64_t selectedAdapterID = 0;
    kern_return_t kr = IORegistryEntryGetRegistryEntryID(adapter, &selectedAdapterID);
    IOObjectRelease(adapter);
    if (kr != KERN_SUCCESS) return handle;

    io_registry_entry_t root = IORegistryGetRootEntry(kIOMainPortDefault);
    if (root == MACH_PORT_NULL) return handle;

    io_iterator_t iter = MACH_PORT_NULL;
    kr = IORegistryEntryCreateIterator(root, kIOServicePlane, kIORegistryIterateRecursively, &iter);
    IOObjectRelease(root);
    if (kr != KERN_SUCCESS) return handle;

    bool framebufferMatches = false;
    io_service_t service;
    while ((service = IOIteratorNext(iter)) != MACH_PORT_NULL) {
        if (IOObjectConformsTo(service, "IOMobileFramebuffer")) {
            uint64_t fbID = 0;
            framebufferMatches = (IORegistryEntryGetRegistryEntryID(service, &fbID) == KERN_SUCCESS) &&
                                 (fbID == selectedAdapterID);
            IOObjectRelease(service);
            continue;
        }
        io_name_t name;
        if (framebufferMatches &&
            IORegistryEntryGetName(service, name) == KERN_SUCCESS &&
            strcmp(name, "DCPAVServiceProxy") == 0 &&
            isExternalProxy(service)) {
            handle.service = IOAVServiceCreateWithService(kCFAllocatorDefault, service);
            IOObjectRelease(service);
            if (handle.service) break;
            continue;
        }
        IOObjectRelease(service);
    }
    IOObjectRelease(iter);
    return handle;
}

static bool rtdReadXDataOnce(IOAVServiceRef av, uint16_t addr, useconds_t settleUS, uint8_t *outValue) {
    uint8_t args[2] = { (uint8_t)(addr & 0xFF), (uint8_t)(addr >> 8) };
    if (IOAVServiceWriteI2C(av, kRTDDebugChipAddress, kRTDSubCmdReadXData, args, sizeof(args)) != kIOReturnSuccess) {
        return false;
    }
    usleep(settleUS);
    uint8_t value = 0;
    if (IOAVServiceReadI2C(av, kRTDDebugChipAddress, 0x00, &value, 1) != kIOReturnSuccess) {
        return false;
    }
    usleep(kRTDPostReadDelayUS);
    *outValue = value;
    return true;
}

static bool rtdReadXData(IOAVServiceRef av, uint16_t addr, uint8_t *outValue) {
    uint8_t value = 0;
    if (rtdReadXDataOnce(av, addr, kRTDSettleDelayUS, &value)) {
        // When the scaler main loop is busy (e.g. while drawing the OSD), a fast read can
        // echo the address high byte; retry once with a longer settle window to confirm.
        if (value != (uint8_t)(addr >> 8)) {
            *outValue = value;
            return true;
        }
    }
    usleep(15000);
    return rtdReadXDataOnce(av, addr, kRTDBusyRetryDelayUS, outValue);
}

static bool rtdReadExpected(IOAVServiceRef av, uint16_t addr, uint8_t expected) {
    for (int attempt = 0; attempt < 2; attempt++) {
        uint8_t value = 0;
        if (rtdReadXData(av, addr, &value) && value == expected) {
            return true;
        }
        usleep(20000);
    }
    return false;
}

static bool rtdWriteXData(IOAVServiceRef av, uint16_t addr, uint8_t value) {
    uint8_t args[3] = { (uint8_t)(addr & 0xFF), (uint8_t)(addr >> 8), value };
    if (IOAVServiceWriteI2C(av, kRTDDebugChipAddress, kRTDSubCmdWriteXData, args, sizeof(args)) != kIOReturnSuccess) {
        return false;
    }
    usleep(kRTDSettleDelayUS);
    return true;
}

/// Checks whether the ARZOPA OSD backlight variable (0xDAC7..0xDAC8 = usBacklight) matches
/// the live hardware PWM state. Only returns true when vendor/model/scaler ID and live RAM
/// invariants all agree.
static bool verifyArzopaOsdSync(DisplayHandle handle, uint8_t dutyReg, bool inverted) {
    if (handle.vendorID != kArzopaVendorID || handle.modelID != kArzopaModelID) {
        return false;
    }
    uint8_t scalerID = 0;
    if (!rtdReadXData(handle.service, kRegScalerID, &scalerID) || scalerID != kRTD2556ScalerID) {
        return false;
    }
    uint8_t dutyHi = 0, dutyLo = 0;
    if (!rtdReadXData(handle.service, kArzopaOsdDutyHi, &dutyHi) || dutyHi != 0x00) return false;
    if (!rtdReadXData(handle.service, kArzopaOsdDutyLo, &dutyLo)) return false;

    int hwDuty = inverted ? (255 - (int)dutyReg) : (int)dutyReg;
    return abs((int)dutyLo - hwDuty) <= 2;
}

static RealtekPWMInfo probeHandle(DisplayHandle handle, bool checkOsdSync) {
    RealtekPWMInfo info = { .supported = false, .inverted = true, .osdSync = false, .dutyReg = 0, .percent = -1 };
    if (!handle.service) return info;

    // Fingerprint 1 & 2: Confirm Realtek debug I2C slave (0xFF23 == 0x6A) and that the
    // scaler actively latched our 0x3A read sub-command (0xFF24 == 0x3A).
    if (!rtdReadExpected(handle.service, kRegIICSetSlave, 0x6A)) return info;
    if (!rtdReadExpected(handle.service, kRegIICSubIn, kRTDSubCmdReadXData)) return info;

    // Verify hardware PWM0 is enabled, clocked, 8-bit, and actively routed to its output pin.
    uint8_t pwmEn = 0, pwmCk = 0, pinRelease = 0, dutyType = 0, cntMode = 0, dutyReg = 0;
    if (!rtdReadXData(handle.service, kRegPWMEn, &pwmEn) || (pwmEn & 0x01) == 0) return info;
    if (!rtdReadXData(handle.service, kRegPWMCk, &pwmCk) || (pwmCk & 0x01) == 0) return info;
    if (!rtdReadXData(handle.service, kRegPWMPinRelease, &pinRelease) || (pinRelease & 0x01) != 0) return info;
    if (!rtdReadXData(handle.service, kRegPWMCntMode, &cntMode) || (cntMode & 0x01) != 0) return info;
    if (!rtdReadXData(handle.service, kRegPWMDutyType, &dutyType)) return info;
    if (!rtdReadXData(handle.service, kRegPWM0DutyHigh, &dutyReg)) return info;

    info.supported = true;
    info.inverted = (dutyType & 0x01) != 0;
    info.dutyReg = dutyReg;
    info.percent = rtd_pwm_reg_to_percent(dutyReg, info.inverted);
    if (checkOsdSync) {
        info.osdSync = verifyArzopaOsdSync(handle, dutyReg, info.inverted);
    }
    return info;
}

RealtekPWMInfo rtd_pwm_probe(const char *displayUUID) {
    RealtekPWMInfo info = { .supported = false, .inverted = true, .osdSync = false, .dutyReg = 0, .percent = -1 };
    DisplayHandle handle = openDisplayForUUID(displayUUID);
    if (!handle.service) return info;
    info = probeHandle(handle, true);
    CFRelease(handle.service);
    return info;
}

int rtd_pwm_get(const char *displayUUID) {
    RealtekPWMInfo info = rtd_pwm_probe(displayUUID);
    return info.supported ? info.percent : -1;
}

int rtd_pwm_set(const char *displayUUID, int percent) {
    DisplayHandle handle = openDisplayForUUID(displayUUID);
    if (!handle.service) return -1;

    // Verify the Realtek debug slave is live, PWM0 is active, and check OSD sync invariant.
    RealtekPWMInfo info = probeHandle(handle, true);
    if (!info.supported) {
        CFRelease(handle.service);
        return -1;
    }

    int clamped = percent < 0 ? 0 : (percent > 100 ? 100 : percent);
    int targetDuty = percentToDuty(clamped);
    uint8_t targetReg = (uint8_t)(info.inverted ? (255 - targetDuty) : targetDuty);

    if (!rtdWriteXData(handle.service, kRegPWM0DutyHigh, targetReg)) {
        CFRelease(handle.service);
        return -1;
    }

    // Keep the ARZOPA's on-screen OSD brightness bar & physical buttons in sync.
    if (info.osdSync) {
        (void)rtdWriteXData(handle.service, kArzopaOsdDutyLo, (uint8_t)targetDuty);
    }

    uint8_t readback = 0;
    if (!rtdReadXData(handle.service, kRegPWM0DutyHigh, &readback)) {
        CFRelease(handle.service);
        return -1;
    }
    CFRelease(handle.service);

    return rtd_pwm_reg_to_percent(readback, info.inverted);
}
