#import "AOLSFG.h"
#import <Foundation/Foundation.h>
#import <Vision/Vision.h>
#import <CoreVideo/CoreVideo.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef void *(*lsfg_create_fn)(const void *device, int32_t width, int32_t height, uint32_t pixelFormat,
                                int32_t multiplier, float flowScale, int32_t performance,
                                char *errorBuffer, int32_t errorLength);
typedef const void *(*lsfg_input_fn)(void *ctx);
typedef int32_t (*lsfg_encode_fn)(void *ctx, const void *commandBuffer);
typedef const void *(*lsfg_output_fn)(void *ctx, int32_t index);
typedef void (*lsfg_destroy_fn)(void *ctx);

static int g_lsfg_mode = 0;
static char g_dll_path[1024];
static char g_detected_dll[1024];

static void *g_dl_handle;
static int g_dl_tried;
static lsfg_create_fn  p_create;
static lsfg_input_fn   p_input;
static lsfg_encode_fn  p_encode;
static lsfg_output_fn  p_output;
static lsfg_destroy_fn p_destroy;

static os_unfair_lock g_ctx_lock = OS_UNFAIR_LOCK_INIT;
static dispatch_queue_t g_init_queue;
static void *g_ctx;
static NSUInteger g_ctx_w, g_ctx_h;
static MTLPixelFormat g_ctx_fmt;
static int g_ctx_mode;
static int g_ctx_building;
static int g_ctx_failed;

// ---- Mode 3: Apple Vision 2x (VNGenerateOpticalFlowRequest + Metal compute warp) ----
static os_unfair_lock g_vis_lock = OS_UNFAIR_LOCK_INIT;
static dispatch_queue_t g_vis_queue;
static _Atomic int g_vis_busy = 0;
static int g_vis_init_failed = 0;
static id<MTLComputePipelineState> g_vis_downscale_pso;
static id<MTLComputePipelineState> g_vis_warp_pso;
static CVMetalTextureCacheRef g_vis_cache;
static NSUInteger g_vis_w, g_vis_h, g_vis_sw, g_vis_sh;
static MTLPixelFormat g_vis_fmt;
static id<MTLTexture> g_vis_prev_full;
static id<MTLTexture> g_vis_out_full;
static int g_vis_have_prev;
static CVPixelBufferRef g_vis_pb[3];
static CVMetalTextureRef g_vis_small_cv[3];
static id<MTLTexture> g_vis_small_tex[3];
static int g_vis_slot;
static int g_vis_last_completed_slot = -1;
static CVMetalTextureRef g_vis_flow_ring[3];
static int g_vis_flow_ring_idx;
static id<MTLTexture> g_vis_flow_tex;
static uint64_t g_vis_gen_id;

void ao_lsfg_set_mode(int mode) {
    if (mode < 0 || mode > 3) mode = 0;
    g_lsfg_mode = mode;
}

int ao_lsfg_mode(void) {
    const char *env = getenv("AO_LSFG");
    if (env && env[0]) {
        int v = atoi(env);
        return (v >= 0 && v <= 3) ? v : 0;
    }
    return g_lsfg_mode;
}

void ao_lsfg_set_dll_path(const char *path) {
    if (path && path[0]) {
        strlcpy(g_dll_path, path, sizeof(g_dll_path));
        setenv("LSFG_DLL", g_dll_path, 1);
    } else {
        g_dll_path[0] = '\0';
    }
}

