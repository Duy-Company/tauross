// CoreDevice media negotiation and queue hookup adapted from ipb (MIT).
// HID message format based on iphone-use (MIT). See DEPENDENCIES.md.
// Keep all private symbols and the AVConference hook in this single-device process.
#import <CoreImage/CoreImage.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#include <arpa/inet.h>
#include <dlfcn.h>
#include <errno.h>
#include <net/if.h>
#include <netinet/in.h>
#import <objc/runtime.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
#include <uuid/uuid.h>
#include <xpc/xpc.h>

#define LOGE(...)                                                                                            \
    do {                                                                                                     \
        fprintf(stderr, "Tauross iOS: " __VA_ARGS__);                                                        \
        fprintf(stderr, "\n");                                                                               \
    } while (0)
#define DIE(code, ...)                                                                                       \
    do {                                                                                                     \
        LOGE(__VA_ARGS__);                                                                                   \
        return (code);                                                                                       \
    } while (0)

extern void _coredevice_xpc_add_bundle(NSBundle *);
extern void _coredevice_xpc_init_services(void);
typedef void *xrc_t;
extern xrc_t xpc_remote_connection_create_with_connected_fd(int, dispatch_queue_t, uint64_t, uint64_t);
extern void xpc_remote_connection_set_event_handler(xrc_t, xpc_handler_t);
extern void xpc_remote_connection_activate(xrc_t);
extern xpc_object_t xpc_remote_connection_send_message_with_reply_sync(xrc_t, xpc_object_t);

@interface AVCMediaStreamNegotiator : NSObject
- (instancetype)initWithMode:(long)mode options:(NSDictionary *)o error:(NSError **)e;
- (BOOL)createOffer;
- (NSData *)offer;
- (BOOL)setAnswer:(NSData *)a withError:(NSError **)e;
- (id)generateMediaStreamConfigurationWithError:(NSError **)e;
- (id)generateMediaStreamInitOptionsWithError:(NSError **)e;
@end
@interface AVCVideoStream : NSObject
- (instancetype)initWithNetworkSockets:(id)socks options:(id)opts error:(NSError **)e;
- (BOOL)configure:(id)cfg error:(NSError **)e;
- (void)setDelegate:(id)d;
- (void)start;
@end
@interface VCImageQueue : NSObject
- (long long)streamToken;
- (id)streamOutput;
- (void)setStreamOutput:(id)o;
@end
@interface VCStreamOutput : NSObject
- (instancetype)initWithStreamToken:(long long)t
                    clientProcessID:(int)pid
                           delegate:(id)d
                      delegateQueue:(dispatch_queue_t)q;
@end

static NSString *coreDeviceVersion;
static xpc_object_t action_env(const char *action, const char *dev, xpc_object_t input) {
    uuid_t u;
    uuid_generate(u);
    char us[37];
    uuid_unparse_upper(u, us);
    xpc_object_t m = xpc_dictionary_create_empty();
    xpc_dictionary_set_string(m, "CoreDevice.actionIdentifier", action);
    xpc_dictionary_set_string(m, "CoreDevice.deviceIdentifier", dev);
    xpc_dictionary_set_string(m, "CoreDevice.invocationIdentifier", us);
    xpc_object_t ver = xpc_dictionary_create_empty();
    xpc_object_t comps = xpc_array_create_empty();
    NSArray<NSString *> *parts = [coreDeviceVersion componentsSeparatedByString:@"."];
    for (NSString *part in parts)
        xpc_array_append_value(comps, xpc_uint64_create(part.integerValue));
    xpc_dictionary_set_value(ver, "components", comps);
    xpc_dictionary_set_int64(ver, "originalComponentsCount", parts.count);
    xpc_dictionary_set_string(ver, "stringValue", coreDeviceVersion.UTF8String);
    xpc_dictionary_set_value(m, "CoreDevice.coreDeviceVersion", ver);
    xpc_dictionary_set_int64(m, "CoreDevice.CoreDeviceDDIProtocolVersion", 1);
    xpc_dictionary_set_value(m, "CoreDevice.input", input);
    return m;
}

extern void xpc_remote_connection_send_message(xrc_t, xpc_object_t);
static const char *touchFeature = "com.apple.coredevice.feature.remote.universalhidservice";
static const char *buttonFeature = "com.apple.coredevice.feature.remote.hid.button";

