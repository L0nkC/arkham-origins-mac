#pragma once
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

CAMetalLayer *ao_surface(id<MTLDevice> device, CGSize size);
void ao_resize_surface(CGSize size);
void ao_wait_active(void);