const char *ao_lsfg_find_dll(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    if (g_dll_path[0] && [fm fileExistsAtPath:@(g_dll_path)]) return g_dll_path;
    const char *env = getenv("LSFG_DLL");
    if (env && env[0] && [fm fileExistsAtPath:@(env)]) {
        strlcpy(g_detected_dll, env, sizeof(g_detected_dll));
        return g_detected_dll;
    }
    NSString *home = NSHomeDirectory();
    NSArray<NSString *> *candidates = @[
        [home stringByAppendingPathComponent:@"Library/Application Support/ArkhamOrigins/LosslessScaling/Lossless.dll"],
        [home stringByAppendingPathComponent:@"Applications/Steam_SK.app/Contents/SharedSupport/prefix/drive_c/Program Files (x86)/Steam/steamapps/common/Lossless Scaling/Lossless.dll"],
        [home stringByAppendingPathComponent:@"Library/Application Support/Lightscale/Lossless.dll"],
        [home stringByAppendingPathComponent:@"Library/Application Support/ArkhamOrigins/Lossless.dll"],
    ];
    for (NSString *p in candidates) {
        if ([fm fileExistsAtPath:p]) {
            strlcpy(g_detected_dll, p.fileSystemRepresentation, sizeof(g_detected_dll));
            return g_detected_dll;
        }
    }
    // Scan CrossOver bottles if present
    NSString *bottlesDir = [home stringByAppendingPathComponent:@"Library/Application Support/CrossOver/Bottles"];
    for (NSString *bottle in [fm contentsOfDirectoryAtPath:bottlesDir error:nil]) {
        NSString *p = [[bottlesDir stringByAppendingPathComponent:bottle]
            stringByAppendingPathComponent:@"drive_c/Program Files (x86)/Steam/steamapps/common/Lossless Scaling/Lossless.dll"];
        if ([fm fileExistsAtPath:p]) {
            strlcpy(g_detected_dll, p.fileSystemRepresentation, sizeof(g_detected_dll));
            return g_detected_dll;
        }
    }
    return NULL;
}

static BOOL load_bridge(void) {
    if (p_create) return YES;
    if (g_dl_tried) return NO;
    g_dl_tried = 1;

    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    const char *env = getenv("LSFG_BRIDGE_DYLIB");
    if (env && env[0]) [paths addObject:@(env)];

    char exeBuf[1024];
    uint32_t exeSz = sizeof(exeBuf);
    if (_NSGetExecutablePath(exeBuf, &exeSz) == 0) {
        NSString *exeDir = [@(exeBuf) stringByDeletingLastPathComponent];
        [paths addObject:[[exeDir stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"Frameworks/libLSFGBridge.dylib"]];
    }

    NSString *home = NSHomeDirectory();
    [paths addObject:[home stringByAppendingPathComponent:@"Library/Application Support/ArkhamOrigins/LosslessScaling/libLSFGBridge.dylib"]];
    [paths addObject:[home stringByAppendingPathComponent:@"Library/Application Support/Lightscale/lsfg-arm64/libLSFGBridge.dylib"]];
    [paths addObject:[home stringByAppendingPathComponent:@"Library/Application Support/ArkhamOrigins/libLSFGBridge.dylib"]];
    [paths addObject:[home stringByAppendingPathComponent:@"Library/Caches/arkham-origins/lsfg/libLSFGBridge.dylib"]];

    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *path in paths) {
        if (![fm fileExistsAtPath:path]) continue;
        void *h = dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
        if (!h) {
            fprintf(stderr, "[lsfg] dlopen(%s) failed: %s\n", path.UTF8String, dlerror() ?: "unknown");
            continue;
        }
        p_create  = (lsfg_create_fn)dlsym(h, "lsfg_bridge_create");
        p_input   = (lsfg_input_fn)dlsym(h, "lsfg_bridge_input");
        p_encode  = (lsfg_encode_fn)dlsym(h, "lsfg_bridge_encode");
        p_output  = (lsfg_output_fn)dlsym(h, "lsfg_bridge_output");
        p_destroy = (lsfg_destroy_fn)dlsym(h, "lsfg_bridge_destroy");
        if (p_create && p_input && p_encode && p_output && p_destroy) {
            g_dl_handle = h;
            fprintf(stderr, "[lsfg] loaded LSFGBridge from %s\n", path.UTF8String);
            return YES;
        }
        dlclose(h);
        p_create = NULL; p_input = NULL; p_encode = NULL; p_output = NULL; p_destroy = NULL;
    }
    fprintf(stderr, "[lsfg] libLSFGBridge.dylib not found; LSFG 3.1 frame generation unavailable\n");
    return NO;
}

int ao_lsfg_is_bridge_available(void) {
    if (p_create) return 1;
    NSFileManager *fm = NSFileManager.defaultManager;
    const char *env = getenv("LSFG_BRIDGE_DYLIB");
    if (env && env[0] && [fm fileExistsAtPath:@(env)]) return 1;
    NSString *home = NSHomeDirectory();
    NSArray<NSString *> *paths = @[
        [home stringByAppendingPathComponent:@"Library/Application Support/ArkhamOrigins/LosslessScaling/libLSFGBridge.dylib"],
        [home stringByAppendingPathComponent:@"Library/Application Support/Lightscale/lsfg-arm64/libLSFGBridge.dylib"],
        [home stringByAppendingPathComponent:@"Library/Application Support/ArkhamOrigins/libLSFGBridge.dylib"],
        [home stringByAppendingPathComponent:@"Library/Caches/arkham-origins/lsfg/libLSFGBridge.dylib"],
    ];
    for (NSString *p in paths) {
        if ([fm fileExistsAtPath:p]) return 1;
    }
    return 0;
}

