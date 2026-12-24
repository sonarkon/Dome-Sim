// HOPE Dome Sim – Syphon bridge
// Created by Sonarkon – https://github.com/sonarkon/Dome-Sim – MIT License
//
// Connects Syphon (macOS) with the HOPE Dome Sim running in the browser:
//   • Syphon server  →  browser   (JPEG frames over WebSocket, slots 0–7)
//   • browser        →  Syphon    (raw BGRA frames over WebSocket, published as Syphon servers)
//   • OSC (UDP)      →  browser   (the packets as they are, only when switched on in the app)
//   • also serves index.html (http://localhost:8766)
//
// Syphon.framework is loaded at runtime (e.g. from an installed app such as Millumin);
// nothing is bundled. Binds to 127.0.0.1 only and accepts only localhost origins. (Exception: the OSC port listens to the
// local network if the user chooses so.)
// Syphon is © the Syphon contributors, BSD 2-clause licence: https://github.com/Syphon/Syphon-Framework
//
// Build:  ./build.sh      Run:  ./syphon-bridge [--port 8766] [--root ..] [--framework /path/Syphon.framework]

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <CoreImage/CoreImage.h>
#import <ImageIO/ImageIO.h>
#import <CommonCrypto/CommonDigest.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <arpa/inet.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <stdatomic.h>
#import <fcntl.h>
#import <unistd.h>
#import <pthread.h>

/* ───── Minimal declarations of the Syphon API (Syphon 5, Metal) ───── */
@protocol SYClient <NSObject>
- (instancetype)initWithServerDescription:(NSDictionary *)description device:(id<MTLDevice>)device
                                  options:(nullable NSDictionary *)options newFrameHandler:(nullable void (^)(id client))handler;
- (nullable id<MTLTexture>)newFrameImage;
- (void)stop;
@end
@protocol SYServer <NSObject>
- (nullable instancetype)initWithName:(nullable NSString *)name device:(id<MTLDevice>)device options:(nullable NSDictionary *)options;
- (void)publishFrameTexture:(id<MTLTexture>)texture onCommandBuffer:(id<MTLCommandBuffer>)commandBuffer
                imageRegion:(NSRect)region flipped:(BOOL)isFlipped;
- (void)stop;
@property (readonly) BOOL hasClients;
@property (readonly) NSDictionary *serverDescription;
@end
@protocol SYDirectoryClass <NSObject>
+ (id)sharedDirectory;
@end
@protocol SYDirectory <NSObject>
@property (readonly) NSArray *servers;
@end

static id<MTLDevice> gDevice;
static id<MTLCommandQueue> gQueue;
static CIContext *gCI, *gCIRaw;   // gCIRaw: without colour management, for pictures with alpha
static CGColorSpaceRef gSRGB;
static Class gClientClass, gServerClass;
static id<SYDirectory> gDirectory;
static NSString *gRoot;
static int gPort = 8766;
static dispatch_queue_t gEncodeQueue;
static NSMutableArray *gConns;
static NSData *gLastServerList;

/* ───── Connections ───── */
@class Conn, Sub;
// One Syphon client per server, shared by all layers (and browser tabs) that show it. Several clients of the same server
// do not work reliably: stopping one of them often cuts off the frames of the others.
@interface Source : NSObject
@property id<SYClient> client;
@property NSString *uuid;
@property NSMutableArray<Sub *> *subs;   // guarded by @synchronized(source)
@end
@implementation Source @end
static NSMutableDictionary<NSString *, Source *> *gSources;   // by server uuid, main thread only

// Subscription: a layer (slot) of a browser connection that receives a source
@interface Sub : NSObject
@property Source *source;
@property (weak) Conn *conn;
@property (atomic) BOOL stopped;
@property BOOL alpha;
@property int slot, maxWidth;
@property double minInterval;
@property double last;
@property int origW, origH;
@property BOOL busy, dirty;   // guarded by @synchronized(sub)
@end
@implementation Sub @end

@class OscPort;
@interface Conn : NSObject {
@public atomic_int oscPending;   // OSC packets waiting to be sent
}
@property OscPort *osc;
@property int fd;
@property (atomic) BOOL alive;
@property NSLock *sendLock;
@property dispatch_queue_t textQueue;
@property NSMutableDictionary<NSNumber *, Sub *> *subs;
@property NSMutableDictionary<NSNumber *, id<SYServer>> *outs;
@property NSMutableDictionary<NSNumber *, id<MTLTexture>> *outTex;
@end
@implementation Conn @end