// Reserve exit 10 for a confirmed lock so the app can wait without treating
// a missing service, bad pairing or connection error as a locked phone.
static void checkForLock(xpc_object_t reply) {
    xpc_object_t error = xpc_dictionary_get_dictionary(reply, "CoreDevice.error");
    if (!error) return;
    const char *domain = xpc_dictionary_get_string(error, "domain");
    int64_t code = xpc_dictionary_get_int64(error, "code");
    if (domain && ((!strcmp(domain, "com.apple.dt.CoreDeviceError") && code == 10003) ||
                   (!strcmp(domain, "com.apple.dt.RemotePairingError") && code == 1016)))
        _Exit(10);
}

static xrc_t openService(const char *dev, const char *feature) {
    dispatch_queue_t q = dispatch_queue_create("com.tauross.device", DISPATCH_QUEUE_SERIAL);
    xpc_connection_t c = xpc_connection_create("com.apple.CoreDevice.CoreDeviceService", q);
    xpc_connection_set_event_handler(c, ^(xpc_object_t event){
                                     });
    xpc_connection_resume(c);
    xpc_object_t request = xpc_dictionary_create_empty();
    xpc_dictionary_set_string(request, "featureIdentifier", feature);
    xpc_object_t reply = xpc_connection_send_message_with_reply_sync(
        c, action_env("com.apple.coredevice.action.createservicesocket", dev, request));
    xpc_connection_cancel(c);
    if (!reply || xpc_get_type(reply) != XPC_TYPE_DICTIONARY)
        return NULL;
    checkForLock(reply);
    xpc_object_t output = xpc_dictionary_get_dictionary(reply, "CoreDevice.output");
    if (!output)
        return NULL;
    int fd = xpc_dictionary_dup_fd(output, "fileDescriptor");
    if (fd < 0)
        return NULL;
    xrc_t remote = xpc_remote_connection_create_with_connected_fd(
        fd, q, xpc_dictionary_get_uint64(output, "remoteXPCVersionFlags"), 0);
    if (!remote)
        return NULL;
    xpc_remote_connection_set_event_handler(remote, ^(xpc_object_t event) {
      if (event && xpc_get_type(event) == XPC_TYPE_ERROR) {
          LOGE("Disconnected from %s", feature);
          _Exit(6);
      }
    });
    xpc_remote_connection_activate(remote);
    return remote;
}

static void sendInput(xrc_t remote, const char *feature, const char *type, xpc_object_t payload) {
    xpc_object_t message = xpc_dictionary_create_empty();
    xpc_dictionary_set_string(message, "featureIdentifier", feature);
    xpc_dictionary_set_string(message, "messageType", type);
    xpc_dictionary_set_value(message, "payload", payload);
    xpc_remote_connection_send_message(remote, message);
}

// stdin carries one length byte followed by a touch, pointer or keyboard report or a Home state.
// The parent never exposes a server or accepts input from other applications.
static void readInput(const char *dev, xrc_t hid) {
    xrc_t button = NULL;
    uint8_t report[58];
    int size;
    while ((size = getchar()) != EOF) {
        @autoreleasepool {
            if (size != 58 && size != 39 && size != 19 && size != 1)
                _Exit(2);
            if (fread(report, 1, size, stdin) != size)
                break;
            xpc_object_t payload = xpc_dictionary_create_empty();
            if (size == 1) {
                if (!button)
                    button = openService(dev, buttonFeature);
                if (!button) {
                    LOGE("Home control unavailable");
                    _Exit(3);
                }
                xpc_dictionary_set_uint64(payload, "state", report[0]);
                xpc_dictionary_set_uint64(payload, "usagePage", 12);
                xpc_dictionary_set_uint64(payload, "usageCode", 64);
                sendInput(button, buttonFeature, "IndigoButtonEvent", payload);
            } else {
                xpc_object_t send = xpc_dictionary_create_empty();
                xpc_dictionary_set_data(send, "_0", report, size);
                // UniversalHID services for the primary touch, pointer and keyboard.
                uint64_t service = size == 58 ? 0x101 : (size == 19 ? 0x501 : 0x200);
                xpc_dictionary_set_uint64(send, "_1", service);
                xpc_dictionary_set_value(payload, "send", send);
                sendInput(hid, touchFeature, "Request", payload);
            }
        }
    }
    _Exit(0);
}

static dispatch_queue_t gDelegateQueue;
static CIContext *context;
static CGSize nativeSize;
static dispatch_queue_t outputQueue;