static void vision_release_resources_locked(void) {
    g_vis_gen_id++;
    g_vis_prev_full = nil;
    g_vis_out_full = nil;
    g_vis_flow_tex = nil;
    g_vis_have_prev = 0;
    g_vis_slot = 0;
    g_vis_last_completed_slot = -1;
    g_vis_w = g_vis_h = g_vis_sw = g_vis_sh = 0;
    g_vis_fmt = MTLPixelFormatInvalid;
    for (int i = 0; i < 3; i++) {
        g_vis_small_tex[i] = nil;
        if (g_vis_small_cv[i]) { CFRelease(g_vis_small_cv[i]); g_vis_small_cv[i] = NULL; }
        if (g_vis_pb[i]) { CVPixelBufferRelease(g_vis_pb[i]); g_vis_pb[i] = NULL; }
        if (g_vis_flow_ring[i]) { CFRelease(g_vis_flow_ring[i]); g_vis_flow_ring[i] = NULL; }
    }
    if (g_vis_cache) CVMetalTextureCacheFlush(g_vis_cache, 0);
}

static BOOL vision_ensure_pipelines(id<MTLDevice> dev) {
    if (g_vis_init_failed) return NO;
    if (g_vis_downscale_pso && g_vis_warp_pso) return YES;

    NSString *src =
        @"#include <metal_stdlib>\n"
        "using namespace metal;\n"
        "kernel void vis_downscale(texture2d<float, access::sample> src [[texture(0)]],\n"
        "                          texture2d<float, access::write> dst [[texture(1)]],\n"
        "                          uint2 gid [[thread_position_in_grid]]) {\n"
        "  if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;\n"
        "  constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);\n"
        "  float2 uv = (float2(gid) + 0.5) / float2(dst.get_width(), dst.get_height());\n"
        "  dst.write(src.sample(s, uv), gid);\n"
        "}\n"
        "kernel void vis_warp(texture2d<float, access::sample> prevTex [[texture(0)]],\n"
        "                     texture2d<float, access::sample> currTex [[texture(1)]],\n"
        "                     texture2d<float, access::sample> flowTex [[texture(2)]],\n"
        "                     texture2d<float, access::write>  outTex  [[texture(3)]],\n"
        "                     uint2 gid [[thread_position_in_grid]]) {\n"
        "  uint ow = outTex.get_width(), oh = outTex.get_height();\n"
        "  if (gid.x >= ow || gid.y >= oh) return;\n"
        "  constexpr sampler sL(coord::normalized, address::clamp_to_edge, filter::linear);\n"
        "  float2 uv = (float2(gid) + 0.5) / float2(ow, oh);\n"
        "  float4 cPrev = prevTex.sample(sL, uv);\n"
        "  float4 cCurr = currTex.sample(sL, uv);\n"
        "  // Static HUD / menu / stationary camera guard: keep sharp current pixel\n"
        "  float staticDiff = length(cCurr.rgb - cPrev.rgb);\n"
        "  if (staticDiff < 0.016) { outTex.write(cCurr, gid); return; }\n"
        "  // 5-tap smoothed optical flow (in flow-buffer pixels) -> normalized UV delta\n"
        "  float2 fSz = float2(flowTex.get_width(), flowTex.get_height());\n"
        "  float2 fPx = 1.0 / fSz;\n"
        "  float2 fC = flowTex.sample(sL, uv).rg;\n"
        "  float2 fAvg = fC * 0.40\n"
        "              + flowTex.sample(sL, uv + float2( fPx.x, 0.0)).rg * 0.15\n"
        "              + flowTex.sample(sL, uv + float2(-fPx.x, 0.0)).rg * 0.15\n"
        "              + flowTex.sample(sL, uv + float2(0.0,  fPx.y)).rg * 0.15\n"
        "              + flowTex.sample(sL, uv + float2(0.0, -fPx.y)).rg * 0.15;\n"
        "  float mvLen = length(fAvg);\n"
        "  if (!isfinite(mvLen) || mvLen < 0.35) { outTex.write(cCurr, gid); return; }\n"
        "  // Clamp extreme flow vectors (fast whip-pans / scene cuts)\n"
        "  float maxMv = fSz.x * 0.12;\n"
        "  if (mvLen > maxMv) { outTex.write(cCurr, gid); return; }\n"
        "  float2 vUV = fAvg / fSz;\n"
        "  float2 uv0 = uv - 0.5 * vUV;\n"
        "  float2 uv1 = uv + 0.5 * vUV;\n"
        "  // Edge-safe clamping: avoid black corners or border smearing on disoccluded edges\n"
        "  bool oob0 = (uv0.x < 0.0 || uv0.x > 1.0 || uv0.y < 0.0 || uv0.y > 1.0);\n"
        "  bool oob1 = (uv1.x < 0.0 || uv1.x > 1.0 || uv1.y < 0.0 || uv1.y > 1.0);\n"
        "  if (oob0 && oob1) { outTex.write(cCurr, gid); return; }\n"
        "  if (oob0) { outTex.write(currTex.sample(sL, clamp(uv1, 0.0, 1.0)), gid); return; }\n"
        "  if (oob1) { outTex.write(prevTex.sample(sL, clamp(uv0, 0.0, 1.0)), gid); return; }\n"
        "  float4 w0 = prevTex.sample(sL, uv0);\n"
        "  float4 w1 = currTex.sample(sL, uv1);\n"
        "  // Photometric consistency / disocclusion guard\n"
        "  float warpErr = length(w0.rgb - w1.rgb);\n"
        "  float conf = 1.0 - smoothstep(0.12, 0.38, warpErr);\n"
        "  // Fade smoothly near HUD/static threshold\n"
        "  conf *= smoothstep(0.016, 0.045, staticDiff);\n"
        "  float4 interp = mix(w0, w1, 0.5);\n"
        "  outTex.write(mix(cCurr, interp, conf), gid);\n"
        "}\n";

    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
    if (!lib) {
        fprintf(stderr, "[vision-fg] shader compile failed: %s\n", err.localizedDescription.UTF8String);
        g_vis_init_failed = 1;
        return NO;
    }
    g_vis_downscale_pso = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"vis_downscale"] error:&err];
    if (!g_vis_downscale_pso) {
        fprintf(stderr, "[vision-fg] downscale PSO failed: %s\n", err.localizedDescription.UTF8String);
        g_vis_init_failed = 1;
        return NO;
    }
    g_vis_warp_pso = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"vis_warp"] error:&err];
    if (!g_vis_warp_pso) {
        fprintf(stderr, "[vision-fg] warp PSO failed: %s\n", err.localizedDescription.UTF8String);
        g_vis_downscale_pso = nil;
        g_vis_init_failed = 1;
        return NO;
    }
    if (!g_vis_cache) {
        CVReturn cr = CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, dev, NULL, &g_vis_cache);
        if (cr != kCVReturnSuccess || !g_vis_cache) {
            fprintf(stderr, "[vision-fg] CVMetalTextureCacheCreate failed (%d)\n", cr);
            g_vis_init_failed = 1;
            return NO;
        }
    }
    if (!g_vis_queue) {
        g_vis_queue = dispatch_queue_create("ao.vision.optflow", DISPATCH_QUEUE_SERIAL);
    }
    return YES;
}

