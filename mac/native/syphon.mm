// HOPE Dome Sim – native Syphon module of the macOS app
// Created by Sonarkon – https://github.com/sonarkon/Dome-Sim – MIT License
//
// Pictures stay on the GPU all the time. Input: every frame of a Syphon server is copied into an IOSurface of our own
// (Syphon overwrites its surface with the next frame) and handed to Electron, which gives it to the page as a VideoFrame.
// Output: Electron paints an invisible window into an IOSurface, which is published as a Syphon server.
//
// Syphon is © the Syphon contributors, BSD 2-clause style licence: https://github.com/Syphon/Syphon-Framework

#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurface.h>
#import "SyphonServerDirectory.h"
#import "SyphonMetalClient.h"
#import "SyphonMetalServer.h"
#include <node_api.h>
#include <map>
#include <mutex>
#include <vector>

static id<MTLDevice> gDevice;
static id<MTLCommandQueue> gQueue;
static napi_threadsafe_function gOnFrame, gOnPublished;
static std::mutex gLock;   // guards everything below
static int gNextId = 1;

// One frame buffer: in use from the copy until JavaScript releases it
struct Frame { int num, source; IOSurfaceRef surface; id<MTLTexture> texture; size_t w, h; bool used; };
struct Source { SyphonMetalClient *client; std::vector<Frame *> frames; bool missed = false; };
static const size_t MAX_FRAMES = 7;   // per source: shown, two waiting in the page, three on their way, one spare
static std::map<int, Source *> gSources;
static std::map<int, Frame *> gFrames;
static std::map<int, SyphonMetalServer *> gServers;   // main thread only

