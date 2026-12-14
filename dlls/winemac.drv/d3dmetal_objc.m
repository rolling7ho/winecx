/*
 * Mac graphics driver hooks used by D3DMetal (part of the Apple Game Porting Toolkit)
 *
 * Copyright 2025 Brendan Shanks for CodeWeavers, Inc.
 *
 * This library is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License as published by the Free Software Foundation; either
 * version 2.1 of the License, or (at your option) any later version.
 *
 * This library is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
 * Lesser General Public License for more details.
 *
 * You should have received a copy of the GNU Lesser General Public
 * License along with this library; if not, write to the Free Software
 * Foundation, Inc., 51 Franklin St, Fifth Floor, Boston, MA 02110-1301, USA
 */

#if defined(__x86_64__)

#include "config.h"

#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <MetalFX/MetalFX.h>
#include <dlfcn.h>
#include <pthread.h>

#include "macdrv_cocoa.h"
#import "cocoa_app.h"
#import "cocoa_event.h"
#import "cocoa_window.h"
#import "d3dmetal_objc.h"

#pragma GCC diagnostic ignored "-Wdeclaration-after-statement"
#pragma clang diagnostic ignored "-Wunguarded-availability-new"


/* MetalFX upscaling of a swapchain smaller than its window (the "MetalFXUpscale"
 * option).  A game that is not DPI aware renders at the 96 DPI size, half the
 * Retina panel's pixels on each axis, and Core Animation stretched its drawable
 * up with a plain filter.  With the option on, the layer's drawables are the
 * window's full pixel size; the game draws into a texture of the size it asked
 * for, handed out in a stand-in drawable, and when it presents, MetalFX's
 * spatial scaler is encoded into the same command buffer, upscaling into the
 * real drawable just before it is shown.  The real drawable is only taken at
 * that point, so this adds no queueing of its own.
 */

static Class spatial_scaler_descriptor_class(void)
{
    static Class cls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (dlopen("/System/Library/Frameworks/MetalFX.framework/MetalFX", RTLD_LAZY | RTLD_LOCAL))
            cls = NSClassFromString(@"MTLFXSpatialScalerDescriptor");
    });
    return cls;
}

/* With the "UpscaleSharpness" option, MetalFX upscales into a texture of the
 * window's size, and a pass of RCAS (the robust contrast-adaptive sharpening
 * of AMD FidelityFX Super Resolution 1, which is MIT licensed) draws that into
 * the drawable, giving back the edge contrast an upscale softens.  MetalFX's
 * spatial scaler has no sharpening of its own.  RCAS expects values from 0 to
 * 1, so frames in a floating-point format are not sharpened. */