static BOOL vision_ensure_buffers_locked(id<MTLDevice> dev, NSUInteger w, NSUInteger h, MTLPixelFormat fmt) {
    if (g_vis_w == w && g_vis_h == h && g_vis_fmt == fmt && g_vis_prev_full && g_vis_out_full && g_vis_small_tex[0]) {
        return YES;
    }
    vision_release_resources_locked();

    NSUInteger sw = w > 640 ? 640 : w;
    NSUInteger sh = (NSUInteger)((double)h * ((double)sw / (double)w));
    sw = (sw + 1) & ~(NSUInteger)1;
    sh = (sh + 1) & ~(NSUInteger)1;
    if (sw < 64) sw = 64;
    if (sh < 64) sh = 64;

    MTLTextureDescriptor *fd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    fd.storageMode = MTLStorageModePrivate;
    fd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    g_vis_prev_full = [dev newTextureWithDescriptor:fd];
    g_vis_out_full  = [dev newTextureWithDescriptor:fd];
    if (!g_vis_prev_full || !g_vis_out_full) {
        vision_release_resources_locked();
        return NO;
    }

    NSDictionary *pbAttrs = @{
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };
    for (int i = 0; i < 3; i++) {
        CVReturn cr = CVPixelBufferCreate(kCFAllocatorDefault, sw, sh, kCVPixelFormatType_32BGRA,
                                          (__bridge CFDictionaryRef)pbAttrs, &g_vis_pb[i]);
        if (cr != kCVReturnSuccess || !g_vis_pb[i]) {
            vision_release_resources_locked();
            return NO;
        }
        cr = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, g_vis_cache, g_vis_pb[i], NULL,
                                                       MTLPixelFormatBGRA8Unorm, sw, sh, 0, &g_vis_small_cv[i]);
        if (cr != kCVReturnSuccess || !g_vis_small_cv[i]) {
            vision_release_resources_locked();
            return NO;
        }
        g_vis_small_tex[i] = CVMetalTextureGetTexture(g_vis_small_cv[i]);
        if (!g_vis_small_tex[i]) {
            vision_release_resources_locked();
            return NO;
        }
    }

    g_vis_w = w; g_vis_h = h;
    g_vis_sw = sw; g_vis_sh = sh;
    g_vis_fmt = fmt;
    fprintf(stderr, "[vision-fg] Apple Vision 2x ready (%lux%lu, flow %lux%lu)\n",
            (unsigned long)w, (unsigned long)h, (unsigned long)sw, (unsigned long)sh);
    return YES;
}

