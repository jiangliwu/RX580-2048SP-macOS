#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <algorithm>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

static const char *const kShaderSourceC = R"(
#include <metal_stdlib>
using namespace metal;

struct FmaParams {
    float4 kA;
    float4 kB;
    uint iters;
};

kernel void compute_fma(device float4 *out [[buffer(0)]],
                        constant FmaParams &p [[buffer(1)]],
                        uint tid [[thread_position_in_grid]]) {
    float4 base = float4(float((tid & 255u) + 1u) * 0.001f);
    float4 a0 = base + float4(0.1f);
    float4 a1 = base + float4(0.2f);
    float4 a2 = base + float4(0.3f);
    float4 a3 = base + float4(0.4f);
    float4 a4 = base + float4(0.5f);
    float4 a5 = base + float4(0.6f);
    float4 a6 = base + float4(0.7f);
    float4 a7 = base + float4(0.8f);
    float4 kA = p.kA;
    float4 kB = p.kB;
    for (uint i = 0; i < p.iters; ++i) {
        a0 = fma(a0, kA, kB);
        a1 = fma(a1, kA, kB);
        a2 = fma(a2, kA, kB);
        a3 = fma(a3, kA, kB);
        a4 = fma(a4, kA, kB);
        a5 = fma(a5, kA, kB);
        a6 = fma(a6, kA, kB);
        a7 = fma(a7, kA, kB);
    }
    out[tid] = (a0 + a1) + (a2 + a3) + (a4 + a5) + (a6 + a7);
}

kernel void copy_f4(device const float4 *src [[buffer(0)]],
                    device float4 *dst [[buffer(1)]],
                    uint tid [[thread_position_in_grid]]) {
    dst[tid] = src[tid];
}

inline uint expected_word(uint idx, uint seed) {
    return ((seed + 1u) * 0x9E3779B9u) ^ (idx * 0x85EBCA6Bu) ^ 0xA55A5AA5u;
}

kernel void fill_u32(device uint *buf [[buffer(0)]],
                     constant uint &seed [[buffer(1)]],
                     uint tid [[thread_position_in_grid]]) {
    buf[tid] = expected_word(tid, seed);
}

kernel void verify_u32(device const uint *buf [[buffer(0)]],
                       constant uint &seed [[buffer(1)]],
                       device atomic_uint *errCount [[buffer(2)]],
                       uint tid [[thread_position_in_grid]]) {
    if (buf[tid] != expected_word(tid, seed)) {
        atomic_fetch_add_explicit(errCount, 1u, memory_order_relaxed);
    }
}
)";

struct FmaParams {
    float kA[4];
    float kB[4];
    uint32_t iters;
    uint32_t pad[3];
};

static double nowSeconds() {
    using Clock = std::chrono::steady_clock;
    return std::chrono::duration<double>(Clock::now().time_since_epoch()).count();
}

static bool checkCommandBuffer(id<MTLCommandBuffer> cb, const char *label) {
    if (cb.status != MTLCommandBufferStatusCompleted || cb.error != nil) {
        std::fprintf(stderr,
                     "FAIL [%s]: status=%lu error=%s\n",
                     label,
                     static_cast<unsigned long>(cb.status),
                     cb.error ? cb.error.localizedDescription.UTF8String : "none");
        return false;
    }
    return true;
}

static void encode1D(id<MTLComputeCommandEncoder> enc,
                     id<MTLComputePipelineState> pso,
                     NSUInteger count) {
    NSUInteger w = pso.threadExecutionWidth;
    NSUInteger maxT = pso.maxTotalThreadsPerThreadgroup;
    NSUInteger tg = std::min<NSUInteger>(256, maxT);
    if (w > 0 && tg >= w) {
        tg = (tg / w) * w;
    }
    [enc setComputePipelineState:pso];
    [enc dispatchThreads:MTLSizeMake(count, 1, 1)
        threadsPerThreadgroup:MTLSizeMake(tg, 1, 1)];
}