static BOOL writeAll(int fd, const void *buf, size_t n) {
    const uint8_t *p = buf;
    while (n) { ssize_t w = send(fd, p, n, 0); if (w < 0 && errno == EINTR) continue; if (w <= 0) return NO; p += w; n -= w; }
    return YES;
}
static BOOL readAll(int fd, void *buf, size_t n) {
    uint8_t *p = buf;
    while (n) { ssize_t r = recv(fd, p, n, 0); if (r < 0 && errno == EINTR) continue; if (r <= 0) return NO; p += r; n -= r; }
    return YES;
}
// A failed or timed-out send ends the connection (a partly sent frame cannot be repaired); the browser reconnects.
static BOOL wsSend(Conn *c, int opcode, const void *data, size_t len) {
    if (!c.alive) return NO;
    uint8_t hdr[10]; size_t hl = 0;
    hdr[hl++] = 0x80 | opcode;
    if (len < 126) hdr[hl++] = (uint8_t)len;
    else if (len <= 0xFFFF) { hdr[hl++] = 126; hdr[hl++] = len >> 8; hdr[hl++] = len & 0xFF; }
    else { hdr[hl++] = 127; for (int i = 7; i >= 0; i--) hdr[hl++] = (uint8_t)((uint64_t)len >> (8 * i)); }
    [c.sendLock lock];
    BOOL ok = c.alive && writeAll(c.fd, hdr, hl) && (len == 0 || writeAll(c.fd, data, len));
    if (!ok && c.alive) { c.alive = NO; shutdown(c.fd, SHUT_RDWR); }
    [c.sendLock unlock];
    return ok;
}
// Text messages are sent from the main thread, which must never wait for a single browser that has stopped reading:
// each connection has its own queue for them.
static void sendText(Conn *c, NSData *j) {
    if (j) dispatch_async(c.textQueue, ^{ wsSend(c, 1, j.bytes, j.length); });
}
static void sendJSON(Conn *c, NSDictionary *d) {
    sendText(c, [NSJSONSerialization dataWithJSONObject:d options:0 error:nil]);
}

/* ───── Server list ───── */
static NSArray *currentServerList(void) {
    NSMutableSet *own = [NSMutableSet set];
    @synchronized (gConns) {
        for (Conn *c in gConns) for (id<SYServer> o in c.outs.allValues) { NSString *u = o.serverDescription[@"SyphonServerDescriptionUUIDKey"]; if (u) [own addObject:u]; }
    }
    NSMutableArray *list = [NSMutableArray array];
    for (NSDictionary *s in gDirectory.servers) {
        NSString *uuid = s[@"SyphonServerDescriptionUUIDKey"], *name = s[@"SyphonServerDescriptionNameKey"], *app = s[@"SyphonServerDescriptionAppNameKey"];
        if (![uuid isKindOfClass:NSString.class] || [own containsObject:uuid]) continue;
        [list addObject:@{ @"uuid": uuid, @"name": [name isKindOfClass:NSString.class] ? name : @"", @"app": [app isKindOfClass:NSString.class] ? app : @"" }];
    }
    return list;
}
static NSDictionary *descriptionForUUID(NSString *uuid) {
    for (NSDictionary *s in gDirectory.servers) if ([s[@"SyphonServerDescriptionUUIDKey"] isEqual:uuid]) return s;
    return nil;
}
static void broadcastServers(BOOL force) {
    NSData *j = [NSJSONSerialization dataWithJSONObject:@{ @"type": @"servers", @"servers": currentServerList() } options:NSJSONWritingSortedKeys error:nil];
    if (!force && [j isEqualToData:gLastServerList]) return;
    gLastServerList = j;
    NSArray *cs; @synchronized (gConns) { cs = [gConns copy]; }
    for (Conn *c in cs) sendText(c, j);
}

