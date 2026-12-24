// Replaces Syphon's SyphonServerRendererMetal.m, whose shader can only be compiled with the full Xcode.
// Syphon needs it for flipped pictures and other pixel formats; this app always publishes unflipped BGRA (a plain copy).
#import "SyphonServerRendererMetal.h"
@implementation SyphonServerRendererMetal
- (instancetype)initWithDevice:(id<MTLDevice>)device colorPixelFormat:(MTLPixelFormat)format { return [super init]; }
- (void)renderFromTexture:(id<MTLTexture>)source inTexture:(id<MTLTexture>)target region:(NSRect)region onCommandBuffer:(id<MTLCommandBuffer>)buffer flip:(BOOL)flip {
    NSLog(@"Syphon: picture format not supported");
}
@end