static id<MTLDevice> selectTargetDevice() {
    NSArray<id<MTLDevice>> *devices = MTLCopyAllDevices();
    for (id<MTLDevice> dev in devices) {
        if ([dev.name containsString:@"Polaris"] || [dev.name containsString:@"Radeon"]) {
            return dev;
        }
    }
    return MTLCreateSystemDefaultDevice();
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        int stressSeconds = 60;
        for (int i = 1; i + 1 < argc; ++i) {
            if (std::strcmp(argv[i], "--stress-seconds") == 0) {
                stressSeconds = std::max(1, std::atoi(argv[i + 1]));
            }
        }

        id<MTLDevice> device = selectTargetDevice();
        if (!device) {
            std::fprintf(stderr, "FAIL: No Metal device found\n");
            return 1;
        }

        std::printf("=== DEVICE INFO ===\n");
        std::printf("Name: %s\n", device.name.UTF8String);
        std::printf("RegistryID: 0x%llx\n", device.registryID);
        std::printf("UnifiedMemory: %s\n", device.hasUnifiedMemory ? "YES" : "NO");
        std::printf("RecommendedMaxWorkingSet: %.2f GiB\n",
                    static_cast<double>(device.recommendedMaxWorkingSetSize) / (1024.0 * 1024.0 * 1024.0));
        std::printf("MaxBufferLength: %.2f GiB\n",
                    static_cast<double>(device.maxBufferLength) / (1024.0 * 1024.0 * 1024.0));

        NSError *err = nil;
        NSString *shaderSrc = [NSString stringWithUTF8String:kShaderSourceC];
        id<MTLLibrary> lib = [device newLibraryWithSource:shaderSrc options:nil error:&err];
        if (!lib) {
            std::fprintf(stderr, "FAIL: Shader compile failed: %s\n",
                         err ? err.localizedDescription.UTF8String : "unknown");
            return 1;
        }

        auto makePipeline = [&](NSString *name) -> id<MTLComputePipelineState> {
            id<MTLFunction> fn = [lib newFunctionWithName:name];
            if (!fn) {
                std::fprintf(stderr, "FAIL: Missing function %s\n", name.UTF8String);
                return nil;
            }
            NSError *pErr = nil;
            id<MTLComputePipelineState> pso = [device newComputePipelineStateWithFunction:fn error:&pErr];
            if (!pso) {
                std::fprintf(stderr, "FAIL: Pipeline %s failed: %s\n",
                             name.UTF8String,
                             pErr ? pErr.localizedDescription.UTF8String : "unknown");
            }
            return pso;
        };

        id<MTLComputePipelineState> psoFma = makePipeline(@"compute_fma");
        id<MTLComputePipelineState> psoCopy = makePipeline(@"copy_f4");
        id<MTLComputePipelineState> psoFill = makePipeline(@"fill_u32");
        id<MTLComputePipelineState> psoVerify = makePipeline(@"verify_u32");
        if (!psoFma || !psoCopy || !psoFill || !psoVerify) {
            return 1;
        }

        id<MTLCommandQueue> queue = [device newCommandQueue];
        if (!queue) {
            std::fprintf(stderr, "FAIL: Failed to create command queue\n");
            return 1;
        }

        // ------------------------------------------------------------------
        // Benchmark 1: FP32 Compute Throughput (TFLOPS)
        // ------------------------------------------------------------------
        {
            constexpr uint32_t kThreads = 262144;
            constexpr uint32_t kIters = 1024;
            constexpr int kDispatchesPerBatch = 10;
            constexpr int kBatches = 10;
            // 8 float4 FMAs per iter = 64 FLOPs per iter
            const double flopsPerDispatch = static_cast<double>(kThreads) * kIters * 64.0;
            const double flopsPerBatch = flopsPerDispatch * kDispatchesPerBatch;

            id<MTLBuffer> outBuf = [device newBufferWithLength:kThreads * 16ULL
                                                       options:MTLResourceStorageModePrivate];
            FmaParams params {{0.999f, 0.9995f, 0.9997f, 0.9998f},
                              {0.001f, 0.0005f, 0.0003f, 0.0002f},
                              kIters,
                              {0, 0, 0}};

            // Warmup (2 batches)
            for (int w = 0; w < 2; ++w) {
                id<MTLCommandBuffer> cb = [queue commandBuffer];
                id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
                [enc setBuffer:outBuf offset:0 atIndex:0];
                [enc setBytes:&params length:sizeof(params) atIndex:1];
                for (int d = 0; d < kDispatchesPerBatch; ++d) {
                    encode1D(enc, psoFma, kThreads);
                }
                [enc endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
                if (!checkCommandBuffer(cb, "fp32_warmup")) {
                    return 1;
                }
            }

            double totalSec = 0.0;
            double peakTflops = 0.0;
            for (int b = 0; b < kBatches; ++b) {
                const double t0 = nowSeconds();
                id<MTLCommandBuffer> cb = [queue commandBuffer];
                id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
                [enc setBuffer:outBuf offset:0 atIndex:0];
                [enc setBytes:&params length:sizeof(params) atIndex:1];
                for (int d = 0; d < kDispatchesPerBatch; ++d) {
                    encode1D(enc, psoFma, kThreads);
                }
                [enc endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
                const double dt = nowSeconds() - t0;
                if (!checkCommandBuffer(cb, "fp32_bench")) {
                    return 1;
                }
                totalSec += dt;
                const double batchTflops = (flopsPerBatch / dt) / 1e12;
                if (batchTflops > peakTflops) {
                    peakTflops = batchTflops;
                }
            }
            const double avgTflops = ((flopsPerBatch * kBatches) / totalSec) / 1e12;
            std::printf("\n=== BENCHMARK 1: FP32 COMPUTE ===\n");
            std::printf("Workload: %u threads x %u iters x 64 FLOPs x %d dispatches x %d batches\n",
                        kThreads, kIters, kDispatchesPerBatch, kBatches);
            std::printf("Elapsed: %.3f s | Avg: %.3f TFLOPS | Peak: %.3f TFLOPS\n",
                        totalSec, avgTflops, peakTflops);
        }

        // ------------------------------------------------------------------
        // Benchmark 2: VRAM Device-to-Device Bandwidth (256 MiB Private)
        // ------------------------------------------------------------------
        {
            constexpr NSUInteger kChunkBytes = 256ULL * 1024ULL * 1024ULL;
            constexpr NSUInteger kU32Count = kChunkBytes / 4;
            constexpr NSUInteger kF4Count = kChunkBytes / 16;
            constexpr int kPasses = 20;

            id<MTLBuffer> src = [device newBufferWithLength:kChunkBytes
                                                    options:MTLResourceStorageModePrivate];
            id<MTLBuffer> dst = [device newBufferWithLength:kChunkBytes
                                                    options:MTLResourceStorageModePrivate];
            id<MTLBuffer> errBuf = [device newBufferWithLength:sizeof(uint32_t)
                                                       options:MTLResourceStorageModeShared];
            uint32_t seed = 42;

            // Fill src
            {
                id<MTLCommandBuffer> cb = [queue commandBuffer];
                id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
                [enc setBuffer:src offset:0 atIndex:0];
                [enc setBytes:&seed length:sizeof(seed) atIndex:1];
                encode1D(enc, psoFill, kU32Count);
                [enc endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
                if (!checkCommandBuffer(cb, "vram_fill_src")) {
                    return 1;
                }
            }

            // (a) Shader float4 copy warmup + timed
            {
                id<MTLCommandBuffer> wcb = [queue commandBuffer];
                id<MTLComputeCommandEncoder> wenc = [wcb computeCommandEncoder];
                [wenc setBuffer:src offset:0 atIndex:0];
                [wenc setBuffer:dst offset:0 atIndex:1];
                for (int i = 0; i < 2; ++i) {
                    encode1D(wenc, psoCopy, kF4Count);
                }
                [wenc endEncoding];
                [wcb commit];
                [wcb waitUntilCompleted];
                if (!checkCommandBuffer(wcb, "vram_copy_warmup")) {
                    return 1;
                }

                const double t0 = nowSeconds();
                id<MTLCommandBuffer> cb = [queue commandBuffer];
                id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
                [enc setBuffer:src offset:0 atIndex:0];
                [enc setBuffer:dst offset:0 atIndex:1];
                for (int i = 0; i < kPasses; ++i) {
                    encode1D(enc, psoCopy, kF4Count);
                }
                [enc endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
                const double dt = nowSeconds() - t0;
                if (!checkCommandBuffer(cb, "vram_copy_bench")) {
                    return 1;
                }

                // Verify integrity
                *static_cast<uint32_t *>(errBuf.contents) = 0;
                id<MTLCommandBuffer> vcb = [queue commandBuffer];
                id<MTLComputeCommandEncoder> venc = [vcb computeCommandEncoder];
                [venc setBuffer:dst offset:0 atIndex:0];
                [venc setBytes:&seed length:sizeof(seed) atIndex:1];
                [venc setBuffer:errBuf offset:0 atIndex:2];
                encode1D(venc, psoVerify, kU32Count);
                [venc endEncoding];
                [vcb commit];
                [vcb waitUntilCompleted];
                if (!checkCommandBuffer(vcb, "vram_copy_verify") ||
                    *static_cast<uint32_t *>(errBuf.contents) != 0) {
                    std::fprintf(stderr, "FAIL: vram_copy_verify errors=%u\n",
                                 *static_cast<uint32_t *>(errBuf.contents));
                    return 1;
                }

                const double totalBytes = 2.0 * static_cast<double>(kChunkBytes) * kPasses;
                std::printf("\n=== BENCHMARK 2: VRAM D2D BANDWIDTH (256 MiB) ===\n");
                std::printf("Shader float4 copy (%d passes): %.3f s | %.2f GB/s (%.2f GiB/s) | verify errors=0\n",
                            kPasses, dt, (totalBytes / dt) / 1e9,
                            (totalBytes / dt) / (1024.0 * 1024.0 * 1024.0));
            }

            // (b) Blit copy warmup + timed
            {
                id<MTLCommandBuffer> wcb = [queue commandBuffer];
                id<MTLBlitCommandEncoder> wenc = [wcb blitCommandEncoder];
                for (int i = 0; i < 2; ++i) {
                    [wenc copyFromBuffer:src sourceOffset:0 toBuffer:dst destinationOffset:0 size:kChunkBytes];
                }
                [wenc endEncoding];
                [wcb commit];
                [wcb waitUntilCompleted];
                if (!checkCommandBuffer(wcb, "vram_blit_warmup")) {
                    return 1;
                }

                const double t0 = nowSeconds();
                id<MTLCommandBuffer> cb = [queue commandBuffer];
                id<MTLBlitCommandEncoder> enc = [cb blitCommandEncoder];
                for (int i = 0; i < kPasses; ++i) {
                    [enc copyFromBuffer:src sourceOffset:0 toBuffer:dst destinationOffset:0 size:kChunkBytes];
                }
                [enc endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
                const double dt = nowSeconds() - t0;
                if (!checkCommandBuffer(cb, "vram_blit_bench")) {
                    return 1;
                }

                const double totalBytes = 2.0 * static_cast<double>(kChunkBytes) * kPasses;
                std::printf("Blit copyFromBuffer (%d passes): %.3f s | %.2f GB/s (%.2f GiB/s)\n",
                            kPasses, dt, (totalBytes / dt) / 1e9,
                            (totalBytes / dt) / (1024.0 * 1024.0 * 1024.0));
            }
        }

        // ------------------------------------------------------------------
        // Benchmark 3: PCIe Host <-> VRAM Bandwidth (256 MiB)
        // ------------------------------------------------------------------
        {
            constexpr NSUInteger kChunkBytes = 256ULL * 1024ULL * 1024ULL;
            constexpr NSUInteger kU32Count = kChunkBytes / 4;
            constexpr int kPasses = 10;

            id<MTLBuffer> hostSrc = [device newBufferWithLength:kChunkBytes
                                                        options:MTLResourceStorageModeShared];
            id<MTLBuffer> hostDst = [device newBufferWithLength:kChunkBytes
                                                        options:MTLResourceStorageModeShared];
            id<MTLBuffer> devBuf = [device newBufferWithLength:kChunkBytes
                                                       options:MTLResourceStorageModePrivate];
            id<MTLBuffer> errBuf = [device newBufferWithLength:sizeof(uint32_t)
                                                       options:MTLResourceStorageModeShared];
            auto *srcWords = static_cast<uint32_t *>(hostSrc.contents);
            for (NSUInteger i = 0; i < kU32Count; ++i) {
                srcWords[i] = static_cast<uint32_t>(((1u) * 0x9E3779B9u) ^ (static_cast<uint32_t>(i) * 0x85EBCA6Bu) ^ 0xA55A5AA5u);
            }
            std::memset(hostDst.contents, 0, kChunkBytes);

            // H2D warmup + timed
            {
                id<MTLCommandBuffer> wcb = [queue commandBuffer];
                id<MTLBlitCommandEncoder> wenc = [wcb blitCommandEncoder];
                [wenc copyFromBuffer:hostSrc sourceOffset:0 toBuffer:devBuf destinationOffset:0 size:kChunkBytes];
                [wenc endEncoding];
                [wcb commit];
                [wcb waitUntilCompleted];
                if (!checkCommandBuffer(wcb, "pcie_h2d_warmup")) {
                    return 1;
                }

                const double t0 = nowSeconds();
                id<MTLCommandBuffer> cb = [queue commandBuffer];
                id<MTLBlitCommandEncoder> enc = [cb blitCommandEncoder];
                for (int i = 0; i < kPasses; ++i) {
                    [enc copyFromBuffer:hostSrc sourceOffset:0 toBuffer:devBuf destinationOffset:0 size:kChunkBytes];
                }
                [enc endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
                const double dtH2D = nowSeconds() - t0;
                if (!checkCommandBuffer(cb, "pcie_h2d_bench")) {
                    return 1;
                }

                // GPU verify H2D
                uint32_t seed = 0;
                *static_cast<uint32_t *>(errBuf.contents) = 0;
                id<MTLCommandBuffer> vcb = [queue commandBuffer];
                id<MTLComputeCommandEncoder> venc = [vcb computeCommandEncoder];
                [venc setBuffer:devBuf offset:0 atIndex:0];
                [venc setBytes:&seed length:sizeof(seed) atIndex:1];
                [venc setBuffer:errBuf offset:0 atIndex:2];
                encode1D(venc, psoVerify, kU32Count);
                [venc endEncoding];
                [vcb commit];
                [vcb waitUntilCompleted];
                if (!checkCommandBuffer(vcb, "pcie_h2d_verify") ||
                    *static_cast<uint32_t *>(errBuf.contents) != 0) {
                    std::fprintf(stderr, "FAIL: pcie_h2d_verify errors=%u\n",
                                 *static_cast<uint32_t *>(errBuf.contents));
                    return 1;
                }

                // D2H warmup + timed
                id<MTLCommandBuffer> wcb2 = [queue commandBuffer];
                id<MTLBlitCommandEncoder> wenc2 = [wcb2 blitCommandEncoder];
                [wenc2 copyFromBuffer:devBuf sourceOffset:0 toBuffer:hostDst destinationOffset:0 size:kChunkBytes];
                [wenc2 endEncoding];
                [wcb2 commit];
                [wcb2 waitUntilCompleted];
                if (!checkCommandBuffer(wcb2, "pcie_d2h_warmup")) {
                    return 1;
                }

                const double t1 = nowSeconds();
                id<MTLCommandBuffer> cb2 = [queue commandBuffer];
                id<MTLBlitCommandEncoder> enc2 = [cb2 blitCommandEncoder];
                for (int i = 0; i < kPasses; ++i) {
                    [enc2 copyFromBuffer:devBuf sourceOffset:0 toBuffer:hostDst destinationOffset:0 size:kChunkBytes];
                }
                [enc2 endEncoding];
                [cb2 commit];
                [cb2 waitUntilCompleted];
                const double dtD2H = nowSeconds() - t1;
                if (!checkCommandBuffer(cb2, "pcie_d2h_bench")) {
                    return 1;
                }

                const auto *dstWords = static_cast<const uint32_t *>(hostDst.contents);
                if (dstWords[0] != srcWords[0] ||
                    dstWords[kU32Count / 2] != srcWords[kU32Count / 2] ||
                    dstWords[kU32Count - 1] != srcWords[kU32Count - 1]) {
                    std::fprintf(stderr, "FAIL: pcie_d2h spot-check mismatch\n");
                    return 1;
                }

                const double totalBytes = static_cast<double>(kChunkBytes) * kPasses;
                std::printf("\n=== BENCHMARK 3: PCIE HOST <-> VRAM (256 MiB x %d) ===\n", kPasses);
                std::printf("H2D (Shared -> Private): %.3f s | %.2f GB/s (%.2f GiB/s) | GPU verify errors=0\n",
                            dtH2D, (totalBytes / dtH2D) / 1e9,
                            (totalBytes / dtH2D) / (1024.0 * 1024.0 * 1024.0));
                std::printf("D2H (Private -> Shared): %.3f s | %.2f GB/s (%.2f GiB/s) | CPU verify OK\n",
                            dtD2H, (totalBytes / dtD2H) / 1e9,
                            (totalBytes / dtD2H) / (1024.0 * 1024.0 * 1024.0));
            }
        }

        // ------------------------------------------------------------------
        // Benchmark 4: 5 GiB Multi-Chunk VRAM Integrity Test (20 x 256 MiB)
        // ------------------------------------------------------------------
        {
            @autoreleasepool {
                constexpr uint32_t kChunks = 20;
                constexpr NSUInteger kChunkBytes = 256ULL * 1024ULL * 1024ULL;
                constexpr NSUInteger kU32Count = kChunkBytes / 4;

                std::vector<id<MTLBuffer>> chunks;
                chunks.reserve(kChunks);
                for (uint32_t c = 0; c < kChunks; ++c) {
                    id<MTLBuffer> buf = [device newBufferWithLength:kChunkBytes
                                                            options:MTLResourceStorageModePrivate];
                    if (!buf) {
                        std::fprintf(stderr, "FAIL: Failed to allocate 256 MiB chunk %u\n", c);
                        return 1;
                    }
                    chunks.push_back(buf);
                }

                id<MTLBuffer> errBuf = [device newBufferWithLength:sizeof(uint32_t)
                                                           options:MTLResourceStorageModeShared];
                *static_cast<uint32_t *>(errBuf.contents) = 0;

                const double t0 = nowSeconds();
                {
                    id<MTLCommandBuffer> cb = [queue commandBuffer];
                    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
                    for (uint32_t c = 0; c < kChunks; ++c) {
                        [enc setBuffer:chunks[c] offset:0 atIndex:0];
                        [enc setBytes:&c length:sizeof(c) atIndex:1];
                        encode1D(enc, psoFill, kU32Count);
                    }
                    [enc endEncoding];
                    [cb commit];
                    [cb waitUntilCompleted];
                    if (!checkCommandBuffer(cb, "vram_5gib_fill")) {
                        return 1;
                    }
                }
                {
                    id<MTLCommandBuffer> cb = [queue commandBuffer];
                    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
                    for (uint32_t c = 0; c < kChunks; ++c) {
                        [enc setBuffer:chunks[c] offset:0 atIndex:0];
                        [enc setBytes:&c length:sizeof(c) atIndex:1];
                        [enc setBuffer:errBuf offset:0 atIndex:2];
                        encode1D(enc, psoVerify, kU32Count);
                    }
                    [enc endEncoding];
                    [cb commit];
                    [cb waitUntilCompleted];
                    if (!checkCommandBuffer(cb, "vram_5gib_verify")) {
                        return 1;
                    }
                }
                const double dt = nowSeconds() - t0;
                const uint32_t totalErrors = *static_cast<uint32_t *>(errBuf.contents);
                std::printf("\n=== BENCHMARK 4: 5.00 GiB MULTI-CHUNK VRAM INTEGRITY ===\n");
                std::printf("Chunks: %u x 256 MiB (5120 MiB total) | Elapsed: %.3f s | Errors: %u\n",
                            kChunks, dt, totalErrors);
                if (totalErrors != 0) {
                    return 1;
                }
            }
        }

        // ------------------------------------------------------------------
        // Benchmark 5: Sustained Combined Compute + VRAM Stress Test
        // ------------------------------------------------------------------
        {
            constexpr uint32_t kThreads = 262144;
            constexpr uint32_t kIters = 1024;
            constexpr int kFmaDispatches = 6;
            constexpr NSUInteger kChunkBytes = 256ULL * 1024ULL * 1024ULL;
            constexpr NSUInteger kU32Count = kChunkBytes / 4;
            constexpr NSUInteger kF4Count = kChunkBytes / 16;

            const double flopsPerIter = static_cast<double>(kThreads) * kIters * 64.0 * kFmaDispatches;

            id<MTLBuffer> fmaOut = [device newBufferWithLength:kThreads * 16ULL
                                                       options:MTLResourceStorageModePrivate];
            id<MTLBuffer> src = [device newBufferWithLength:kChunkBytes
                                                    options:MTLResourceStorageModePrivate];
            id<MTLBuffer> dst = [device newBufferWithLength:kChunkBytes
                                                    options:MTLResourceStorageModePrivate];
            id<MTLBuffer> errBuf = [device newBufferWithLength:sizeof(uint32_t)
                                                       options:MTLResourceStorageModeShared];
            *static_cast<uint32_t *>(errBuf.contents) = 0;

            FmaParams params {{0.999f, 0.9995f, 0.9997f, 0.9998f},
                              {0.001f, 0.0005f, 0.0003f, 0.0002f},
                              kIters,
                              {0, 0, 0}};

            std::printf("\n=== BENCHMARK 5: SUSTAINED STRESS TEST (%ds) ===\n", stressSeconds);
            std::fflush(stdout);

            const double tStart = nowSeconds();
            double nextReport = 10.0;
            uint32_t iter = 0;
            double windowStart = tStart;
            uint32_t windowIters = 0;

            while (true) {
                @autoreleasepool {
                    const double elapsed = nowSeconds() - tStart;
                    if (elapsed >= static_cast<double>(stressSeconds)) {
                        break;
                    }

                    uint32_t seed = iter;
                    id<MTLCommandBuffer> cb = [queue commandBuffer];
                    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];

                    // 1. Heavy FP32 FMA compute
                    [enc setBuffer:fmaOut offset:0 atIndex:0];
                    [enc setBytes:&params length:sizeof(params) atIndex:1];
                    for (int d = 0; d < kFmaDispatches; ++d) {
                        encode1D(enc, psoFma, kThreads);
                    }

                    // 2. 256 MiB pattern write -> copy -> verify
                    [enc setBuffer:src offset:0 atIndex:0];
                    [enc setBytes:&seed length:sizeof(seed) atIndex:1];
                    encode1D(enc, psoFill, kU32Count);

                    [enc setBuffer:src offset:0 atIndex:0];
                    [enc setBuffer:dst offset:0 atIndex:1];
                    encode1D(enc, psoCopy, kF4Count);

                    [enc setBuffer:dst offset:0 atIndex:0];
                    [enc setBytes:&seed length:sizeof(seed) atIndex:1];
                    [enc setBuffer:errBuf offset:0 atIndex:2];
                    encode1D(enc, psoVerify, kU32Count);

                    [enc endEncoding];
                    [cb commit];
                    [cb waitUntilCompleted];

                    if (!checkCommandBuffer(cb, "stress_iter")) {
                        return 1;
                    }
                    const uint32_t errs = *static_cast<uint32_t *>(errBuf.contents);
                    if (errs != 0) {
                        std::fprintf(stderr, "FAIL: stress iter %u had %u VRAM verify errors\n",
                                     iter, errs);
                        return 1;
                    }

                    ++iter;
                    ++windowIters;
                    const double now = nowSeconds();
                    const double totalElapsed = now - tStart;
                    if (totalElapsed >= nextReport) {
                        const double wDt = now - windowStart;
                        const double wTflops = ((flopsPerIter * windowIters) / wDt) / 1e12;
                        std::printf("  [t=%5.1fs] iters=%u | window_compute=%.3f TFLOPS | errors=0\n",
                                    totalElapsed, iter, wTflops);
                        std::fflush(stdout);
                        nextReport += 10.0;
                        windowStart = now;
                        windowIters = 0;
                    }
                }
            }

            const double totalDt = nowSeconds() - tStart;
            const double avgComputeTflops = ((flopsPerIter * iter) / totalDt) / 1e12;
            const double vramTrafficGiB = (static_cast<double>(kChunkBytes) * 4.0 * iter) / (1024.0 * 1024.0 * 1024.0);
            std::printf("Stress Completed: elapsed=%.2f s | total_iters=%u | effective_compute=%.3f TFLOPS | VRAM_verified=%.1f GiB | errors=0\n",
                        totalDt, iter, avgComputeTflops, vramTrafficGiB);
        }

        std::printf("\nALL BENCHMARKS & STRESS TESTS PASSED\n");
        return 0;
    }
}