static id<MTLTexture> vision_encode(id<MTLDevice> dev, id<MTLCommandBuffer> cmd, id<MTLTexture> currTex) {
    NSUInteger w = currTex.width, h = currTex.height;
    MTLPixelFormat fmt = currTex.pixelFormat;
    if (w < 64 || h < 64) return nil;
    if (!vision_ensure_pipelines(dev)) return nil;

    os_unfair_lock_lock(&g_vis_lock);
    if (!vision_ensure_buffers_locked(dev, w, h, fmt)) {
        os_unfair_lock_unlock(&g_vis_lock);
        return nil;
    }

    int writeSlot = g_vis_slot;
    g_vis_slot = (g_vis_slot + 1) % 3;
    id<MTLTexture> smallDst = g_vis_small_tex[writeSlot];
    id<MTLTexture> prevFull = g_vis_prev_full;
    id<MTLTexture> outFull  = g_vis_out_full;
    id<MTLTexture> flowTex  = g_vis_flow_tex;
    int havePrev = g_vis_have_prev;
    uint64_t genId = g_vis_gen_id;
    NSUInteger sw = g_vis_sw, sh = g_vis_sh;
    os_unfair_lock_unlock(&g_vis_lock);

    // 1. Downscale current frame into Metal-backed CVPixelBuffer for Vision
    {
        id<MTLComputeCommandEncoder> ce = [cmd computeCommandEncoder];
        [ce setComputePipelineState:g_vis_downscale_pso];
        [ce setTexture:currTex atIndex:0];
        [ce setTexture:smallDst atIndex:1];
        MTLSize tg = MTLSizeMake(16, 16, 1);
        MTLSize grid = MTLSizeMake((sw + 15) / 16, (sh + 15) / 16, 1);
        [ce dispatchThreadgroups:grid threadsPerThreadgroup:tg];
        [ce endEncoding];
    }

    // 2. If we have both a previous full-res frame and an optical flow field, synthesize t = 0.5
    id<MTLTexture> result = nil;
    if (havePrev && flowTex) {
        id<MTLComputeCommandEncoder> ce = [cmd computeCommandEncoder];
        [ce setComputePipelineState:g_vis_warp_pso];
        [ce setTexture:prevFull atIndex:0];
        [ce setTexture:currTex atIndex:1];
        [ce setTexture:flowTex atIndex:2];
        [ce setTexture:outFull atIndex:3];
        MTLSize tg = MTLSizeMake(16, 16, 1);
        MTLSize grid = MTLSizeMake((w + 15) / 16, (h + 15) / 16, 1);
        [ce dispatchThreadgroups:grid threadsPerThreadgroup:tg];
        [ce endEncoding];
        result = outFull;
    }

    // 3. Copy currTex -> prevFull for the next frame
    {
        id<MTLBlitCommandEncoder> bc = [cmd blitCommandEncoder];
        [bc copyFromTexture:currTex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                 sourceSize:MTLSizeMake(w, h, 1)
                  toTexture:prevFull destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [bc endEncoding];
    }

    os_unfair_lock_lock(&g_vis_lock);
    if (g_vis_gen_id == genId) g_vis_have_prev = 1;
    os_unfair_lock_unlock(&g_vis_lock);

    // 4. Once GPU finishes writing smallDst, run VNGenerateOpticalFlowRequest asynchronously
    [cmd addCompletedHandler:^(id<MTLCommandBuffer> b) {
        (void)b;
        os_unfair_lock_lock(&g_vis_lock);
        if (g_vis_gen_id != genId) {
            os_unfair_lock_unlock(&g_vis_lock);
            return;
        }
        int prevSlot = g_vis_last_completed_slot;
        g_vis_last_completed_slot = writeSlot;
        if (prevSlot < 0 || prevSlot == writeSlot) {
            os_unfair_lock_unlock(&g_vis_lock);
            return;
        }
        CVPixelBufferRef pbPrev = g_vis_pb[prevSlot];
        CVPixelBufferRef pbCurr = g_vis_pb[writeSlot];
        if (!pbPrev || !pbCurr) {
            os_unfair_lock_unlock(&g_vis_lock);
            return;
        }
        if (atomic_exchange(&g_vis_busy, 1) != 0) {
            os_unfair_lock_unlock(&g_vis_lock);
            return;
        }
        CVPixelBufferRetain(pbPrev);
        CVPixelBufferRetain(pbCurr);
        os_unfair_lock_unlock(&g_vis_lock);

        dispatch_async(g_vis_queue, ^{
            @autoreleasepool {
                VNGenerateOpticalFlowRequest *req = [[VNGenerateOpticalFlowRequest alloc] initWithTargetedCVPixelBuffer:pbCurr options:@{}];
                req.computationAccuracy = VNGenerateOpticalFlowRequestComputationAccuracyLow;
                req.outputPixelFormat = kCVPixelFormatType_TwoComponent32Float;
                VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCVPixelBuffer:pbPrev options:@{}];
                NSError *err = nil;
                if ([handler performRequests:@[req] error:&err]) {
                    VNPixelBufferObservation *obs = req.results.firstObject;
                    CVPixelBufferRef flowPB = obs ? obs.pixelBuffer : NULL;
                    if (flowPB) {
                        size_t fw = CVPixelBufferGetWidth(flowPB);
                        size_t fh = CVPixelBufferGetHeight(flowPB);
                        CVMetalTextureRef flowCV = NULL;
                        CVReturn cr = CVMetalTextureCacheCreateTextureFromImage(
                            kCFAllocatorDefault, g_vis_cache, flowPB, NULL,
                            MTLPixelFormatRG32Float, fw, fh, 0, &flowCV);
                        if (cr == kCVReturnSuccess && flowCV) {
                            id<MTLTexture> newFlowTex = CVMetalTextureGetTexture(flowCV);
                            os_unfair_lock_lock(&g_vis_lock);
                            if (g_vis_gen_id == genId && newFlowTex) {
                                int ridx = g_vis_flow_ring_idx;
                                g_vis_flow_ring_idx = (g_vis_flow_ring_idx + 1) % 3;
                                if (g_vis_flow_ring[ridx]) CFRelease(g_vis_flow_ring[ridx]);
                                g_vis_flow_ring[ridx] = flowCV;
                                g_vis_flow_tex = newFlowTex;
                            } else {
                                CFRelease(flowCV);
                            }
                            os_unfair_lock_unlock(&g_vis_lock);
                        }
                    }
                }
                CVPixelBufferRelease(pbPrev);
                CVPixelBufferRelease(pbCurr);
                atomic_store(&g_vis_busy, 0);
            }
        });
    }];

    return result;
}

