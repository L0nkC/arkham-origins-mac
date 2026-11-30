#pragma once

#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

// mode:
//   0 = Off
//   1 = LSFG 3.1 2x (Performance)
//   2 = LSFG 3.1 2x (Quality)
//   3 = Apple Vision 2x (Free, built-in VNGenerateOpticalFlowRequest)
void ao_lsfg_set_mode(int mode);
int ao_lsfg_mode(void);
void ao_lsfg_set_dll_path(const char *path);
const char *ao_lsfg_find_dll(void);
int ao_lsfg_is_bridge_available(void);
void ao_lsfg_reset(void);

#ifdef __OBJC__
// Encodes one real frame into the active frame generator (LSFG 3.1 or Apple Vision) on `cmd`.
// Returns the generated intermediate texture (t = 0.5) if ready, or nil while
// pipelines are initializing / history is warming up / generator is unavailable.
id<MTLTexture> ao_lsfg_encode(id<MTLDevice> dev,
                               id<MTLCommandBuffer> cmd,
                               id<MTLTexture> currTex);
#endif

#ifdef __cplusplus
}
#endif