static const char rcas_source[] =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "struct V { float4 position [[position]]; };\n"
    "vertex V wine_rcas_vertex(uint vid [[vertex_id]])\n"
    "{\n"
    "    V out;\n"
    "    float2 uv = float2((vid << 1) & 2, vid & 2);\n"
    "    out.position = float4(uv * 2.0 - 1.0, 0.0, 1.0);\n"
    "    return out;\n"
    "}\n"
    "fragment float4 wine_rcas_fragment(V in [[stage_in]], texture2d<float, access::read> image [[texture(0)]],\n"
    "                                   constant float& sharpness [[buffer(0)]])\n"
    "{\n"
    "    int2 p = int2(in.position.xy), last = int2(image.get_width() - 1, image.get_height() - 1);\n"
    "    float4 e = image.read(uint2(p));\n"
    "    float3 b = image.read(uint2(clamp(p + int2(0, -1), int2(0), last))).rgb;\n"
    "    float3 d = image.read(uint2(clamp(p + int2(-1, 0), int2(0), last))).rgb;\n"
    "    float3 f = image.read(uint2(clamp(p + int2(1, 0), int2(0), last))).rgb;\n"
    "    float3 h = image.read(uint2(clamp(p + int2(0, 1), int2(0), last))).rgb;\n"
    "    float bL = b.b * 0.5 + (b.r * 0.5 + b.g), dL = d.b * 0.5 + (d.r * 0.5 + d.g);\n"
    "    float eL = e.b * 0.5 + (e.r * 0.5 + e.g), fL = f.b * 0.5 + (f.r * 0.5 + f.g);\n"
    "    float hL = h.b * 0.5 + (h.r * 0.5 + h.g);\n"
    "    float nz = 0.25 * (bL + dL + fL + hL) - eL;\n"
    "    float range = max(max(max(bL, dL), max(eL, fL)), hL) - min(min(min(bL, dL), min(eL, fL)), hL);\n"
    "    nz = -0.5 * saturate(abs(nz) / max(range, 1.0e-5)) + 1.0;\n"
    "    float3 mn4 = min(min(b, d), min(f, h)), mx4 = max(max(b, d), max(f, h));\n"
    "    float3 mn5 = min(mn4, e.rgb), mx5 = max(mx4, e.rgb);\n"
    "    float3 hitMin = mn5 / max(4.0 * mx4, 1.0e-5);\n"
    "    float3 hitMax = (1.0 - mx5) / min(4.0 * mn4 - 4.0, -1.0e-5);\n"
    "    float3 lobeRGB = max(-hitMin, hitMax);\n"
    "    float lobe = max(-(0.25 - 1.0 / 16.0), min(max(lobeRGB.r, max(lobeRGB.g, lobeRGB.b)), 0.0)) * sharpness * nz;\n"
    "    return float4((lobe * (b + d + f + h) + e.rgb) / (4.0 * lobe + 1.0), e.a);\n"
    "}\n";

static BOOL format_takes_sharpening(MTLPixelFormat format)
{
    switch (format)
    {
        case MTLPixelFormatBGRA8Unorm:
        case MTLPixelFormatBGRA8Unorm_sRGB:
        case MTLPixelFormatRGBA8Unorm:
        case MTLPixelFormatRGBA8Unorm_sRGB:
        case MTLPixelFormatBGR10A2Unorm:
        case MTLPixelFormatRGB10A2Unorm:
            return YES;
        default:
            return NO;
    }
}

/* The sharpening pass drawing into drawables of format, built once. */
static id<MTLRenderPipelineState> sharpen_pipeline(id<MTLDevice> device, MTLPixelFormat format)
{
    static pthread_mutex_t mutex = PTHREAD_MUTEX_INITIALIZER;
    static NSMutableDictionary* pipelines;
    static NSMutableSet* failed;
    NSString* key = [NSString stringWithFormat:@"%llu/%lu", device.registryID, (unsigned long)format];
    id<MTLRenderPipelineState> pipeline;

    if (!format_takes_sharpening(format)) return nil;
    pthread_mutex_lock(&mutex);
    if (!pipelines)
    {
        pipelines = [[NSMutableDictionary alloc] init];
        failed = [[NSMutableSet alloc] init];
    }
    if (!(pipeline = pipelines[key]) && ![failed containsObject:key])
    {
        NSError* error = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:@(rcas_source) options:nil error:&error];
        MTLRenderPipelineDescriptor* desc = [[MTLRenderPipelineDescriptor alloc] init];
        id<MTLFunction> vertex = [library newFunctionWithName:@"wine_rcas_vertex"];
        id<MTLFunction> fragment = [library newFunctionWithName:@"wine_rcas_fragment"];
        desc.label = @"Wine RCAS sharpening";
        desc.vertexFunction = vertex;
        desc.fragmentFunction = fragment;
        desc.colorAttachments[0].pixelFormat = format;
        if (vertex && fragment) pipeline = [device newRenderPipelineStateWithDescriptor:desc error:&error];
        if (pipeline)
        {
            pipelines[key] = pipeline;
            [pipeline release];
        }
        else
        {
            [failed addObject:key];
            NSLog(@"winemac: no RCAS sharpening: %@", error);
        }
        [vertex release];
        [fragment release];
        [desc release];
        [library release];
    }
    pthread_mutex_unlock(&mutex);
    return pipeline;
}