/* ───── Syphon → Browser ───── */
// Ends a subscription. The client is kept for a moment, because the same source is often needed again right away
// (changed settings, undo, project switch).
static void stopSub(Sub *s) {
    Source *src = s.source;
    s.stopped = YES;
    @synchronized (src) { [src.subs removeObject:s]; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (src.subs.count || gSources[src.uuid] != src) return;
        [src.client stop]; src.client = nil;
        [gSources removeObjectForKey:src.uuid];
    });
}
// JPEG has no alpha channel: the picture (top) and its alpha as grey values (bottom) are stacked in one JPEG. The gap
// between them continues the edge pixels and is aligned to JPEG blocks, so neither bleeds into the other.
// Total height = 2 * pad; the picture starts at the top edge, the alpha ends at the bottom edge, both *outH rows high.
static CIImage *stackAlpha(id<MTLTexture> tex, int maxWidth, int *outH) {
    CIImage *img = [CIImage imageWithMTLTexture:tex options:@{ kCIImageColorSpace: NSNull.null }];
    if (!img) return nil;
    double tw = tex.width, th = tex.height, k = MIN(1, 8174 / th);   // the stack must fit into a 16384 px texture
    if (maxWidth > 0) k = MIN(k, maxWidth / tw);
    int w = MAX(1, (int)lround(tw * k)), h = MAX(1, (int)lround(th * k)), pad = (h + 2 + 15) & ~15;
    CIImage *rgb = [img imageBySettingAlphaOneInExtent:img.extent];
    CIVector *a = [CIVector vectorWithX:0 Y:0 Z:0 W:1], *zero = [CIVector vectorWithX:0 Y:0 Z:0 W:0];
    CIImage *grey = [[img imageByClampingToExtent] imageByApplyingFilter:@"CIColorMatrix" withInputParameters:@{ @"inputRVector": a, @"inputGVector": a, @"inputBVector": a,
                                                                                    @"inputAVector": zero, @"inputBiasVector": a }];
    CGAffineTransform t = CGAffineTransformMakeScale(w / tw, h / th);
    rgb = [[rgb imageByClampingToExtent] imageByApplyingTransform:CGAffineTransformConcat(t, CGAffineTransformMakeTranslation(0, 2 * pad - h))];
    grey = [grey imageByApplyingTransform:t];
    *outH = h;
    return [[rgb imageByCroppingToRect:CGRectMake(0, pad, w, pad)] imageByCompositingOverImage:[grey imageByCroppingToRect:CGRectMake(0, 0, w, pad)]];
}
// Binary message: slot (1 byte), JPEG. With alpha: slot | 0x80, picture height (2 bytes, big endian), stacked JPEG.
static void encodeAndSend(Conn *c, Sub *sub) {
    @autoreleasepool {
        id<MTLTexture> tex = nil;
        if (!sub.stopped) @synchronized (sub.source) { tex = [sub.source.client newFrameImage]; }
        if (!tex || !c.alive) return;
        int w = (int)tex.width, h = (int)tex.height;
        if (w != sub.origW || h != sub.origH) {
            sub.origW = w; sub.origH = h;
            sendJSON(c, @{ @"type": @"info", @"slot": @(sub.slot), @"w": @(w), @"h": @(h) });
        }
        BOOL alpha = sub.alpha;   // may change while this frame is being encoded
        int ah = 0;
        CIImage *img = alpha ? stackAlpha(tex, sub.maxWidth, &ah)
                                 : [CIImage imageWithMTLTexture:tex options:@{ kCIImageColorSpace: (__bridge id)gSRGB }];
        if (!img) return;
        if (!alpha && sub.maxWidth > 0 && w > sub.maxWidth) {
            CGFloat k = (CGFloat)sub.maxWidth / w;
            img = [img imageByApplyingTransform:CGAffineTransformMakeScale(k, k)];
        }
        NSData *jpg = [(alpha ? gCIRaw : gCI) JPEGRepresentationOfImage:img colorSpace:gSRGB
                                             options:@{ (__bridge id)kCGImageDestinationLossyCompressionQuality: @0.82 }];
        if (!jpg || sub.stopped) return;
        NSMutableData *msg = [NSMutableData dataWithCapacity:jpg.length + 3];
        uint8_t head[3] = { (uint8_t)(sub.slot | (alpha ? 0x80 : 0)), (uint8_t)(ah >> 8), (uint8_t)ah };
        [msg appendBytes:head length:alpha ? 3 : 1];
        [msg appendData:jpg];
        wsSend(c, 2, msg.bytes, msg.length);
    }
}
// Sends the newest frame at the requested rate. A frame that arrives while the previous one is being encoded, or too
// early, is sent afterwards instead of being dropped – so the last frame of a source that stops is never missing.
static void scheduleEncode(Conn *c, Sub *s) {
    double delay;
    @synchronized (s) {
        if (s.busy || !s.dirty || s.stopped || !c.alive) return;
        s.busy = YES;
        delay = MAX(0, s.last + s.minInterval - CFAbsoluteTimeGetCurrent());
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), gEncodeQueue, ^{
        double now = CFAbsoluteTimeGetCurrent();
        s.last = now - s.last < 1.5 * s.minInterval ? s.last + s.minInterval : now;   // steady rhythm despite timer jitter
        @synchronized (s) { s.dirty = NO; }
        encodeAndSend(c, s);
        @synchronized (s) { s.busy = NO; }
        scheduleEncode(c, s);
    });
}
static void requestFrame(Sub *s) {
    Conn *c = s.conn;
    if (!c) return;
    @synchronized (s) { s.dirty = YES; }
    scheduleEncode(c, s);
}
static Source *sourceForUUID(NSString *uuid, NSDictionary *desc) {
    Source *src = gSources[uuid];
    if (src) return src;
    src = [Source new];
    src.uuid = uuid; src.subs = [NSMutableArray array];
    __weak Source *weakSrc = src;
    src.client = [(id<SYClient>)[gClientClass alloc] initWithServerDescription:desc device:gDevice options:nil newFrameHandler:^(id client) {
        Source *so = weakSrc;
        if (!so) return;
        NSArray<Sub *> *subs;
        @synchronized (so) { subs = [so.subs copy]; }
        for (Sub *s in subs) requestFrame(s);
    }];
    if (!src.client) return nil;
    if (!gSources) gSources = [NSMutableDictionary dictionary];
    return gSources[uuid] = src;
}
static void subscribe(Conn *c, int slot, NSString *uuid, int maxW, double fps, BOOL alpha) {
    Sub *sub = c.subs[@(slot)];
    NSDictionary *desc = descriptionForUUID(uuid);
    if (sub && !(desc && [sub.source.uuid isEqual:uuid])) { stopSub(sub); [c.subs removeObjectForKey:@(slot)]; sub = nil; }
    if (!desc) { sendJSON(c, @{ @"type": @"error", @"slot": @(slot), @"code": @"server_not_found", @"message": @"Syphon server not found" }); return; }
    if (!sub) {
        Source *src = sourceForUUID(uuid, desc);
        if (!src) { sendJSON(c, @{ @"type": @"error", @"slot": @(slot), @"code": @"client_failed", @"message": @"Client could not be created" }); return; }
        sub = [Sub new];
        sub.slot = slot; sub.conn = c; sub.source = src;
        c.subs[@(slot)] = sub;
        @synchronized (src) { [src.subs addObject:sub]; }
    }
    sub.alpha = alpha; sub.maxWidth = maxW; sub.minInterval = 1.0 / MAX(5.0, MIN(fps, 120.0));
    sub.origW = 0;   // announce the size (again)
    sendJSON(c, @{ @"type": @"subscribed", @"slot": @(slot) });
    requestFrame(sub);   // the current picture, also if the source is standing still
}

