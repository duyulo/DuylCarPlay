#import "DirectAccessoryTransport.h"
#import <TargetConditionals.h>
#import <objc/message.h>
#import <string.h>

@interface DirectAccessoryTransport ()
@property(nonatomic, strong) id client;
@property(nonatomic, copy) NSString *connection;
@property(nonatomic, copy) NSString *endpoint;
@property(nonatomic, strong) NSUUID *generation;
@end

@implementation DirectAccessoryTransport
static BOOL Failed(NSError **error, NSString *message) {
    if (error) *error = [NSError errorWithDomain:@"TDSCarKit.DirectTransport" code:1
                                      userInfo:@{NSLocalizedDescriptionKey:message}];
    return NO;
}
static BOOL HasMethod(id object, NSString *name, NSUInteger arguments) {
    SEL selector = NSSelectorFromString(name);
    return [object respondsToSelector:selector] &&
           [object methodSignatureForSelector:selector].numberOfArguments == arguments + 2;
}
// 1.6.6 crash fix: arity alone is not enough for guessed private
// signatures — passing an NSInteger where the framework expects an
// object (or vice versa) corrupts/crashes inside CoreAccessories,
// surfacing later on the identification send (2026-12-15 log: crash
// right after idps_tx, before "发送 iAP2 消息 0x1D01", only after
// matrix combo #3 wrote duylDiagOXPlugin=1). Check the argument type
// encoding before calling; skip + log on mismatch, never guess.
static const char *ArgType(id object, NSString *name, NSUInteger index) {
    SEL selector = NSSelectorFromString(name);
    if (![object respondsToSelector:selector]) return NULL;
    NSMethodSignature *sig = [object methodSignatureForSelector:selector];
    if (index + 2 >= sig.numberOfArguments) return NULL;
    return [sig getArgumentTypeAtIndex:index + 2];
}
static BOOL ArgIsObject(id object, NSString *name, NSUInteger index) {
    const char *t = ArgType(object, name, index);
    return t && t[0] == '@';
}
static BOOL ArgIsInteger(id object, NSString *name, NSUInteger index) {
    const char *t = ArgType(object, name, index);
    return t && strchr("qQiIsScCB", t[0]) != NULL;
}
- (BOOL)startWithIdentifier:(NSString *)identifier transportType:(NSUInteger)transportType error:(NSError **)error {
    [self stop];
    if (transportType != 2 && transportType != 8) return Failed(error, @"不支持的本机传输类型。");
#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
    return Failed(error, @"This transport test requires a physical iPhone; Catalyst and Simulator are not supported.");
#else
    @try {
        Class cls = NSClassFromString(@"ACCTransportClient");
        if (!cls) {
            [[NSBundle bundleWithPath:@"/System/Library/PrivateFrameworks/CoreAccessories.framework"] load];
            cls = NSClassFromString(@"ACCTransportClient");
        }
        if (!cls || !HasMethod(cls, @"sharedClient", 0))
            return Failed(error, @"CoreAccessories ACCTransportClient is unavailable on this iOS build.");
        self.client = ((id (*)(id, SEL))objc_msgSend)(cls, NSSelectorFromString(@"sharedClient"));
        NSString *create = @"createConnectionWithType:andIdentifier:";
        NSString *endpoint = @"createEndpointWithTransportType:andProtocol:andIdentifier:andDataOutHandler:forConnectionWithUUID:publishConnection:";
        if (!HasMethod(self.client, create, 2) || !HasMethod(self.client, endpoint, 6) ||
            !HasMethod(self.client, @"processIncomingData:forEndpointWithUUID:", 2) ||
            !HasMethod(self.client, @"destroyEndpointWithUUID:", 1) ||
            !HasMethod(self.client, @"destroyConnectionWithUUID:", 1)) {
            [self stop];
            return Failed(error, @"CoreAccessories transport methods are unavailable or have changed.");
        }
        // Try connection type 2, then 1; the Wi-Fi endpoint uses transport type 2.
        id connection = ((id (*)(id, SEL, NSUInteger, id))objc_msgSend)(self.client, NSSelectorFromString(create), 2, identifier);
        if (!connection) connection = ((id (*)(id, SEL, NSUInteger, id))objc_msgSend)(self.client, NSSelectorFromString(create), 1, identifier);
        if (![connection isKindOfClass:NSString.class]) {
            [self stop];
            return Failed(error, @"CoreAccessories refused the connection. This signed app may lack access to the private transport.");
        }
        self.connection = connection;
        self.generation = NSUUID.UUID;
        NSUUID *generation = self.generation;
        __weak DirectAccessoryTransport *weakSelf = self;
        // Transport callback signature: v32@?0@\"NSString\"8@\"NSString\"16@\"NSData\"24.
        void (^handler)(NSString *, NSString *, NSData *) = ^(NSString *a, NSString *b, NSData *data) {
            if (![data isKindOfClass:NSData.class] || data.length > 65536) return;
            NSData *copy = [data copy];
            dispatch_async(dispatch_get_main_queue(), ^{
                DirectAccessoryTransport *strongSelf = weakSelf;
                if ([strongSelf.generation isEqual:generation] && strongSelf.onData) strongSelf.onData(copy);
            });
        };
        NSInteger publishMode = [[NSUserDefaults standardUserDefaults] integerForKey:@"duylDiagPublishMode"];
        id result = ((id (*)(id, SEL, NSUInteger, NSUInteger, id, id, id, BOOL))objc_msgSend)(
            self.client, NSSelectorFromString(endpoint), transportType, 4, nil, handler, self.connection, publishMode != 2);
        if (![result isKindOfClass:NSString.class]) {
            [self stop];
            return Failed(error, @"CoreAccessories refused to publish an iAP2 endpoint.");
        }
        self.endpoint = result;
        // OpenXPlay publishes the connection explicitly after creating the
        // endpoint; do the same when the selector exists so iOS treats the
        // accessory as fully published (pairing sheet dismissal path).
        BOOL canPublish = HasMethod(self.client, @"publishConnectionWithUUID:", 1);
        NSLog(@"[DuylCarPlay] endpoint published=%@ explicitPublishSelector=%@",
              self.endpoint ? @"YES" : @"NO", canPublish ? @"YES" : @"NO");
        NSLog(@"[DuylCarPlay] publishMode=%ld (0 both, 1 endpoint only, 2 none)", (long)publishMode);
        if (canPublish && publishMode == 0) {
            ((void (*)(id, SEL, id))objc_msgSend)(self.client,
                NSSelectorFromString(@"publishConnectionWithUUID:"), self.connection);
        }
        // 1.6.4 D experiment: OpenXPlay endpoint-plugin sequence tail —
        // setActiveConnectionUUIDs -> setAuthenticationStatus (unknown2).
        // Signatures unconfirmed: probe arity, call defensively, log each.
        if ([[NSUserDefaults standardUserDefaults] boolForKey:@"duylDiagOXPlugin"]) {
            // Crash-loop breaker: marker is set before the guessed calls
            // and cleared by the probe once identification passes
            // (0x1D02). If a previous run died with it still set, skip
            // the plugin sequence once instead of crashing every start
            // (matrix resume index stays on combo #3).
            NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
            if ([defaults boolForKey:@"duylDiagOXPluginArmed"]) {
                [defaults setBool:NO forKey:@"duylDiagOXPluginArmed"];
                NSLog(@"[DuylCarPlay] OXPlugin skipped: previous run did not reach identification (crash-loop breaker)");
            } else {
            [defaults setBool:YES forKey:@"duylDiagOXPluginArmed"];
            if (HasMethod(self.client, @"setActiveConnectionUUIDs:", 1) &&
                ArgIsObject(self.client, @"setActiveConnectionUUIDs:", 0)) {
                NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:self.connection];
                if (uuid) {
                    @try {
                        ((void (*)(id, SEL, id))objc_msgSend)(self.client,
                            NSSelectorFromString(@"setActiveConnectionUUIDs:"), @[uuid]);
                        NSLog(@"[DuylCarPlay] OXPlugin setActiveConnectionUUIDs called");
                    } @catch (NSException *e) {
                        NSLog(@"[DuylCarPlay] OXPlugin setActiveConnectionUUIDs exception %@", e.name);
                    }
                } else {
                    NSLog(@"[DuylCarPlay] OXPlugin setActiveConnectionUUIDs skipped: connection is not a UUID string");
                }
            } else {
                NSLog(@"[DuylCarPlay] OXPlugin setActiveConnectionUUIDs unavailable or arg type mismatch (%s)",
                      ArgType(self.client, @"setActiveConnectionUUIDs:", 0) ?: "none");
            }
            if (HasMethod(self.client, @"setAuthenticationStatus:", 1) &&
                ArgIsInteger(self.client, @"setAuthenticationStatus:", 0)) {
                @try {
                    ((void (*)(id, SEL, NSInteger))objc_msgSend)(self.client,
                        NSSelectorFromString(@"setAuthenticationStatus:"), 1);
                    NSLog(@"[DuylCarPlay] OXPlugin setAuthenticationStatus(1) called");
                } @catch (NSException *e) {
                    NSLog(@"[DuylCarPlay] OXPlugin setAuthenticationStatus exception %@", e.name);
                }
            } else if (HasMethod(self.client, @"setAuthenticationStatus:forConnectionWithUUID:", 2) &&
                       ArgIsInteger(self.client, @"setAuthenticationStatus:forConnectionWithUUID:", 0) &&
                       ArgIsObject(self.client, @"setAuthenticationStatus:forConnectionWithUUID:", 1)) {
                @try {
                    ((void (*)(id, SEL, NSInteger, id))objc_msgSend)(self.client,
                        NSSelectorFromString(@"setAuthenticationStatus:forConnectionWithUUID:"), 1, self.connection);
                    NSLog(@"[DuylCarPlay] OXPlugin setAuthenticationStatus:forConnectionWithUUID: called");
                } @catch (NSException *e) {
                    NSLog(@"[DuylCarPlay] OXPlugin setAuthenticationStatus:forConnection exception %@", e.name);
                }
            } else {
                NSLog(@"[DuylCarPlay] OXPlugin setAuthenticationStatus unavailable or arg type mismatch (%s)",
                      ArgType(self.client, @"setAuthenticationStatus:", 0) ?: "none");
            }
            }
        }
        return YES;
    } @catch (NSException *exception) {
        [self stop];
        return Failed(error, [NSString stringWithFormat:@"CoreAccessories exception: %@", exception.name]);
    }
