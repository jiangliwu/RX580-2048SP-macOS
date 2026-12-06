#include <mach/mach_types.h>
#include <mach/kmod.h>

#define STRINGIFY_INNER(value) #value
#define STRINGIFY(value) STRINGIFY_INNER(value)
#define DECLARE_MODULE(name, version) KMOD_EXPLICIT_DECL(name, version, _start, _stop)

extern kern_return_t _start(kmod_info_t *, void *);
extern kern_return_t _stop(kmod_info_t *, void *);
extern kern_return_t Polaris6FDFFix_kern_start(kmod_info_t *, void *);
extern kern_return_t Polaris6FDFFix_kern_stop(kmod_info_t *, void *);

__attribute__((visibility("default")))
DECLARE_MODULE(MODULE_NAME, STRINGIFY(MODULE_VERSION))

__private_extern__ kmod_start_func_t *_realmain = Polaris6FDFFix_kern_start;
__private_extern__ kmod_stop_func_t *_antimain = Polaris6FDFFix_kern_stop;
__private_extern__ int _kext_apple_cc = __APPLE_CC__;