@interface WineUpscaleDrawable : NSObject <CAMetalDrawable>
{
    WineMetalLayer* _layer;
    id<MTLTexture> _texture;
    id<MTLFXSpatialScaler> _scaler;
    NSUInteger _drawableID;
    id<CAMetalDrawable> _drawable;
    NSMutableArray* _presentedHandlers;
    id<MTLEvent> _renderedEvent;
    uint64_t _renderedValue;
    id<MTLTexture> _upscaled;
    id<MTLRenderPipelineState> _sharpen;
    float _sharpness;
}
    - (instancetype) initWithLayer:(WineMetalLayer*)layer texture:(id<MTLTexture>)texture
                            scaler:(id<MTLFXSpatialScaler>)scaler drawableID:(NSUInteger)drawableID;
    - (void) sharpenInto:(id<MTLTexture>)upscaled with:(id<MTLRenderPipelineState>)pipeline
               sharpness:(float)sharpness;
    - (id<CAMetalDrawable>) upscaleInCommandBuffer:(id<MTLCommandBuffer>)commandBuffer;
    - (void) makeResidentForQueue:(id)queue;
    - (void) signalRenderedOnQueue:(id)queue;
@end

@interface WineMetalLayer ()
    - (id<CAMetalDrawable>) realNextDrawable;
    - (id<MTLCommandQueue>) fallbackQueue;
    - (void) addUpscaleResidencyToQueue:(id)queue;
    - (id<MTLEvent>) renderedEvent:(uint64_t*)value;
@end

