#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static void inspectClass(const char *className) {
    io_iterator_t services = IO_OBJECT_NULL;
    kern_return_t status = IOServiceGetMatchingServices(
        kIOMainPortDefault, IOServiceMatching(className), &services);
    if (status != KERN_SUCCESS) {
        printf("IORegistry %s error: 0x%x\n", className, status);
        return;
    }

    unsigned found = 0;
    for (io_service_t entry; (entry = IOIteratorNext(services));) {
        io_name_t name;
        uint64_t registryID = 0;
        if (IORegistryEntryGetName(entry, name) == KERN_SUCCESS &&
            IORegistryEntryGetRegistryEntryID(entry, &registryID) == KERN_SUCCESS) {
            printf("IORegistry %s %s id=0x%llx\n", className, name, registryID);
        }
        ++found;
        IOObjectRelease(entry);
    }
    IOObjectRelease(services);
    printf("IORegistry %s instances=%u\n", className, found);
}

static bool openAMDFramebuffer(io_connect_t *outConnect) {
    io_iterator_t services = IO_OBJECT_NULL;
    kern_return_t status = IOServiceGetMatchingServices(
        kIOMainPortDefault, IOServiceMatching("AMDFramebuffer"), &services);
    if (status != KERN_SUCCESS) {
        fprintf(stderr, "IOFramebuffer match error=0x%x\n", status);
        return false;
    }
    io_service_t entry = IOIteratorNext(services);
    IOObjectRelease(services);
    if (entry == IO_OBJECT_NULL) {
        fputs("IOFramebuffer service not found\n", stderr);
        return false;
    }
    io_connect_t connect = IO_OBJECT_NULL;
    status = IOServiceOpen(entry, mach_task_self(), 0 /* kIOFBServerConnectType */, &connect);
    IOObjectRelease(entry);
    printf("IOFramebuffer open status=0x%x connect=0x%x\n", status, connect);
    if (status != KERN_SUCCESS || connect == IO_OBJECT_NULL) {
        return false;
    }
    *outConnect = connect;
    return true;
}

static int tryBlit(id<MTLDevice> device) {
    puts("Metal creating command queue");
    id<MTLCommandQueue> queue = [device newCommandQueue];
    if (queue == nil) {
        fputs("Metal command queue unavailable\n", stderr);
        return 4;
    }

    puts("Metal allocating a shared buffer");
    const NSUInteger size = 4096;
    id<MTLBuffer> buffer = nil;
    for (int attempt = 0; attempt < 6; ++attempt) {
        buffer = [device newBufferWithLength:size options:MTLResourceStorageModeShared];
        if (buffer && buffer.contents) {
            break;
        }
        usleep(300000);
    }
    if (!buffer || !buffer.contents) {
        fputs("Metal shared buffer unavailable\n", stderr);
        return 5;
    }
    id<MTLCommandBuffer> command = [queue commandBuffer];
    id<MTLBlitCommandEncoder> encoder = [command blitCommandEncoder];
    if (!command || !encoder) {
        fputs("Metal command buffer or blit encoder unavailable\n", stderr);
        return 5;
    }

    memset(buffer.contents, 0, size);
    [encoder fillBuffer:buffer range:NSMakeRange(0, size) value:0x5a];
    [encoder endEncoding];
    puts("Metal submitting GPU fill");
    [command commit];
    [command waitUntilCompleted];
    if (command.status != MTLCommandBufferStatusCompleted) {
        fprintf(stderr, "Metal command status=%lu error=%s\n",
                (unsigned long)command.status, command.error.localizedDescription.UTF8String ?: "none");
        return 6;
    }
    const unsigned char *bytes = buffer.contents;
    for (NSUInteger i = 0; i < size; ++i) {
        if (bytes[i] != 0x5a) {
            fprintf(stderr, "Metal buffer mismatch at %lu\n", (unsigned long)i);
            return 7;
        }
    }
    printf("Metal GPU fill and readback passed (%lu bytes)\n", (unsigned long)size);
    return 0;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        setvbuf(stdout, NULL, _IONBF, 0);
        bool openFb = false;
        const char *mode = argc == 1 ? "--inspect" : NULL;
        for (int i = 1; i < argc; ++i) {
            if (!strcmp(argv[i], "--open-fb")) {
                openFb = true;
            } else if (!mode && (!strcmp(argv[i], "--inspect") || !strcmp(argv[i], "--metal") ||
                                 !strcmp(argv[i], "--blit"))) {
                mode = argv[i];
            } else {
                mode = "";
                break;
            }
        }
        if (!mode) {
            mode = "";
        }
        if (!strcmp(mode, "--inspect") && !openFb) {
            inspectClass("IOAccelerator");
            inspectClass("AMDFramebuffer");
            inspectClass("AppleDisplay");
            return 0;
        }
        if (strcmp(mode, "--metal") && strcmp(mode, "--blit")) {
            fputs("usage: gpu_probe [--open-fb] [--inspect | --metal | --blit]\n", stderr);
            return 2;
        }

        io_connect_t fbConnect = IO_OBJECT_NULL;
        if (openFb) {
            if (!openAMDFramebuffer(&fbConnect)) {
                return 8;
            }
            usleep(200000);
        }

        puts("Metal enumerating devices");
        id<MTLDevice> device = nil;
        for (id<MTLDevice> candidate in MTLCopyAllDevices()) {
            printf("Metal device=%s registryID=0x%llx\n",
                   candidate.name.UTF8String, candidate.registryID);
            if (device == nil && [candidate.name rangeOfString:@"AMD Radeon"].location != NSNotFound) {
                device = candidate;
            }
        }
        int rc = 3;
        if (device == nil) {
            fputs("Metal AMD Radeon device unavailable\n", stderr);
        } else {
            rc = !strcmp(mode, "--blit") ? tryBlit(device) : 0;
        }
        if (fbConnect != IO_OBJECT_NULL) {
            IOServiceClose(fbConnect);
        }
        return rc;
    }
}