#endif
}
- (BOOL)sendData:(NSData *)data error:(NSError **)error {
    if (!self.endpoint || !self.client) return Failed(error, @"Direct transport is not open.");
    @try {
        ((void (*)(id, SEL, id, id))objc_msgSend)(self.client,
            NSSelectorFromString(@"processIncomingData:forEndpointWithUUID:"), data, self.endpoint);
        return YES;
    } @catch (NSException *exception) {
        return Failed(error, [NSString stringWithFormat:@"CoreAccessories write exception: %@", exception.name]);
    }
}
- (void)stop {
    self.generation = nil;
    @try {
        if (self.endpoint && HasMethod(self.client, @"destroyEndpointWithUUID:", 1))
            ((void (*)(id, SEL, id))objc_msgSend)(self.client, NSSelectorFromString(@"destroyEndpointWithUUID:"), self.endpoint);
    } @catch (NSException *exception) { /* Continue cleaning up the connection. */ }
    @try {
        if (self.connection && HasMethod(self.client, @"destroyConnectionWithUUID:", 1))
            ((void (*)(id, SEL, id))objc_msgSend)(self.client, NSSelectorFromString(@"destroyConnectionWithUUID:"), self.connection);
    } @catch (NSException *exception) { /* State is cleared even when the OS refuses cleanup. */ }
    self.endpoint = nil; self.connection = nil; self.client = nil;
}
- (void)dealloc { [self stop]; }
@end