@implementation WineUpscaleDrawable

    - (instancetype) initWithLayer:(WineMetalLayer*)layer texture:(id<MTLTexture>)texture
                            scaler:(id<MTLFXSpatialScaler>)scaler drawableID:(NSUInteger)drawableID
    {
        self = [super init];
        if (self)
        {
            _layer = [layer retain];
            _texture = [texture retain];
            _scaler = [scaler retain];
            _drawableID = drawableID;
        }
        return self;
    }

    - (void) dealloc
    {
        [_layer release];
        [_texture release];
        [_scaler release];
        [_drawable release];
        [_presentedHandlers release];
        [_renderedEvent release];
        [_upscaled release];
        [_sharpen release];
        [super dealloc];
    }

    /* The upscale goes to upscaled, and pipeline sharpens it into the drawable. */
    - (void) sharpenInto:(id<MTLTexture>)upscaled with:(id<MTLRenderPipelineState>)pipeline
               sharpness:(float)sharpness
    {
        _upscaled = [upscaled retain];
        _sharpen = [pipeline retain];
        _sharpness = sharpness;
    }

    - (id<MTLTexture>) texture { return _texture; }
    - (CAMetalLayer*) layer { return _layer; }
    - (NSUInteger) drawableID { return _drawableID; }

    - (CFTimeInterval) presentedTime
    {
        @synchronized(self) { return _drawable ? _drawable.presentedTime : 0; }
    }

    /* Handlers wait for the real drawable, and are told this one was presented. */
    - (void) addPresentedHandler:(MTLDrawablePresentedHandler)block
    {
        if (!block) return;
        @synchronized(self)
        {
            if (!_drawable)
            {
                if (!_presentedHandlers) _presentedHandlers = [[NSMutableArray alloc] init];
                [_presentedHandlers addObject:[[block copy] autorelease]];
                return;
            }
        }
        [_drawable addPresentedHandler:^(id<MTLDrawable> drawable) { block(self); }];
    }

    /* The layer's real drawable, taken the first time it is needed. */
    - (id<CAMetalDrawable>) realDrawable
    {
        id<CAMetalDrawable> drawable;
        NSArray* handlers;

        @synchronized(self)
        {
            if (_drawable) return _drawable;
        }
        if (!(drawable = [_layer realNextDrawable])) return nil;
        @synchronized(self)
        {
            if (_drawable) return _drawable;
            _drawable = [drawable retain];
            handlers = [_presentedHandlers autorelease];
            _presentedHandlers = nil;
        }
        for (MTLDrawablePresentedHandler block in handlers)
            [drawable addPresentedHandler:^(id<MTLDrawable> real) { block(self); }];
        return drawable;
    }

    /* Anything else a drawable is asked goes to the real one. */
    - (id) forwardingTargetForSelector:(SEL)sel
    {
        static BOOL logged;
        if (!logged)
        {
            logged = YES;
            NSLog(@"winemac: MetalFX stand-in drawable forwarding %@", NSStringFromSelector(sel));
        }
        return [self realDrawable];
    }

    /* A Metal 4 queue only reaches resources in its residency sets. */
    - (void) makeResidentForQueue:(id)queue
    {
        [_layer addUpscaleResidencyToQueue:queue];
    }

    /* A Metal 4 queue's frame is done with the stand-in once the queue gets
     * past this point; the upscale, on another queue, waits for it. */
    - (void) signalRenderedOnQueue:(id)queue
    {
        uint64_t value;
        id<MTLEvent> event = [_layer renderedEvent:&value];
        if (!event) return;
        [queue signalEvent:event value:value];
        @synchronized(self)
        {
            [_renderedEvent release];
            _renderedEvent = [event retain];
            _renderedValue = value;
        }
    }

    /* Takes the layer's real drawable and encodes the upscale into it. */
    - (id<CAMetalDrawable>) upscaleInCommandBuffer:(id<MTLCommandBuffer>)commandBuffer
    {
        id<CAMetalDrawable> drawable = [self realDrawable];
        id<MTLTexture> output;
        if (!drawable) return nil;
        output = drawable.texture;
        @synchronized(_layer)
        {
            if (_scaler && output.width == _scaler.outputWidth && output.height == _scaler.outputHeight &&
                output.pixelFormat == _scaler.outputTextureFormat)
            {
                BOOL sharpen = _upscaled && _sharpen && _upscaled.width == output.width &&
                               _upscaled.height == output.height && _upscaled.pixelFormat == output.pixelFormat;
                _scaler.colorTexture = _texture;
                _scaler.outputTexture = sharpen ? _upscaled : output;
                _scaler.inputContentWidth = _texture.width;
                _scaler.inputContentHeight = _texture.height;
                [_scaler encodeToCommandBuffer:commandBuffer];
                if (sharpen)
                {
                    MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
                    id<MTLRenderCommandEncoder> encoder;
                    pass.colorAttachments[0].texture = output;
                    pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
                    encoder = [commandBuffer renderCommandEncoderWithDescriptor:pass];
                    [encoder setRenderPipelineState:_sharpen];
                    [encoder setFragmentTexture:_upscaled atIndex:0];
                    [encoder setFragmentBytes:&_sharpness length:sizeof(_sharpness) atIndex:0];
                    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    [encoder endEncoding];
                }
            }
        }
        return drawable;
    }

    /* Presenting the drawable itself, as D3DMetal does with a Metal 4 queue:
     * the upscale goes in a command buffer of the layer's own, which waits for
     * the game's queue to signal it is done with the frame. */
    - (void) presentWithCommandBuffer:(void (^)(id<MTLCommandBuffer>, id<CAMetalDrawable>))present
    {
        id<MTLCommandBuffer> commandBuffer = [[_layer fallbackQueue] commandBuffer];
        id<CAMetalDrawable> drawable;
        @synchronized(self)
        {
            if (_renderedEvent) [commandBuffer encodeWaitForEvent:_renderedEvent value:_renderedValue];
        }
        drawable = [self upscaleInCommandBuffer:commandBuffer];
        if (drawable) present(commandBuffer, drawable);
        [commandBuffer commit];
    }

    - (void) present
    {
        [self presentWithCommandBuffer:^(id<MTLCommandBuffer> cb, id<CAMetalDrawable> d) { [cb presentDrawable:d]; }];
    }

    - (void) presentAtTime:(CFTimeInterval)time
    {
        [self presentWithCommandBuffer:^(id<MTLCommandBuffer> cb, id<CAMetalDrawable> d) {
            [cb presentDrawable:d atTime:time];
        }];
    }

    - (void) presentAfterMinimumDuration:(CFTimeInterval)duration
    {
        [self presentWithCommandBuffer:^(id<MTLCommandBuffer> cb, id<CAMetalDrawable> d) {
            [cb presentDrawable:d afterMinimumDuration:duration];
        }];
    }

