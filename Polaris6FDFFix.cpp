#include <Headers/kern_api.hpp>
#include <Headers/plugin_start.hpp>
#include <IOKit/IOLib.h>
#include <libkern/c++/OSMetaClass.h>
#include <libkern/libkern.h>

namespace {
using PopulateDeviceInfo = int32_t (*)(void *);
using EnableCrtc = void (*)(void *, bool, bool);
using RegSvcRead32 = uint32_t (*)(void *, uint32_t);
using RegSvcWrite32 = void (*)(void *, uint32_t, uint32_t);

constexpr uintptr_t kMinKernelAddr = 0xffff800000000000ULL;
constexpr uint32_t kPolarisFamily = 0x82U;
constexpr uint32_t kPolaris20XlDevId = 0x6fdfU;
constexpr uint32_t kPolaris20XlEmulRev = 0x50U;
constexpr uint32_t kVgaControlRegs[6] {0x330U, 0x338U, 0x3e0U, 0x3e4U, 0x3e8U, 0x3ecU};

constexpr char kPopulateDeviceInfoSym[] = "__ZN17ASIC_INFO__BAFFIN18populateDeviceInfoEv";
constexpr char kEnableCrtcSym[] = "__ZN21BaffinTimingGenerator10enableCrtcEbb";

const char *kAmd9500Paths[] {
    "/System/Library/Extensions/AMD9500Controller.kext/Contents/MacOS/AMD9500Controller"
};
KernelPatcher::KextInfo kAmd9500Info {
    "com.apple.kext.AMD9500Controller", kAmd9500Paths, arrsize(kAmd9500Paths), {true}, {}
};

const char *kBootargOff[] {"-polaris6fdfoff"};
const char *kBootargDebug[] {"-polaris6fdfdbg"};
const char *kBootargBeta[] {"-polaris6fdfbeta"};

mach_vm_address_t originalPopulateDeviceInfo {};
mach_vm_address_t originalEnableCrtc {};
uint32_t polaris6fdfDetected {};

inline bool isKernelPtr(const void *ptr) {
    return reinterpret_cast<uintptr_t>(ptr) >= kMinKernelAddr;
}

inline bool isKernelAddr(uintptr_t addr) {
    return addr >= kMinKernelAddr;
}

template <typename T>
inline T readField(const void *base, size_t offset) {
    T value {};
    memcpy(&value, static_cast<const uint8_t *>(base) + offset, sizeof(T));
    return value;
}

bool inRange(mach_vm_address_t addr, mach_vm_address_t start, size_t size) {
    return addr != 0 && addr >= start && addr < start + size;
}

bool hasClassName(const void *obj, const char *expected) {
    if (!isKernelPtr(obj)) {
        return false;
    }
    const auto *base = reinterpret_cast<const OSMetaClassBase *>(obj);
    const OSMetaClass *meta = base->getMetaClass();
    if (!isKernelPtr(meta)) {
        return false;
    }
    const char *name = meta->getClassName();
    return isKernelPtr(name) && strcmp(name, expected) == 0;
}

bool resolveRegService(void *tg, void *&outRegSvc, RegSvcRead32 &outRead, RegSvcWrite32 &outWrite) {
    if (!hasClassName(tg, "BaffinTimingGenerator")) {
        return false;
    }
    void *regSvc = readField<void *>(tg, 0x18);
    if (!hasClassName(regSvc, "BaffinRegisterService") &&
        !hasClassName(regSvc, "ARegisterService")) {
        return false;
    }
    const auto *vtable = readField<const uint8_t *>(regSvc, 0);
    if (!isKernelPtr(vtable)) {
        return false;
    }
    const uintptr_t readAddr = readField<uintptr_t>(vtable, 0x148);
    const uintptr_t writeAddr = readField<uintptr_t>(vtable, 0x130);
    if (!isKernelAddr(readAddr) || !isKernelAddr(writeAddr) || readAddr == writeAddr) {
        return false;
    }
    outRegSvc = regSvc;
    outRead = reinterpret_cast<RegSvcRead32>(readAddr);
    outWrite = reinterpret_cast<RegSvcWrite32>(writeAddr);
    return true;
}

void clearVgaControlRegs(void *regSvc, RegSvcRead32 read32, RegSvcWrite32 write32) {
    for (uint32_t reg : kVgaControlRegs) {
        if (read32(regSvc, reg) & 1U) {
            write32(regSvc, reg, 0U);
        }
    }
}

int32_t fixBaffinAsicInfo(void *asicInfo) {
    const int32_t ret = reinterpret_cast<PopulateDeviceInfo>(originalPopulateDeviceInfo)(asicInfo);
    if (!isKernelPtr(asicInfo)) {
        return ret;
    }
    const uint32_t family = readField<uint32_t>(asicInfo, 0x40);
    const uint32_t devId = readField<uint32_t>(asicInfo, 0x44);
    const uint32_t oldEmul = readField<uint32_t>(asicInfo, 0x4c);
    if (family == kPolarisFamily && devId == kPolaris20XlDevId) {
        __atomic_store_n(&polaris6fdfDetected, 1U, __ATOMIC_RELEASE);
        if (oldEmul == 0xffU) {
            const uint32_t newEmul = kPolaris20XlEmulRev;
            memcpy(static_cast<uint8_t *>(asicInfo) + 0x4c, &newEmul, sizeof(newEmul));
        }
    }
    return ret;
}

void fixEnableCrtc(void *tg, bool enable, bool arg2) {
    void *regSvc = nullptr;
    RegSvcRead32 read32 = nullptr;
    RegSvcWrite32 write32 = nullptr;
    const bool applyFix = enable &&
                          __atomic_load_n(&polaris6fdfDetected, __ATOMIC_ACQUIRE) != 0U &&
                          resolveRegService(tg, regSvc, read32, write32);
    if (applyFix) {
        clearVgaControlRegs(regSvc, read32, write32);
    }
    reinterpret_cast<EnableCrtc>(originalEnableCrtc)(tg, enable, arg2);
    if (applyFix) {
        clearVgaControlRegs(regSvc, read32, write32);
    }
}

void onAmd9500Load(void *, KernelPatcher &patcher, size_t index,
                   mach_vm_address_t start, size_t size) {
    if (index != kAmd9500Info.loadIndex) {
        return;
    }

    if (!originalPopulateDeviceInfo) {
        const auto addr = patcher.solveSymbol(index, kPopulateDeviceInfoSym);
        if (inRange(addr, start, size)) {
            KernelPatcher::RouteRequest req {
                kPopulateDeviceInfoSym, fixBaffinAsicInfo, originalPopulateDeviceInfo
            };
            if (!patcher.routeMultiple(index, &req, 1, start, size)) {
                patcher.clearError();
                SYSLOG("p6fdf", "failed to route %s", kPopulateDeviceInfoSym);
            }
        } else {
            patcher.clearError();
            SYSLOG("p6fdf", "symbol %s out of range", kPopulateDeviceInfoSym);
        }
    }

    if (!originalEnableCrtc) {
        const auto addr = patcher.solveSymbol(index, kEnableCrtcSym);
        if (inRange(addr, start, size)) {
            KernelPatcher::RouteRequest req {
                kEnableCrtcSym, fixEnableCrtc, originalEnableCrtc
            };
            if (!patcher.routeMultiple(index, &req, 1, start, size)) {
                patcher.clearError();
                SYSLOG("p6fdf", "failed to route %s", kEnableCrtcSym);
            }
        } else {
            patcher.clearError();
            SYSLOG("p6fdf", "symbol %s out of range", kEnableCrtcSym);
        }
    }
}

void startPlugin() {
    if (lilu.onKextLoad(&kAmd9500Info, 1, onAmd9500Load) != LiluAPI::Error::NoError) {
        SYSLOG("p6fdf", "unable to register AMD9500Controller load callback");
    }
}
}

PluginConfiguration ADDPR(config) {
    xStringify(PRODUCT_NAME),
    parseModuleVersion(xStringify(MODULE_VERSION)),
    LiluAPI::AllowNormal | LiluAPI::AllowInstallerRecovery,
    kBootargOff,
    arrsize(kBootargOff),
    kBootargDebug,
    arrsize(kBootargDebug),
    kBootargBeta,
    arrsize(kBootargBeta),
    KernelVersion::Catalina,
    KernelVersion::Tahoe,
    startPlugin,
};