/* ───── Browser → Syphon ───── */
static void outStart(Conn *c, int oid, NSString *name) {
    id<SYServer> old = c.outs[@(oid)];
    if (old) { [old stop]; [c.outs removeObjectForKey:@(oid)]; [c.outTex removeObjectForKey:@(oid)]; }
    id<SYServer> sv = [(id<SYServer>)[gServerClass alloc] initWithName:name.length ? name : @"HOPE Dome Sim" device:gDevice options:nil];
    if (!sv) { sendJSON(c, @{ @"type": @"error", @"code": @"server_create_failed", @"message": @"Syphon server could not be created" }); return; }
    c.outs[@(oid)] = sv;
    sendJSON(c, @{ @"type": @"out", @"id": @(oid), @"active": @YES });
    broadcastServers(NO);
}
static void outStop(Conn *c, int oid) {
    id<SYServer> old = c.outs[@(oid)];
    if (old) { [old stop]; [c.outs removeObjectForKey:@(oid)]; [c.outTex removeObjectForKey:@(oid)]; }
    sendJSON(c, @{ @"type": @"out", @"id": @(oid), @"active": @NO });
}
// Frame: uint32 id, uint32 w, uint32 h (little endian), then w*h*4 bytes BGRA (first row = bottom of the picture, GL order)
static void outFrame(Conn *c, const uint8_t *data, size_t len) {
    if (len < 12) return;
    uint32_t oid, w, h; memcpy(&oid, data, 4); memcpy(&w, data + 4, 4); memcpy(&h, data + 8, 4);
    id<SYServer> sv = c.outs[@(oid)];
    if (!sv || w < 1 || h < 1 || w > 8192 || h > 8192 || len < 12 + (size_t)w * h * 4) return;
    @autoreleasepool {
        id<MTLTexture> tex = c.outTex[@(oid)];
        if (!tex || tex.width != w || tex.height != h) {
            MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
            d.usage = MTLTextureUsageShaderRead; d.storageMode = MTLStorageModeShared;
            tex = [gDevice newTextureWithDescriptor:d];
            if (!tex) return;
            c.outTex[@(oid)] = tex;
        }
        [tex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:data + 12 bytesPerRow:(NSUInteger)w * 4];
        id<MTLCommandBuffer> cb = [gQueue commandBuffer];
        [sv publishFrameTexture:tex onCommandBuffer:cb imageRegion:NSMakeRect(0, 0, w, h) flipped:NO];
        [cb commit];
        [cb waitUntilCompleted];   // the texture is reused: overwriting it while the GPU still copies would cause tearing
    }
}

/* ───── OSC → Browser ─────
   One UDP socket per port, shared by all browser tabs that use it. The packets are not interpreted here: they are
   passed on as binary messages (first byte 0x7F, then the packet) and decoded by the page. Main thread only. */
@interface OscPort : NSObject
@property int port;
@property BOOL net;
@property dispatch_source_t source;
@property dispatch_semaphore_t closed;
@property NSMutableArray<Conn *> *conns;   // guarded by @synchronized(conns)
@end
@implementation OscPort @end
static NSMutableArray<OscPort *> *gOsc;
static dispatch_queue_t gOscQueue;