@interface InProcSink : NSObject
@end
@implementation InProcSink {
    CIImage *pending;
    BOOL writing;
    CMTime newest;
}
- (void)didReceiveSampleBuffer:(CMSampleBufferRef)sample {
    CVPixelBufferRef frame = sample ? CMSampleBufferGetImageBuffer(sample) : NULL;
    if (!frame)
        return;
    CMTime timestamp = CMSampleBufferGetPresentationTimeStamp(sample);
    // Keep only the latest pending frame, including the last frame before the screen goes idle.
    @synchronized(self) {
        if (CMTIME_IS_NUMERIC(timestamp) && CMTIME_IS_NUMERIC(newest) &&
            CMTimeCompare(timestamp, newest) <= 0)
            return;
        newest = timestamp;
        pending = [CIImage imageWithCVPixelBuffer:frame];
        if (writing)
            return;
        writing = YES;
    }
    dispatch_async(outputQueue, ^{
      while (true)
          @autoreleasepool {
              CIImage *image;
              @synchronized(self) {
                  image = self->pending;
                  self->pending = nil;
                  if (!image) {
                      self->writing = NO;
                      return;
                  }
              }
              CGSize size = image.extent.size;
              CGSize crop = nativeSize;
              if ((size.width > size.height) != (crop.width > crop.height))
                  crop = CGSizeMake(crop.height, crop.width);
              if (crop.width <= size.width && crop.height <= size.height && crop.width >= 0.92 * size.width &&
                  crop.height >= 0.92 * size.height)
                  image = [image imageByCroppingToRect:CGRectMake(0, size.height - crop.height, crop.width,
                                                                  crop.height)];
              CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
              NSData *jpeg = [context JPEGRepresentationOfImage:image colorSpace:rgb options:@{}];
              CGColorSpaceRelease(rgb);
              uint32_t length = htonl((uint32_t)jpeg.length);
              if (!jpeg.length || fwrite(&length, 1, 4, stdout) != 4 ||
                  fwrite(jpeg.bytes, 1, jpeg.length, stdout) != jpeg.length || fflush(stdout))
                  _Exit(8);
          }
    });
}
- (void)streamOutput:(id)output didReceiveSampleBuffer:(CMSampleBufferRef)sample {
    [self didReceiveSampleBuffer:sample];
}
@end
static IMP gOrigIQStart;
static void swz_iq_start(id self, SEL _cmd) {
    if (![(VCImageQueue *)self streamOutput]) {
        Class SO = objc_getClass("VCStreamOutput");
        if (SO) {
            static InProcSink *sink;
            if (!sink)
                sink = [InProcSink new];
            id so = [[SO alloc] initWithStreamToken:[(VCImageQueue *)self streamToken]
                                    clientProcessID:getpid()
                                           delegate:sink
                                      delegateQueue:gDelegateQueue];
            if (so)
                [(VCImageQueue *)self setStreamOutput:so];
        }
    }
    ((void (*)(id, SEL))gOrigIQStart)(self, _cmd);
}
static void installInProcessSink(void) {
    Class C = objc_getClass("VCImageQueue");
    if (!C) {
        LOGE("no VCImageQueue class");
        return;
    }
    Method m = class_getInstanceMethod(C, sel_registerName("start"));
    if (m) {
        gOrigIQStart = method_getImplementation(m);
        method_setImplementation(m, (IMP)swz_iq_start);
    }
}