@end


/* The command buffer classes' own present methods are replaced so a stand-in
 * drawable is swapped for the upscaled real one.  Each replacement calls the
 * method it replaced; a subclass's that calls its superclass's reaches that
 * class's replacement with the real drawable already in hand, which it passes
 * on unchanged. */
static id real_drawable_for(id command_buffer, id drawable)
{
    if (![drawable isKindOfClass:[WineUpscaleDrawable class]]) return drawable;
    return [(WineUpscaleDrawable*)drawable upscaleInCommandBuffer:command_buffer];
}

static BOOL class_defines(Class cls, SEL sel)
{
    unsigned int count, i;
    Method *methods = class_copyMethodList(cls, &count);
    BOOL found = NO;

    for (i = 0; i < count && !found; i++)
        found = method_getName(methods[i]) == sel;
    free(methods);
    return found;
}

static void hook_present(Class cls)
{
    SEL sel = @selector(presentDrawable:);
    if (class_defines(cls, sel))
    {
        Method method = class_getInstanceMethod(cls, sel);
        void (*orig)(id, SEL, id) = (void *)method_getImplementation(method);
        method_setImplementation(method, imp_implementationWithBlock(^(id cb, id drawable) {
            if ((drawable = real_drawable_for(cb, drawable))) orig(cb, sel, drawable);
        }));
    }
}

static void hook_present_with_time(Class cls, SEL sel)
{
    if (class_defines(cls, sel))
    {
        Method method = class_getInstanceMethod(cls, sel);
        void (*orig)(id, SEL, id, CFTimeInterval) = (void *)method_getImplementation(method);
        method_setImplementation(method, imp_implementationWithBlock(^(id cb, id drawable, CFTimeInterval time) {
            if ((drawable = real_drawable_for(cb, drawable))) orig(cb, sel, drawable, time);
        }));
    }
}

/* A Metal 4 queue waits for and signals the drawable itself.  The stand-in
 * needs no waiting (the real drawable is waited for when it is presented),
 * and its signal becomes the event the upscale waits for. */
static void hook_queue(Class cls)
{
    SEL wait = @selector(waitForDrawable:), signal = @selector(signalDrawable:);
    if (class_defines(cls, wait))
    {
        Method method = class_getInstanceMethod(cls, wait);
        void (*orig)(id, SEL, id) = (void *)method_getImplementation(method);
        method_setImplementation(method, imp_implementationWithBlock(^(id queue, id drawable) {
            if ([drawable isKindOfClass:[WineUpscaleDrawable class]])
                [(WineUpscaleDrawable*)drawable makeResidentForQueue:queue];
            else
                orig(queue, wait, drawable);
        }));
    }
    if (class_defines(cls, signal))
    {
        Method method = class_getInstanceMethod(cls, signal);
        void (*orig)(id, SEL, id) = (void *)method_getImplementation(method);
        method_setImplementation(method, imp_implementationWithBlock(^(id queue, id drawable) {
            if ([drawable isKindOfClass:[WineUpscaleDrawable class]])
                [(WineUpscaleDrawable*)drawable signalRenderedOnQueue:queue];
            else
                orig(queue, signal, drawable);
        }));
    }
}

/* Every command buffer class that defines a present method itself: the
 * device's command buffers come in more than one class (plain, unretained
 * references, the validation layer's), and which D3DMetal gets cannot be
 * asked ahead.  Only C runtime calls, so no class is initialized by this. */