static NSArray *localAddresses(void) {
    NSMutableArray *l = [NSMutableArray array]; struct ifaddrs *ifs = NULL;
    if (getifaddrs(&ifs) != 0) return l;
    for (struct ifaddrs *i = ifs; i; i = i->ifa_next) {
        if (!i->ifa_addr || i->ifa_addr->sa_family != AF_INET || !(i->ifa_flags & IFF_UP) || (i->ifa_flags & IFF_LOOPBACK)) continue;
        char b[INET_ADDRSTRLEN]; if (inet_ntop(AF_INET, &((struct sockaddr_in *)i->ifa_addr)->sin_addr, b, sizeof b)) [l addObject:@(b)];
    }
    freeifaddrs(ifs); return l;
}
static void oscStop(Conn *c) {
    OscPort *o = c.osc; if (!o) return;
    c.osc = nil;
    @synchronized (o.conns) { [o.conns removeObject:c]; if (o.conns.count) return; }
    [gOsc removeObject:o];
    dispatch_source_cancel(o.source);
    dispatch_semaphore_wait(o.closed, DISPATCH_TIME_FOREVER);   // the port must be free before it is opened again
}
static void oscStart(Conn *c, int port, BOOL net) {
    oscStop(c);
    OscPort *o = nil;
    for (OscPort *x in gOsc) if (x.port == port && x.net == net) o = x;
    if (!o) {
        int fd = port >= 1024 && port <= 65535 ? socket(AF_INET, SOCK_DGRAM, 0) : -1;
        struct sockaddr_in a = { .sin_len = sizeof a, .sin_family = AF_INET, .sin_port = htons(port), .sin_addr.s_addr = htonl(net ? INADDR_ANY : INADDR_LOOPBACK) };
        if (fd < 0 || bind(fd, (struct sockaddr *)&a, sizeof a) != 0) {
            if (fd >= 0) close(fd);
            sendJSON(c, @{ @"type": @"osc", @"active": @NO, @"port": @(port) }); return;
        }
        fcntl(fd, F_SETFL, O_NONBLOCK);
        o = [OscPort new]; o.port = port; o.net = net; o.conns = [NSMutableArray array]; o.closed = dispatch_semaphore_create(0);
        dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, fd, 0, gOscQueue);
        NSMutableArray<Conn *> *conns = o.conns; dispatch_semaphore_t closed = o.closed;
        dispatch_source_set_event_handler(src, ^{
            uint8_t b[8194]; b[0] = 0x7F; ssize_t n;
            while ((n = recv(fd, b + 1, sizeof b - 1, 0)) >= 0) {
                if (n < 4 || n > 8192) continue;
                NSData *d = [NSData dataWithBytes:b length:n + 1];
                NSArray *cs; @synchronized (conns) { cs = [conns copy]; }
                for (Conn *x in cs) {
                    if (atomic_fetch_add(&x->oscPending, 1) >= 2000) { atomic_fetch_sub(&x->oscPending, 1); continue; }   // the browser does not read
                    dispatch_async(x.textQueue, ^{ wsSend(x, 2, d.bytes, d.length); atomic_fetch_sub(&x->oscPending, 1); });
                }
            }
        });
        dispatch_source_set_cancel_handler(src, ^{ close(fd); dispatch_semaphore_signal(closed); });
        o.source = src; [gOsc addObject:o]; dispatch_resume(src);
    }
    @synchronized (o.conns) { [o.conns addObject:c]; }
    c.osc = o;
    sendJSON(c, @{ @"type": @"osc", @"active": @YES, @"port": @(port), @"addresses": net ? localAddresses() : @[@"127.0.0.1"] });
}