@interface FrameSink : NSObject
@end
@implementation FrameSink
- (void)stream:(id)stream didStart:(BOOL)ok error:(NSError *)error {
    if (!ok) {
        LOGE("Unable to start video");
        _Exit(6);
    }
}
- (void)streamDidStop:(id)stream {
    _Exit(6);
}
- (void)vcMediaStreamDidStop:(id)stream {
    _Exit(6);
}
- (void)streamDidServerDie:(id)stream {
    _Exit(6);
}
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        BOOL check = argc == 2 && !strcmp(argv[1], "--check");
        if (!check && argc != 7)
            return 2;
        if (!dlopen("/Library/Developer/PrivateFrameworks/CoreDevice.framework/Versions/A/CoreDevice",
                    RTLD_NOW))
            DIE(2, "CoreDevice dlopen: %s", dlerror());
        if (!dlopen("/System/Library/PrivateFrameworks/AVConference.framework/Versions/A/AVConference",
                    RTLD_NOW))
            DIE(2, "AVConference dlopen: %s", dlerror());
        NSBundle *bundle =
            [NSBundle bundleWithPath:@"/Library/Developer/PrivateFrameworks/CoreDevice.framework"];
        coreDeviceVersion = [bundle objectForInfoDictionaryKey:@"CFBundleVersion"];
        if (!coreDeviceVersion.length)
            DIE(2, "Unable to read the CoreDevice version");
        const char *symbols[] = {"_coredevice_xpc_add_bundle",
                                 "_coredevice_xpc_init_services",
                                 "xpc_remote_connection_create_with_connected_fd",
                                 "xpc_remote_connection_set_event_handler",
                                 "xpc_remote_connection_activate",
                                 "xpc_remote_connection_send_message",
                                 "xpc_remote_connection_send_message_with_reply_sync"};
        for (size_t i = 0; i < sizeof(symbols) / sizeof(*symbols); i++) {
            if (!dlsym(RTLD_DEFAULT, symbols[i]))
                DIE(2, "Missing symbol %s", symbols[i]);
        }
        if (!objc_getClass("AVCMediaStreamNegotiator") || !objc_getClass("AVCVideoStream") ||
            !objc_getClass("VCStreamOutput") ||
            !class_getInstanceMethod(objc_getClass("VCImageQueue"), sel_registerName("start")))
            DIE(2, "Missing AVConference screen sharing support");
        // Offline smoke check stops before initializing services or connecting to a device.
        if (check) {
            printf("CoreDevice %s and AVConference symbols available\n", coreDeviceVersion.UTF8String);
            return 0;
        }
        const char *dev = argv[1], *utun = argv[2], *rxip = argv[3], *txip = argv[4];
        nativeSize = CGSizeMake(atoi(argv[5]), atoi(argv[6]));
        _coredevice_xpc_add_bundle(bundle);
        _coredevice_xpc_init_services();

        NSString *sessID = [[NSUUID UUID] UUIDString];
        Class N = objc_getClass("AVCMediaStreamNegotiator");
        if (!N)
            DIE(2, "no AVCMediaStreamNegotiator");
        NSError *e = nil;
        id neg = [[N alloc] initWithMode:5 options:@{} error:&e]; // 5 = CoreDeviceScreenSharing
        if (!neg)
            DIE(2, "negotiator init: %s", e.description.UTF8String);
        if (![neg createOffer])
            DIE(2, "createOffer failed");
        NSData *offer = [neg offer];
        if (!offer.length)
            DIE(2, "empty offer");

        xrc_t rc = openService(dev, "com.apple.coredevice.feature.startmediastream");
        if (!rc)
            DIE(3, "Screen sharing unavailable. Unlock the device and check Developer Mode.");
        int rtp = socket(AF_INET6, SOCK_DGRAM, 0);
        if (rtp < 0)
            DIE(3, "socket: %s", strerror(errno));
        int one = 1;
        setsockopt(rtp, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
        setsockopt(rtp, SOL_SOCKET, SO_REUSEPORT, &one, sizeof one);
        struct sockaddr_in6 la;
        memset(&la, 0, sizeof la);
        la.sin6_len = sizeof la;
        la.sin6_family = AF_INET6;
        if (inet_pton(AF_INET6, rxip, &la.sin6_addr) != 1)
            DIE(2, "bad host IP %s", rxip);
        la.sin6_scope_id = if_nametoindex(utun);
        if (!la.sin6_scope_id)
            DIE(4, "no tunnel interface %s (is the device connected?)", utun);
        if (bind(rtp, (struct sockaddr *)&la, sizeof la) != 0)
            DIE(4, "bind [%s%%%s]: %s", rxip, utun, strerror(errno));
        socklen_t sl = sizeof la;
        if (getsockname(rtp, (struct sockaddr *)&la, &sl) != 0)
            DIE(3, "getsockname: %s", strerror(errno));
        uint16_t rxport = ntohs(la.sin6_port);
        if (!rxport)
            DIE(3, "no bound port");

        xpc_object_t in = xpc_dictionary_create_empty();
        xpc_dictionary_set_string(in, "receiverIP", rxip);
        xpc_dictionary_set_uint64(in, "receiverPort", rxport);
        xpc_dictionary_set_string(in, "senderIP", txip);
        xpc_dictionary_set_uint64(in, "senderPort", 51000);
        xpc_dictionary_set_uint64(in, "timeout", 30);
        xpc_dictionary_set_string(in, "type", "video");
        xpc_dictionary_set_string(in, "direction", "output");
        xpc_dictionary_set_data(in, "negotiatorOffer", offer.bytes, offer.length);
        xpc_dictionary_set_uint64(in, "clientSupportedFeatures", 972);
        xpc_object_t opts = xpc_dictionary_create_empty();
        uuid_t sessUU;
        uuid_parse(sessID.UTF8String, sessUU);
        xpc_object_t cvUUID = xpc_dictionary_create_empty();
        xpc_dictionary_set_uuid(cvUUID, "uuid", sessUU);
        xpc_dictionary_set_value(opts, "avcMediaStreamOptionClientSessionID", cvUUID);
        xpc_dictionary_set_value(in, "options", opts);

        xpc_object_t srep = xpc_remote_connection_send_message_with_reply_sync(
            rc, action_env("com.apple.coredevice.action.mediastreamstart", dev, in));
        if (!srep || xpc_get_type(srep) != XPC_TYPE_DICTIONARY)
            DIE(5, "mediastreamstart: null reply");
        checkForLock(srep);
        xpc_object_t serr = xpc_dictionary_get_dictionary(srep, "CoreDevice.error");
        if (serr) {
            int64_t code = xpc_dictionary_get_int64(serr, "code");
            const char *dom = xpc_dictionary_get_string(serr, "domain");
            DIE(5, "device rejected mediastreamstart: %s %lld", dom ? dom : "?", (long long)code);
        }
        xpc_object_t so = xpc_dictionary_get_dictionary(srep, "CoreDevice.output");
        if (!so)
            DIE(5, "mediastreamstart: no output");
        size_t alen = 0;
        const void *ans = xpc_dictionary_get_data(so, "negotiatorAnswer", &alen);
        if (!ans)
            ans = xpc_dictionary_get_data(so, "answer", &alen);
        if (!ans)
            DIE(5, "no negotiator answer from device");
        NSError *ae = nil;
        if (![neg setAnswer:[NSData dataWithBytes:ans length:alen] withError:&ae])
            DIE(5, "setAnswer: %s", ae ? ae.description.UTF8String : "?");
        id cfg = [neg generateMediaStreamConfigurationWithError:&ae];
        if (!cfg)
            DIE(5, "generateConfiguration: %s", ae ? ae.description.UTF8String : "?");
        id initOpts = [neg generateMediaStreamInitOptionsWithError:&ae];
        if (!initOpts)
            DIE(5, "generateInitOptions: %s", ae ? ae.description.UTF8String : "?");

        // learn the device's RTP source (MSG_PEEK, do not consume) and connect the socket to it
        struct timeval ptv = {8, 0};
        setsockopt(rtp, SOL_SOCKET, SO_RCVTIMEO, &ptv, sizeof ptv);
        uint8_t pk[4];
        struct sockaddr_in6 peer;
        socklen_t pl = sizeof peer;
        ssize_t pn = recvfrom(rtp, pk, sizeof pk, MSG_PEEK, (struct sockaddr *)&peer, &pl);
        if (pn <= 0)
            DIE(6, "no RTP from device within 8s (peek: %s)", strerror(errno));
        if (connect(rtp, (struct sockaddr *)&peer, sizeof peer) != 0)
            DIE(6, "connect to RTP peer: %s", strerror(errno));

        NSMutableDictionary *o2 = [NSMutableDictionary dictionary];
        if ([initOpts isKindOfClass:[NSDictionary class]])
            [o2 addEntriesFromDictionary:initOpts];
        o2[@"avcMediaStreamOptionRunInProcess"] = @YES; // default: decode in-process (no entitlement)
        o2[@"avcMediaStreamOptionClientName"] = @"CoreDeviceScreenSharing";
        o2[@"avcMediaStreamOptionClientSessionID"] = [[NSUUID alloc] initWithUUIDString:sessID];
        xpc_object_t socks = xpc_dictionary_create_empty();
        xpc_dictionary_set_fd(socks, "avcKeySharedSocket", rtp);
        context = [CIContext contextWithOptions:nil];
        outputQueue = dispatch_queue_create("com.tauross.output", DISPATCH_QUEUE_SERIAL);
        gDelegateQueue = dispatch_queue_create("com.tauross.frames", DISPATCH_QUEUE_SERIAL);
        installInProcessSink();
        Class VS = objc_getClass("AVCVideoStream");
        if (!VS)
            DIE(6, "no AVCVideoStream class");
        NSError *se = nil;
        __attribute__((objc_precise_lifetime)) AVCVideoStream *vs =
            [[VS alloc] initWithNetworkSockets:(id)socks options:o2 error:&se];
        if (!vs)
            DIE(6, "AVCVideoStream init: %s", se ? se.description.UTF8String : "?");
        __attribute__((objc_precise_lifetime)) FrameSink *sink = [FrameSink new];
        [vs setDelegate:sink];
        NSError *ce = nil;
        if (![vs configure:cfg error:&ce])
            DIE(6, "configure: %s", ce ? ce.description.UTF8String : "?");
        [vs start];
        xrc_t hid = openService(dev, touchFeature);
        if (!hid)
            DIE(3, "Touch control unavailable. Check pairing and Developer Mode.");
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
          readInput(dev, hid);
        });
        while (true)
            @autoreleasepool {
                [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.25]];
            }
    }
}