static id<MTLTexture> wrap(IOSurfaceRef s, MTLTextureUsage usage) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:IOSurfaceGetWidth(s) height:IOSurfaceGetHeight(s) mipmapped:NO];
    d.usage = usage;
    return [gDevice newTextureWithDescriptor:d iosurface:s plane:0];
}
static void destroyFrame(Frame *f) { gFrames.erase(f->num); CFRelease(f->surface); delete f; }
static Frame *takeFrame(int source, Source *s, size_t w, size_t h) {
    Frame *hit = nullptr;
    for (size_t i = 0; i < s->frames.size();) {
        Frame *f = s->frames[i];
        if (!f->used && (f->w != w || f->h != h)) { destroyFrame(f); s->frames.erase(s->frames.begin() + i); continue; }   // the source changed its size
        if (!f->used && !hit) hit = f;
        i++;
    }
    if (!hit && s->frames.size() < MAX_FRAMES) {
        IOSurfaceRef surf = IOSurfaceCreate((__bridge CFDictionaryRef)@{ (id)kIOSurfaceWidth: @(w), (id)kIOSurfaceHeight: @(h),
            (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfacePixelFormat: @((uint32_t)'BGRA') });
        id<MTLTexture> tex = surf ? wrap(surf, MTLTextureUsageShaderRead) : nil;
        if (!tex) { if (surf) CFRelease(surf); return nullptr; }
        hit = new Frame{ gNextId++, source, surf, tex, w, h, false };
        s->frames.push_back(hit); gFrames[hit->num] = hit;
    }
    if (hit) hit->used = true;
    return hit;
}
// Copies the current frame of a source and reports it to JavaScript. Called on any thread.
static void grab(int source) {
    @autoreleasepool {
        SyphonMetalClient *client;
        { std::lock_guard<std::mutex> l(gLock); auto it = gSources.find(source); if (it == gSources.end()) return; client = it->second->client; }
        id<MTLTexture> t = [client newFrameImage];
        if (!t || t.pixelFormat != MTLPixelFormatBGRA8Unorm) return;
        Frame *f;
        {
            std::lock_guard<std::mutex> l(gLock);
            auto it = gSources.find(source); if (it == gSources.end()) return;
            f = takeFrame(source, it->second, t.width, t.height);
            it->second->missed = !f;   // all buffers in use: fetched again as soon as one is released
        }
        if (!f) return;
        id<MTLTexture> dst = f->texture; int fid = f->num;
        id<MTLCommandBuffer> cb = [gQueue commandBuffer];
        id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
        [b copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(t.width, t.height, 1)
                 toTexture:dst destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [b endEncoding];
        [cb addCompletedHandler:^(id<MTLCommandBuffer>) { napi_call_threadsafe_function(gOnFrame, (void *)(intptr_t)fid, napi_tsfn_nonblocking); }];
        [cb commit];
    }
}

/* ───── JavaScript interface ───── */
struct Args { napi_value v[7]; Args(napi_env e, napi_callback_info i) { size_t n = 7; napi_get_cb_info(e, i, &n, v, nullptr, nullptr); } };
static int toInt(napi_env e, napi_value v) { int32_t x = 0; napi_get_value_int32(e, v, &x); return x; }
static NSString *toStr(napi_env e, napi_value v) { char b[1024]; size_t n = 0; if (napi_get_value_string_utf8(e, v, b, sizeof b, &n) != napi_ok) return @""; return [[NSString alloc] initWithBytes:b length:n encoding:NSUTF8StringEncoding] ?: @""; }
static napi_value fromInt(napi_env e, int x) { napi_value r; napi_create_int32(e, x, &r); return r; }

// onFrame(source, frame, IOSurfaceRef, width, height)
static void callOnFrame(napi_env e, napi_value fn, void *, void *data) {
    if (!e) return;
    Frame f;
    { std::lock_guard<std::mutex> l(gLock); auto it = gFrames.find((int)(intptr_t)data); if (it == gFrames.end()) return; f = *it->second; }
    napi_value a[5], u; void *p;
    napi_get_undefined(e, &u);
    a[0] = fromInt(e, f.source); a[1] = fromInt(e, f.num); napi_create_buffer_copy(e, sizeof f.surface, &f.surface, &p, &a[2]); a[3] = fromInt(e, (int)f.w); a[4] = fromInt(e, (int)f.h);
    napi_call_function(e, u, fn, 5, a, nullptr);
}
// onPublished(token): the surface given to publish() is no longer needed
static void callOnPublished(napi_env e, napi_value fn, void *, void *data) {
    if (!e) return;
    napi_value a = fromInt(e, (int)(intptr_t)data), u; napi_get_undefined(e, &u);
    napi_call_function(e, u, fn, 1, &a, nullptr);
}
// init(onFrame, onPublished) → true if a GPU is available
static napi_value init(napi_env e, napi_callback_info i) {
    Args a(e, i); napi_value name, r;
    gDevice = MTLCreateSystemDefaultDevice(); gQueue = [gDevice newCommandQueue];
    napi_create_string_utf8(e, "syphon", NAPI_AUTO_LENGTH, &name);
    napi_create_threadsafe_function(e, a.v[0], nullptr, name, 0, 1, nullptr, nullptr, nullptr, callOnFrame, &gOnFrame);
    napi_create_threadsafe_function(e, a.v[1], nullptr, name, 0, 1, nullptr, nullptr, nullptr, callOnPublished, &gOnPublished);
    napi_unref_threadsafe_function(e, gOnFrame); napi_unref_threadsafe_function(e, gOnPublished);
    [SyphonServerDirectory sharedDirectory];
    napi_get_boolean(e, gQueue != nil, &r); return r;
}
// servers() → JSON [{ uuid, name, app }] without our own servers
static napi_value servers(napi_env e, napi_callback_info) {
    @autoreleasepool {
        NSMutableSet *own = [NSMutableSet set]; NSMutableArray *list = [NSMutableArray array];
        for (auto &s : gServers) { id u = s.second.serverDescription[SyphonServerDescriptionUUIDKey]; if (u) [own addObject:u]; }
        for (NSDictionary *s in SyphonServerDirectory.sharedDirectory.servers) {
            NSString *u = s[SyphonServerDescriptionUUIDKey], *n = s[SyphonServerDescriptionNameKey], *app = s[SyphonServerDescriptionAppNameKey];
            if (![u isKindOfClass:NSString.class] || [own containsObject:u]) continue;
            [list addObject:@{ @"uuid": u, @"name": [n isKindOfClass:NSString.class] ? n : @"", @"app": [app isKindOfClass:NSString.class] ? app : @"" }];
        }
        NSData *j = [NSJSONSerialization dataWithJSONObject:list options:NSJSONWritingSortedKeys error:nil];
        napi_value r; napi_create_string_utf8(e, (const char *)j.bytes, j.length, &r); return r;
    }
}
// openSource(uuid) → source id, 0 if there is no such server
static napi_value openSource(napi_env e, napi_callback_info i) {
    @autoreleasepool {
        NSString *uuid = toStr(e, Args(e, i).v[0]); NSDictionary *desc = nil;
        for (NSDictionary *s in SyphonServerDirectory.sharedDirectory.servers) if ([s[SyphonServerDescriptionUUIDKey] isEqual:uuid]) desc = s;
        if (!desc) return fromInt(e, 0);
        int id; { std::lock_guard<std::mutex> l(gLock); id = gNextId++; }
        SyphonMetalClient *c = [[SyphonMetalClient alloc] initWithServerDescription:desc device:gDevice options:nil newFrameHandler:^(SyphonMetalClient *) { grab(id); }];
        if (!c) return fromInt(e, 0);
        { std::lock_guard<std::mutex> l(gLock); Source *s = new Source; s->client = c; gSources[id] = s; }
        return fromInt(e, id);
    }
}
static napi_value closeSource(napi_env e, napi_callback_info i) {
    int id = toInt(e, Args(e, i).v[0]); SyphonMetalClient *c = nil;
    {
        std::lock_guard<std::mutex> l(gLock);
        auto it = gSources.find(id); if (it == gSources.end()) return nullptr;
        c = it->second->client;
        for (Frame *f : it->second->frames) if (!f->used) destroyFrame(f);   // the others are destroyed when they are released
        delete it->second; gSources.erase(it);
    }
    [c stop]; return nullptr;
}
// fetch(source): report the current frame (again), e.g. of a source that stands still
static napi_value fetch(napi_env e, napi_callback_info i) { grab(toInt(e, Args(e, i).v[0])); return nullptr; }
static napi_value releaseFrame(napi_env e, napi_callback_info i) {
    int again = 0;
    {
        std::lock_guard<std::mutex> l(gLock);
        auto it = gFrames.find(toInt(e, Args(e, i).v[0])); if (it == gFrames.end()) return nullptr;
        Frame *f = it->second; auto s = gSources.find(f->source);
        f->used = false;
        if (s == gSources.end()) destroyFrame(f); else if (s->second->missed) { s->second->missed = false; again = f->source; }
    }
    if (again) grab(again);
    return nullptr;
}
// openServer(name) → server id
static napi_value openServer(napi_env e, napi_callback_info i) {
    @autoreleasepool {
        SyphonMetalServer *s = [[SyphonMetalServer alloc] initWithName:toStr(e, Args(e, i).v[0]) device:gDevice options:nil];
        if (!s) return fromInt(e, 0);
        std::lock_guard<std::mutex> l(gLock); int id = gNextId++; gServers[id] = s; return fromInt(e, id);
    }
}
static napi_value closeServer(napi_env e, napi_callback_info i) { auto it = gServers.find(toInt(e, Args(e, i).v[0])); if (it != gServers.end()) { [it->second stop]; gServers.erase(it); } return nullptr; }
// publish(server, IOSurfaceRef, token, x, y, width, height) → the given part of the picture; false if nothing was published (then onPublished is not called)
static napi_value publish(napi_env e, napi_callback_info i) {
    @autoreleasepool {
        Args a(e, i); void *p; size_t n = 0; napi_value r; int token = toInt(e, a.v[2]);
        auto it = gServers.find(toInt(e, a.v[0]));
        napi_get_buffer_info(e, a.v[1], &p, &n);
        id<MTLTexture> t = it != gServers.end() && n == sizeof(IOSurfaceRef) ? wrap(*(IOSurfaceRef *)p, MTLTextureUsageShaderRead) : nil;
        NSRect part = NSMakeRect(toInt(e, a.v[3]), toInt(e, a.v[4]), toInt(e, a.v[5]), toInt(e, a.v[6]));
        if (t && !NSContainsRect(NSMakeRect(0, 0, t.width, t.height), part)) t = nil;
        if (t) {
            id<MTLCommandBuffer> cb = [gQueue commandBuffer];
            [it->second publishFrameTexture:t onCommandBuffer:cb imageRegion:part flipped:NO];
            [cb addCompletedHandler:^(id<MTLCommandBuffer>) { napi_call_threadsafe_function(gOnPublished, (void *)(intptr_t)token, napi_tsfn_nonblocking); }];
            [cb commit];
        }
        napi_get_boolean(e, t != nil, &r); return r;
    }
}
NAPI_MODULE_INIT() {
    const struct { const char *name; napi_callback fn; } f[] = { { "init", init }, { "servers", servers }, { "openSource", openSource }, { "closeSource", closeSource }, { "fetch", fetch },
        { "releaseFrame", releaseFrame }, { "openServer", openServer }, { "closeServer", closeServer }, { "publish", publish } };
    for (auto &x : f) { napi_value v; napi_create_function(env, x.name, NAPI_AUTO_LENGTH, x.fn, nullptr, &v); napi_set_named_property(env, exports, x.name, v); }
    return exports;
}