void ao_lsfg_reset(void) {
    os_unfair_lock_lock(&g_ctx_lock);
    void *old = g_ctx;
    g_ctx = NULL;
    g_ctx_w = g_ctx_h = 0;
    g_ctx_fmt = MTLPixelFormatInvalid;
    g_ctx_mode = 0;
    g_ctx_failed = 0;
    os_unfair_lock_unlock(&g_ctx_lock);
    if (old && p_destroy) p_destroy(old);

    os_unfair_lock_lock(&g_vis_lock);
    vision_release_resources_locked();
    os_unfair_lock_unlock(&g_vis_lock);
}

id<MTLTexture> ao_lsfg_encode(id<MTLDevice> dev,
                               id<MTLCommandBuffer> cmd,
                               id<MTLTexture> currTex) {
    int mode = ao_lsfg_mode();
    if (mode <= 0 || !dev || !cmd || !currTex) return nil;
    if (mode == 3) {
        return vision_encode(dev, cmd, currTex);
    }

    NSUInteger w = currTex.width, h = currTex.height;
    MTLPixelFormat fmt = currTex.pixelFormat;
    if (w < 64 || h < 64) return nil;

    os_unfair_lock_lock(&g_ctx_lock);
    BOOL matches = (g_ctx != NULL && g_ctx_w == w && g_ctx_h == h && g_ctx_fmt == fmt && g_ctx_mode == mode);
    if (!matches) {
        BOOL canStart = (!g_ctx_building && !g_ctx_failed);
        void *stale = g_ctx;
        g_ctx = NULL;
        if (canStart) g_ctx_building = 1;
        os_unfair_lock_unlock(&g_ctx_lock);

        if (stale && p_destroy) p_destroy(stale);
        if (canStart) {
            if (!g_init_queue) g_init_queue = dispatch_queue_create("ao.lsfg.init", DISPATCH_QUEUE_SERIAL);
            dispatch_async(g_init_queue, ^{
                @autoreleasepool {
                    if (!load_bridge()) {
                        os_unfair_lock_lock(&g_ctx_lock);
                        g_ctx_building = 0;
                        g_ctx_failed = 1;
                        os_unfair_lock_unlock(&g_ctx_lock);
                        return;
                    }
                    const char *dll = ao_lsfg_find_dll();
                    if (dll && dll[0]) setenv("LSFG_DLL", dll, 1);

                    int perf = (mode == 1) ? 1 : 0;
                    float flowScale = perf ? 0.75f : 1.0f;
                    char errBuf[512] = {0};
                    void *newCtx = p_create((__bridge const void *)dev,
                                            (int32_t)w, (int32_t)h, (uint32_t)fmt,
                                            2, flowScale, perf,
                                            errBuf, (int32_t)sizeof(errBuf));
                    os_unfair_lock_lock(&g_ctx_lock);
                    g_ctx_building = 0;
                    if (newCtx) {
                        g_ctx = newCtx;
                        g_ctx_w = w; g_ctx_h = h; g_ctx_fmt = fmt; g_ctx_mode = mode;
                        fprintf(stderr, "[lsfg] LSFG 3.1 2x %s ready (%lux%lu, flowScale=%.2f, dll=%s)\n",
                                perf ? "Performance" : "Quality", (unsigned long)w, (unsigned long)h,
                                flowScale, dll ?: "auto");
                    } else {
                        g_ctx_failed = 1;
                        fprintf(stderr, "[lsfg] lsfg_bridge_create failed: %s\n", errBuf[0] ? errBuf : "unknown");
                    }
                    os_unfair_lock_unlock(&g_ctx_lock);
                }
            });
        }
        return nil;
    }

    void *ctx = g_ctx;
    id<MTLTexture> inTex = (__bridge id<MTLTexture>)p_input(ctx);
    if (!inTex || inTex.width != w || inTex.height != h) {
        os_unfair_lock_unlock(&g_ctx_lock);
        return nil;
    }
    id<MTLBlitCommandEncoder> bc = [cmd blitCommandEncoder];
    [bc copyFromTexture:currTex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
             sourceSize:MTLSizeMake(w, h, 1)
              toTexture:inTex destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    [bc endEncoding];

    int32_t ngen = p_encode(ctx, (__bridge const void *)cmd);
    id<MTLTexture> genTex = (ngen > 0) ? (__bridge id<MTLTexture>)p_output(ctx, 0) : nil;
    os_unfair_lock_unlock(&g_ctx_lock);
    return genTex;
}