/* ───── WebSocket / HTTP ───── */
static NSString *str(id v) { return [v isKindOfClass:NSString.class] ? v : @""; }
static int num(id v) { return [v isKindOfClass:NSNumber.class] ? [v intValue] : 0; }
static void handleText(Conn *c, NSData *d) {
    NSDictionary *m = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    if (![m isKindOfClass:NSDictionary.class]) return;
    NSString *cmd = m[@"cmd"];
    dispatch_sync(dispatch_get_main_queue(), ^{   // the Syphon directory and objects are used on the main thread only
        if ([cmd isEqual:@"list"]) broadcastServers(YES);
        else if ([cmd isEqual:@"subscribe"]) subscribe(c, num(m[@"slot"]) & 7, str(m[@"uuid"]), num(m[@"maxWidth"]), num(m[@"fps"]) ?: 30, num(m[@"alpha"]) != 0);
        else if ([cmd isEqual:@"unsubscribe"]) { NSNumber *k = @(num(m[@"slot"]) & 7); Sub *s = c.subs[k]; if (s) { stopSub(s); [c.subs removeObjectForKey:k]; } }
        else if ([cmd isEqual:@"out_start"]) outStart(c, num(m[@"id"]), str(m[@"name"]));
        else if ([cmd isEqual:@"out_stop"]) outStop(c, num(m[@"id"]));
        else if ([cmd isEqual:@"osc_start"]) oscStart(c, num(m[@"port"]), num(m[@"net"]) != 0);
        else if ([cmd isEqual:@"osc_stop"]) oscStop(c);
    });
}
static NSString *mimeFor(NSString *p) {
    NSString *e = p.pathExtension.lowercaseString;
    NSDictionary *t = @{ @"html": @"text/html; charset=utf-8", @"js": @"text/javascript", @"css": @"text/css", @"json": @"application/json",
                         @"md": @"text/markdown; charset=utf-8", @"png": @"image/png", @"jpg": @"image/jpeg", @"svg": @"image/svg+xml" };
    return t[e] ?: @"application/octet-stream";
}
static void httpReply(int fd, int code, NSString *status, NSString *type, NSData *body) {
    NSString *h = [NSString stringWithFormat:@"HTTP/1.1 %d %@\r\nContent-Type: %@\r\nContent-Length: %lu\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n",
                   code, status, type, (unsigned long)body.length];
    NSData *hd = [h dataUsingEncoding:NSUTF8StringEncoding];
    writeAll(fd, hd.bytes, hd.length);
    if (body.length) writeAll(fd, body.bytes, body.length);
}
static NSString *originHostOK(NSString *origin) {
    if (!origin.length) return @"";
    NSURL *u = [NSURL URLWithString:origin];
    NSString *host = u.host.lowercaseString;
    return ([host isEqual:@"localhost"] || [host isEqual:@"127.0.0.1"] || [host isEqual:@"[::1]"] || [host isEqual:@"::1"]) ? @"" : nil;
}
// The Host header must name this computer. Otherwise a website could point its own domain at 127.0.0.1
// ("DNS rebinding") and read from the bridge.
static BOOL hostHeaderOK(NSString *host) {
    if (!host.length) return YES;
    return originHostOK([@"http://" stringByAppendingString:host]) != nil;
}
// Maps a URL path to a file inside the project folder; nil for anything outside and for hidden files (.git …)
static NSString *fileForPath(NSString *path) {
    NSString *rel = [path componentsSeparatedByString:@"?"].firstObject.stringByRemovingPercentEncoding;   // nil if malformed
    if (!rel || [rel containsString:@"/."]) return nil;
    if ([rel isEqual:@"/"]) rel = @"/index.html";
    NSString *full = [gRoot stringByAppendingPathComponent:rel].stringByResolvingSymlinksInPath;
    return [full hasPrefix:[gRoot stringByAppendingString:@"/"]] ? full : nil;
}
static void *connThread(void *arg) {
    @autoreleasepool {
        int fd = (int)(intptr_t)arg;
        int one = 1; setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
        struct timeval tv = { .tv_sec = 5 };   // never block for long on a browser that has stopped reading
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
        // Read the request
        NSMutableData *req = [NSMutableData data];
        uint8_t b;
        while (req.length < 16384) {
            if (recv(fd, &b, 1, 0) <= 0) { close(fd); return NULL; }
            [req appendBytes:&b length:1];
            if (req.length >= 4 && memcmp((const char *)req.bytes + req.length - 4, "\r\n\r\n", 4) == 0) break;
        }
        NSString *text = [[NSString alloc] initWithData:req encoding:NSUTF8StringEncoding];
        NSArray *lines = [text componentsSeparatedByString:@"\r\n"];
        NSArray *first = [lines.firstObject componentsSeparatedByString:@" "];
        if (first.count < 2) { close(fd); return NULL; }
        NSString *path = first[1];
        NSMutableDictionary *hdr = [NSMutableDictionary dictionary];
        for (NSString *l in lines) {
            NSRange r = [l rangeOfString:@":"];
            if (r.location != NSNotFound && r.location > 0) hdr[[l substringToIndex:r.location].lowercaseString] = [[l substringFromIndex:r.location + 1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        }
        if (!hostHeaderOK(hdr[@"host"])) { httpReply(fd, 403, @"Forbidden", @"text/plain", [NSData data]); close(fd); return NULL; }
        BOOL isWS = [[hdr[@"upgrade"] lowercaseString] isEqual:@"websocket"];
        if (!isWS) {   // static files
            if (![first[0] isEqual:@"GET"]) { httpReply(fd, 400, @"Bad Request", @"text/plain", [NSData data]); close(fd); return NULL; }
            NSString *file = fileForPath(path);
            NSData *body = file ? [NSData dataWithContentsOfFile:file] : nil;
            if (body) httpReply(fd, 200, @"OK", mimeFor(file), body); else httpReply(fd, 404, @"Not Found", @"text/plain", [@"404" dataUsingEncoding:NSUTF8StringEncoding]);
            close(fd); return NULL;
        }
        if (originHostOK(hdr[@"origin"]) == nil || !hdr[@"sec-websocket-key"]) { httpReply(fd, 403, @"Forbidden", @"text/plain", [NSData data]); close(fd); return NULL; }
        // Handshake
        NSString *key = [hdr[@"sec-websocket-key"] stringByAppendingString:@"258EAFA5-E914-47DA-95CA-C5AB0DC85B11"];
        NSData *kd = [key dataUsingEncoding:NSUTF8StringEncoding];
        uint8_t sha[CC_SHA1_DIGEST_LENGTH]; CC_SHA1(kd.bytes, (CC_LONG)kd.length, sha);
        NSString *acc = [[NSData dataWithBytes:sha length:sizeof sha] base64EncodedStringWithOptions:0];
        NSString *resp = [NSString stringWithFormat:@"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: %@\r\n\r\n", acc];
        NSData *rd = [resp dataUsingEncoding:NSUTF8StringEncoding];
        writeAll(fd, rd.bytes, rd.length);

        Conn *c = [Conn new];
        c.fd = fd; c.alive = YES; c.sendLock = [NSLock new]; c.textQueue = dispatch_queue_create("syphon.text", DISPATCH_QUEUE_SERIAL); c.subs = [NSMutableDictionary dictionary]; c.outs = [NSMutableDictionary dictionary]; c.outTex = [NSMutableDictionary dictionary];
        @synchronized (gConns) { [gConns addObject:c]; }
        dispatch_async(dispatch_get_main_queue(), ^{ broadcastServers(YES); });

        NSMutableData *msg = [NSMutableData data], *pl = [NSMutableData data]; int msgOp = 0;   // buffers are reused
        while (c.alive) {
            uint8_t h2[2];
            if (!readAll(fd, h2, 2)) break;
            int fin = h2[0] & 0x80, op = h2[0] & 0x0F, masked = h2[1] & 0x80;
            uint64_t len = h2[1] & 0x7F;
            if (len == 126) { uint8_t e[2]; if (!readAll(fd, e, 2)) break; len = (e[0] << 8) | e[1]; }
            else if (len == 127) { uint8_t e[8]; if (!readAll(fd, e, 8)) break; len = 0; for (int i = 0; i < 8; i++) len = (len << 8) | e[i]; }
            if (len > (160u << 20)) break;
            uint8_t mask[4] = {0};
            if (masked && !readAll(fd, mask, 4)) break;
            pl.length = (NSUInteger)len;
            if (len && !readAll(fd, pl.mutableBytes, (size_t)len)) break;
            if (masked) { uint8_t *p = pl.mutableBytes; for (uint64_t i = 0; i < len; i++) p[i] ^= mask[i & 3]; }
            if (op == 8) break;
            if (op == 9) { wsSend(c, 10, pl.bytes, pl.length); continue; }
            if (op == 10) continue;
            if (op == 1 || op == 2) { [msg setLength:0]; msgOp = op; }
            BOOL whole = fin && op != 0;   // usual case: one unfragmented message, no copy needed
            if (!whole) [msg appendData:pl];
            if (msg.length > (160u << 20)) break;
            if (fin) {
                @autoreleasepool {
                    NSData *full = whole ? pl : msg;
                    if (msgOp == 1) handleText(c, full);
                    else outFrame(c, full.bytes, full.length);
                }
                [msg setLength:0];
            }
        }
        c.alive = NO;
        @synchronized (gConns) { [gConns removeObject:c]; }
        dispatch_sync(dispatch_get_main_queue(), ^{
            for (Sub *s in c.subs.allValues) stopSub(s);
            [c.subs removeAllObjects];
            for (id<SYServer> o in c.outs.allValues) [o stop];
            [c.outs removeAllObjects];
            oscStop(c);
        });
        shutdown(fd, SHUT_RDWR);   // releases a send that is still blocked …
        [c.sendLock lock]; close(fd); [c.sendLock unlock];   // … and no other thread may write to a closed (reused) descriptor
    }
    return NULL;
}
static void *acceptThread(void *arg) {
    int srv = (int)(intptr_t)arg;
    for (;;) {
        int fd = accept(srv, NULL, NULL);
        if (fd < 0) { usleep(50000); continue; }
        pthread_t t; pthread_attr_t a; pthread_attr_init(&a); pthread_attr_setdetachstate(&a, PTHREAD_CREATE_DETACHED);
        pthread_create(&t, &a, connThread, (void *)(intptr_t)fd);
    }
    return NULL;
}

/* ───── Start ───── */
static NSString *findFramework(NSString *explicit) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray *cands = [NSMutableArray array];
    if (explicit) [cands addObject:explicit];
    NSString *env = NSProcessInfo.processInfo.environment[@"SYPHON_FRAMEWORK"]; if (env) [cands addObject:env];
    [cands addObject:[[NSBundle mainBundle].executablePath.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"Syphon.framework"]];
    [cands addObject:@"/Library/Frameworks/Syphon.framework"];
    [cands addObject:[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Frameworks/Syphon.framework"]];
    for (NSString *dir in @[@"/Applications", [NSHomeDirectory() stringByAppendingPathComponent:@"Applications"]])
        for (NSString *app in [fm contentsOfDirectoryAtPath:dir error:nil])
            if ([app hasSuffix:@".app"]) [cands addObject:[NSString stringWithFormat:@"%@/%@/Contents/Frameworks/Syphon.framework", dir, app]];
    for (NSString *p in cands) if ([fm fileExistsAtPath:p]) {
        NSBundle *b = [NSBundle bundleWithPath:p];
        if (b && [b load] && NSClassFromString(@"SyphonMetalClient") && NSClassFromString(@"SyphonMetalServer") && NSClassFromString(@"SyphonServerDirectory")) return p;
    }
    return nil;
}
int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSString *fw = nil;
        gRoot = nil;
        for (int i = 1; i < argc; i++) {
            if (!strcmp(argv[i], "--port") && i + 1 < argc) gPort = atoi(argv[++i]);
            else if (!strcmp(argv[i], "--root") && i + 1 < argc) gRoot = [NSString stringWithUTF8String:argv[++i]];
            else if (!strcmp(argv[i], "--framework") && i + 1 < argc) fw = [NSString stringWithUTF8String:argv[++i]];
        }
        if (!gRoot) gRoot = [NSBundle mainBundle].executablePath.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
        gRoot = [NSURL fileURLWithPath:gRoot].path.stringByResolvingSymlinksInPath;   // absolute, for the check in fileForPath()
        setvbuf(stdout, NULL, _IOLBF, 0);

        NSString *used = findFramework(fw);
        if (!used) {
            fprintf(stderr, "No Syphon.framework found.\n"
                    "Put one next to this program, set SYPHON_FRAMEWORK=/path/Syphon.framework,\n"
                    "or install an app that ships it (e.g. Millumin, Resolume, VDMX).\n");
            return 1;
        }
        gClientClass = NSClassFromString(@"SyphonMetalClient");
        gServerClass = NSClassFromString(@"SyphonMetalServer");
        gDevice = MTLCreateSystemDefaultDevice();
        if (!gDevice) { fprintf(stderr, "No Metal device.\n"); return 1; }
        gQueue = [gDevice newCommandQueue];
        gCI = [CIContext contextWithMTLDevice:gDevice];
        gCIRaw = [CIContext contextWithMTLDevice:gDevice options:@{ kCIContextWorkingColorSpace: NSNull.null }];
        gSRGB = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        gEncodeQueue = dispatch_queue_create("syphon.encode", DISPATCH_QUEUE_CONCURRENT);
        gConns = [NSMutableArray array];
        gOsc = [NSMutableArray array]; gOscQueue = dispatch_queue_create("osc", DISPATCH_QUEUE_SERIAL);
        gDirectory = [(Class<SYDirectoryClass>)NSClassFromString(@"SyphonServerDirectory") sharedDirectory];

        int srv = socket(AF_INET, SOCK_STREAM, 0);
        int one = 1; setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
        struct sockaddr_in a = { .sin_len = sizeof a, .sin_family = AF_INET, .sin_port = htons(gPort), .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
        if (bind(srv, (struct sockaddr *)&a, sizeof a) != 0 || listen(srv, 16) != 0) { perror("bind/listen"); return 1; }
        pthread_t t; pthread_attr_t at; pthread_attr_init(&at); pthread_attr_setdetachstate(&at, PTHREAD_CREATE_DETACHED);
        pthread_create(&t, &at, acceptThread, (void *)(intptr_t)srv);

        printf("HOPE Dome Sim – Syphon bridge running.\n  Framework: %s\n  Page:      http://localhost:%d\n  Folder:    %s\n", used.UTF8String, gPort, gRoot.UTF8String);
        // Keep macOS from throttling the bridge (App Nap) while it runs in the background
        static id activity;   // static: the activity ends when the object is released
        activity = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep | NSActivityLatencyCritical reason:@"Syphon bridge"];
        (void)activity;
        [NSTimer scheduledTimerWithTimeInterval:0.8 repeats:YES block:^(NSTimer *tm) { broadcastServers(NO); }];
        [[NSRunLoop mainRunLoop] run];
    }
    return 0;
}