static BOOL install_present_hooks(void)
{
    static BOOL installed;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        unsigned int count, i;
        Class *classes = objc_copyClassList(&count);

        for (i = 0; i < count; i++)
        {
            Class cls = classes[i];
            if (strstr(class_getName(cls), "CommandQueue") &&
                (class_defines(cls, @selector(waitForDrawable:)) || class_defines(cls, @selector(signalDrawable:))))
            {
                hook_queue(cls);
                continue;
            }
            if (!strstr(class_getName(cls), "CommandBuffer") || !class_respondsToSelector(cls, @selector(commit)))
                continue;
            if (!class_defines(cls, @selector(presentDrawable:)) &&
                !class_defines(cls, @selector(presentDrawable:atTime:)) &&
                !class_defines(cls, @selector(presentDrawable:afterMinimumDuration:)))
                continue;
            hook_present(cls);
            hook_present_with_time(cls, @selector(presentDrawable:atTime:));
            hook_present_with_time(cls, @selector(presentDrawable:afterMinimumDuration:));
            installed = YES;
        }
        free(classes);
    });
    return installed;
}


@implementation WineMetalLayer
{
    CGSize _gameSize;
    BOOL _upscaling;
    BOOL _framebufferOnly;
    id<MTLFXSpatialScaler> _scaler;
    id<MTLTexture> _textures[4];
    id<MTLTexture> _upscaled[4];
    id<MTLRenderPipelineState> _sharpen;
    NSUInteger _nextTexture;
    NSUInteger _nextDrawableID;
    id<MTLCommandQueue> _fallbackQueue;
    id<MTLResidencySet> _residencySet;
    NSMutableSet* _residentQueues;
    id<MTLEvent> _renderedEvent;
    uint64_t _renderedValue;
}

    - (void) dealloc
    {
        unsigned int i;
        [_scaler release];
        for (i = 0; i < 4; i++)
        {
            [_textures[i] release];
            [_upscaled[i] release];
        }
        [_sharpen release];
        [_fallbackQueue release];
        [_residencySet release];
        [_residentQueues release];
        [_renderedEvent release];
        [super dealloc];
    }

    /* The window's size in pixels, which the upscale fills. */
    - (CGSize) targetSize
    {
        CGSize size = self.bounds.size;
        CGFloat scale = self.contentsScale;
        return CGSizeMake(floor(size.width * scale + 0.5), floor(size.height * scale + 0.5));
    }

    /* Decides whether to upscale the game's size to target, and readies the
     * scaler for it.  Touches only this object's own state, so it can run
     * under its lock: Core Animation is asked nothing while that is held,
     * since it may be calling into the layer from another thread. */
    - (BOOL) prepareUpscaleTo:(CGSize)target format:(MTLPixelFormat)format device:(id<MTLDevice>)device
    {
        BOOL upscale = _gameSize.width >= 1 && _gameSize.height >= 1 &&
                       target.width > _gameSize.width * 1.1 && target.height > _gameSize.height * 1.1 &&
                       spatial_scaler_descriptor_class();
        unsigned int i;

        if (upscale && !(_scaler && _scaler.inputWidth == (NSUInteger)_gameSize.width &&
                         _scaler.inputHeight == (NSUInteger)_gameSize.height &&
                         _scaler.outputWidth == (NSUInteger)target.width &&
                         _scaler.outputHeight == (NSUInteger)target.height &&
                         _scaler.colorTextureFormat == format))
        {
            MTLFXSpatialScalerDescriptor *desc = [[spatial_scaler_descriptor_class() alloc] init];
            desc.inputWidth = _gameSize.width;
            desc.inputHeight = _gameSize.height;
            desc.outputWidth = target.width;
            desc.outputHeight = target.height;
            desc.colorTextureFormat = format;
            desc.outputTextureFormat = format;
            desc.colorProcessingMode = format == MTLPixelFormatRGBA16Float ?
                                       MTLFXSpatialScalerColorProcessingModeHDR :
                                       MTLFXSpatialScalerColorProcessingModePerceptual;
            [_scaler release];
            _scaler = [desc newSpatialScalerWithDevice:device];
            [desc release];
            for (i = 0; i < 4; i++)
            {
                [_textures[i] release];
                _textures[i] = nil;
                [_upscaled[i] release];
                _upscaled[i] = nil;
            }
            [_sharpen release];
            _sharpen = metalfx_sharpness > 0 ? [sharpen_pipeline(device, format) retain] : nil;
            if (_residencySet)
            {
                [_residencySet removeAllAllocations];
                [_residencySet commit];
            }
        }
        return upscale && _scaler && install_present_hooks();
    }

    /* Sets the drawables' size for a game asking for size, upscaled or not. */
    - (void) applyGameSize:(CGSize)size
    {
        CGSize target = [self targetSize];
        MTLPixelFormat format = self.pixelFormat;
        id<MTLDevice> device = self.device;
        BOOL upscale, was;

        @synchronized(self)
        {
            _gameSize = size;
            was = _upscaling;
            upscale = _upscaling = [self prepareUpscaleTo:target format:format device:device];
        }
        if (upscale != was)
            NSLog(@"winemac: MetalFX upscaling %@ (%.0fx%.0f to %.0fx%.0f)", upscale ? @"on" : @"off",
                  size.width, size.height, target.width, target.height);
        /* MetalFX writes the drawable from a shader. */
        if (upscale && !was)
        {
            _framebufferOnly = self.framebufferOnly;
            self.framebufferOnly = NO;
        }
        else if (!upscale && was)
            self.framebufferOnly = _framebufferOnly;
        [super setDrawableSize:upscale ? target : size];
    }

    /* Without the option, every method here is CAMetalLayer's own. */
    - (void) setDrawableSize:(CGSize)size
    {
        if (!metalfx_upscale)
        {
            [super setDrawableSize:size];
            return;
        }
        [self applyGameSize:size];
    }

    - (void) setPixelFormat:(MTLPixelFormat)format
    {
        CGSize size;

        [super setPixelFormat:format];
        if (!metalfx_upscale) return;
        @synchronized(self)
        {
            size = _gameSize;
        }
        if (size.width > 0 && size.height > 0) [self applyGameSize:size];
    }

    - (id<CAMetalDrawable>) realNextDrawable
    {
        return [super nextDrawable];
    }

    - (id<MTLCommandQueue>) fallbackQueue
    {
        id<MTLDevice> device = self.device;
        @synchronized(self)
        {
            if (!_fallbackQueue) _fallbackQueue = [device newCommandQueue];
            return _fallbackQueue;
        }
    }

    - (void) addUpscaleResidencyToQueue:(id)queue
    {
        id<MTLDevice> device = self.device;
        @synchronized(self)
        {
            unsigned int i;
            if (!_residencySet)
            {
                MTLResidencySetDescriptor *desc = [[MTLResidencySetDescriptor alloc] init];
                desc.label = @"Wine MetalFX upscale";
                _residencySet = [device newResidencySetWithDescriptor:desc error:nil];
                [desc release];
                if (!_residencySet) return;
                for (i = 0; i < 4; i++)
                    if (_textures[i]) [_residencySet addAllocation:_textures[i]];
                [_residencySet commit];
                [_residencySet requestResidency];
                _residentQueues = [[NSMutableSet alloc] init];
            }
            if ([_residentQueues containsObject:[NSValue valueWithNonretainedObject:queue]]) return;
            [_residentQueues addObject:[NSValue valueWithNonretainedObject:queue]];
            [queue addResidencySet:_residencySet];
        }
    }

    - (id<MTLEvent>) renderedEvent:(uint64_t*)value
    {
        id<MTLDevice> device = self.device;
        @synchronized(self)
        {
            if (!_renderedEvent) _renderedEvent = [device newEvent];
            *value = ++_renderedValue;
            return _renderedEvent;
        }
    }

    /* A stand-in drawable at the game's size, or nil when not upscaling. */
    - (id<CAMetalDrawable>) upscaleDrawable
    {
        MTLPixelFormat format = self.pixelFormat;
        id<MTLDevice> device = self.device;

        @synchronized(self)
        {
            id<MTLTexture> texture;
            WineUpscaleDrawable* drawable;

            /* A window resized without a new swapchain size keeps its last
             * upscale, which Core Animation then stretches. */
            if (!_upscaling || format != _scaler.colorTextureFormat) return nil;

            if (!(texture = _textures[_nextTexture]))
            {
                MTLTextureDescriptor *desc = [MTLTextureDescriptor
                    texture2DDescriptorWithPixelFormat:format
                                                 width:_gameSize.width
                                                height:_gameSize.height
                                             mipmapped:NO];
                desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead |
                             MTLTextureUsageShaderWrite | _scaler.colorTextureUsage;
                desc.storageMode = MTLStorageModePrivate;
                texture = _textures[_nextTexture] = [device newTextureWithDescriptor:desc];
                if (_residencySet && texture)
                {
                    [_residencySet addAllocation:texture];
                    [_residencySet commit];
                }
            }
            if (!texture) return nil;
            if (_sharpen && !_upscaled[_nextTexture])
            {
                MTLTextureDescriptor *desc = [MTLTextureDescriptor
                    texture2DDescriptorWithPixelFormat:format
                                                 width:_scaler.outputWidth
                                                height:_scaler.outputHeight
                                             mipmapped:NO];
                desc.usage = MTLTextureUsageShaderRead | _scaler.outputTextureUsage;
                desc.storageMode = MTLStorageModePrivate;
                _upscaled[_nextTexture] = [device newTextureWithDescriptor:desc];
            }
            drawable = [[[WineUpscaleDrawable alloc] initWithLayer:self texture:texture scaler:_scaler
                                                        drawableID:++_nextDrawableID] autorelease];
            if (_sharpen && _upscaled[_nextTexture])
                [drawable sharpenInto:_upscaled[_nextTexture] with:_sharpen sharpness:metalfx_sharpness / 100.0f];
            _nextTexture = (_nextTexture + 1) % 4;
            return drawable;
        }
    }


    /* Extend [CAMetalLayer nextDrawable] so client_surface_present() can be
     * called for the corresponding client_surface.
     */
    - (id<CAMetalDrawable>) nextDrawable
    {
        static Class wineMetalViewClass;
        static Class wineContentViewClass;
        static Class wineWindowClass;
        static dispatch_once_t classOnce;
        dispatch_once(&classOnce, ^{
            wineMetalViewClass = NSClassFromString(@"WineMetalView");
            wineContentViewClass = NSClassFromString(@"WineContentView");
            wineWindowClass = NSClassFromString(@"WineWindow");
        });

        /* CAMetalLayer's delegate is the WineMetalView that contains it (seems like that's always true
         * for an NSView backing layer).
         * That WineMetalView's parent is the client_surface->cocoa_view WineContentView, it has the
         * client_surface set on it as an associated object.
         */
        if ([self.delegate isKindOfClass:wineMetalViewClass])
        {
            NSView* view = (NSView *)self.delegate;
            if ([view.superview isHidden] &&
                [view.superview isKindOfClass:wineContentViewClass] &&
                [view.window    isKindOfClass:wineWindowClass])
            {
                void *client_surface = macdrv_get_view_d3dmetal_client_surface((macdrv_view)view.superview);
                if (client_surface)
                {
                    macdrv_event* event;
                    event = macdrv_create_event(CLIENT_SURFACE_PRESENTED, (WineWindow*)view.window);
                    event->client_surface_presented.client_surface = client_surface;

                    WineEventQueue *queue = [(WineWindow*)view.window queue];
                    [queue postEvent:event];
                    macdrv_release_event(event);
                }
            }
        }

        id<CAMetalDrawable> upscale = metalfx_upscale ? [self upscaleDrawable] : nil;
        return upscale ? upscale : [super nextDrawable];
    }

@end

#endif
