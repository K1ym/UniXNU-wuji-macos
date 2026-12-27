// SPDX-License-Identifier: BSD-2-Clause-Patent
// OPDUnlockMechanism.mm — macOS 27.3 AuthorizationPlugin, from UniXNU tools/tablet/OPDUnlock (OPPO Pad Mini).
//
// Runs inside SecurityAgentHelper-arm64 (mechanism: OPDUnlockPlugin:pin, in the place of loginwindow:login).
//   - Talks to the root LaunchDaemon opd-unlockd over /var/run/org.unixnu.opdunlock.sock, every exchange
//     against a deadline; without an answer it goes straight to the password screen
//   - Shows a fullscreen Liquid Glass NSWindow (canBecomeVisibleWithoutLogin) with PIN, 3x3 pattern and
//     the system password with its own touch keyboard
//   - Puts kAuthorizationEnvironmentUsername + Password into the authorization context; macOS's own
//     mechanisms after ours check them, as after loginwindow:login
//   - Tells the rest of the system once a second that it is on screen (OPDUnlockPresence.h)
//   - Brackets its time on screen with touch_acquire / touch_release for the daemon's audiomxd guard
// The turning and scaling of the display, the touch controller's modes and the automatic login of the
// original are not needed here and gone.

#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Security/AuthorizationPlugin.h>
#import <Security/AuthorizationTags.h>
#import <os/log.h>

#include <fcntl.h>
#include <notify.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>
#include <string>

#include "OPDUnlockAccount.h"
#include "OPDUnlockBridge.h"
#include "OPDUnlockCore.h"
#include "OPDUnlockGate.h"
#include "OPDUnlockIO.h"
#include "OPDUnlockPresence.h"

using namespace opd_unlock;
using namespace opd_unlock_sys;

namespace {

constexpr const char *kDaemonSockPath = "/var/run/org.unixnu.opdunlock.sock";
constexpr int64_t kStatusMs  = 3000;   // all attempts at the first status together: longer than this nobody looks at a black screen
constexpr int64_t kAttemptMs = 12000;  // from a submission to an answer on the screen, whatever hangs
constexpr int64_t kPinMs     = 11000;  // of these, for the daemon with a PIN or pattern
constexpr int64_t kNativeMs  = 6000;   // for the daemon with the system password, and then without the daemon:
constexpr int64_t kOfflineMs = 3000;
static_assert(kNameMs + kNativeMs + kOfflineMs < kAttemptMs && kPinMs < kAttemptMs, "the answer has to come before the time is up");
constexpr int     kHandoffSec = 15;    // after "unlocked", how long our window may cover what comes next
constexpr unsigned kTriedTaps = 4;     // the shortest PIN

void pluginLog(const char *what, const char *detail = "") {
    os_log(OS_LOG_DEFAULT, "[OPDUnlockPlugin] %{public}s %{public}s", what, detail);
}

/// nil when there is no daemon or no answer in time.
NSDictionary *daemonRpc(NSDictionary *request, int64_t timeoutMs) {
    const int64_t deadline = monotonicMs() + timeoutMs;
    NSData *json = [NSJSONSerialization dataWithJSONObject:request options:0 error:nil];
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (!json || fd < 0) {
        if (fd >= 0) close(fd);
        return nil;
    }
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    struct sockaddr_un addr = {};
    addr.sun_family = AF_UNIX;
    strlcpy(addr.sun_path, kDaemonSockPath, sizeof(addr.sun_path));
    (void)fcntl(fd, F_SETFL, O_NONBLOCK);   // connect() too has to keep to the deadline

    std::string line(static_cast<const char *>(json.bytes), json.length);
    NSDictionary *answer = nil;
    const bool connected = connect(fd, reinterpret_cast<struct sockaddr *>(&addr), sizeof(addr)) == 0 ||
                           (errno == EINPROGRESS && waitFor(fd, POLLOUT, deadline));
    if (connected && writeLine(fd, line, deadline)) {
        secureZeroString(line);
        if (readLine(fd, line, deadline)) {
            NSData *data = [NSData dataWithBytesNoCopy:line.data() length:line.size() freeWhenDone:NO];
            answer = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        }
    }
    secureZeroString(line);
    close(fd);
    return [answer isKindOfClass:[NSDictionary class]] ? answer : nil;
}

NSString *toJson(NSDictionary *d) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:d options:0 error:nil];
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"{}";
}

/// The status when the daemon does not answer: nothing but the system password.
NSString *offlineStatus() {
    return toJson(@{ @"daemonDown": @YES, @"forceNativePassword": @YES });
}

/// The tablet's own display, also with another one attached. The vendor number is the one WujiRotation.swift goes by.
NSScreen *innerScreen() {
    for (NSScreen *s in NSScreen.screens) {
        const CGDirectDisplayID d = [s.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
        if (CGDisplayIsBuiltin(d) || CGDisplayVendorNumber(d) == 0x55D8) return s;
    }
    return NSScreen.mainScreen ?: NSScreen.screens.firstObject;
}

/// Nobody can see anything: waiting, not failing. No screen at all says nothing about that.
bool displaysAsleep() {
    for (NSScreen *s in NSScreen.screens) {
        if (!CGDisplayIsAsleep([s.deviceDescription[@"NSScreenNumber"] unsignedIntValue])) return false;
    }
    return NSScreen.screens.count > 0;
}

} // namespace

// Window subclass that accepts key/touch focus cleanly on the pre-login console
@interface OPDUnlockWindow : NSWindow
@property (nonatomic) unsigned taps;
@end
@implementation OPDUnlockWindow
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return YES; }
- (void)sendEvent:(NSEvent *)event {
    if (event.type == NSEventTypeLeftMouseDown || event.type == NSEventTypeKeyDown) self.taps++;
    [super sendEvent:event];
}
@end

/// One run of the mechanism.
@interface OPDUnlockSession : NSObject
- (instancetype)initWithEngine:(AuthorizationEngineRef)engine callbacks:(const AuthorizationCallbacks *)callbacks;
- (void)start;
- (void)deactivate;
- (void)destroy;
@end

@implementation OPDUnlockSession {
    EngineGate<AuthorizationEngineRef, AuthorizationCallbacks> _gate;   // from any thread
    OPDUnlockWindow *_window;                                           // the rest on the main thread
    NSString *_status;
    std::string _user;                                                  // whose tablet this is; asked for before there is a window
    id _screenObserver, _activity;
    NSTimer *_beat;
    int _token;
    BOOL _tried, _announced;
    int64_t _submittedAt;
    Attempt _attempt;
    OPDUnlockVerifyCallback _waiting;
}

- (instancetype)initWithEngine:(AuthorizationEngineRef)engine callbacks:(const AuthorizationCallbacks *)callbacks {
    if ((self = [super init])) {
        _gate.open(engine, callbacks);
        _token = NOTIFY_TOKEN_INVALID;
    }
    return self;
}

/// Returns at once: the host waits for this call.
- (void)start {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        // A cold start can bring us up a second or so before the daemon.
        const int64_t deadline = monotonicMs() + kStatusMs;
        NSDictionary *status = nil;
        while (self->_gate.isOpen() && !status && monotonicMs() < deadline) {
            status = daemonRpc(@{ @"cmd": @"status" }, deadline - monotonicMs());
            if (![status[@"ok"] boolValue]) status = nil;
            if (!status) usleep(100000);
        }
        pluginLog(status ? "daemon answered" : "no daemon, password only");
        NSString *json = status ? toJson(status) : offlineStatus();
        NSString *named = status[@"username"];
        const std::string user = named.length > 0 ? named.UTF8String : ownerName();
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!self->_gate.isOpen()) return;
            self->_status = json;
            self->_user = user;
            [self begin];
        });
        if (status) [self acquire];
    });
}

/// Tells the daemon's audiomxd guard that our screen is up. Not on the main thread.
- (void)acquire {
    if (_gate.isOpen()) (void)daemonRpc(@{ @"cmd": @"touch_acquire" }, 1000);
}

- (void)begin {
    // The host has no window anybody would miss while it is in the background, so macOS would slow our clock.
    _activity = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep
                                                             reason:@"unlock screen"];
    __weak OPDUnlockSession *weak = self;
    _beat = [NSTimer timerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *) { [weak beat]; }];
    [NSRunLoop.mainRunLoop addTimer:_beat forMode:NSRunLoopCommonModes];
    _screenObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:NSApplicationDidChangeScreenParametersNotification
                    object:nil
                     queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *) { [weak fitScreen]; }];
    [self showWindow];
    [self beat];
}

- (void)fitScreen {
    NSScreen *screen = innerScreen();
    if (!_window || !screen) return;
    [_window setFrame:screen.frame display:YES];
    _window.contentView.frame = NSMakeRect(0, 0, screen.frame.size.width, screen.frame.size.height);
}

/// The sign of life the login window's keyboard and opd-unlock-guard.sh go by. It says "on screen" only when the
/// window is on one, or that every display is asleep; in any other case it stays silent.
- (void)beat {
    if (!_gate.isOpen()) return;
    if (_gate.isSubmitted() && monotonicMs() - _submittedAt > kHandoffSec * 1000) {
        pluginLog("login did not go on, window closed");
        [self tearDown];
        return;
    }
    if (!_window && !_gate.isSubmitted()) [self showWindow];   // there was no screen yet
    if (_window.taps >= kTriedTaps) _tried = YES;
    const bool asleep = displaysAsleep();
    if (!asleep && !(_window.isVisible && _window.screen != nil)) return;
    if (_token == NOTIFY_TOKEN_INVALID && notify_register_check(OPD_PRESENCE_NAME, &_token) != NOTIFY_STATUS_OK) {
        _token = NOTIFY_TOKEN_INVALID;   // the next beat tries again
        return;
    }
    if (notify_set_state(_token, OPDPresenceState(static_cast<uint64_t>(time(nullptr)), asleep, _tried)) != NOTIFY_STATUS_OK) return;
    if (!_announced) (void)notify_post(OPD_PRESENCE_NAME);   // a keyboard that is up already goes at once
    _announced = YES;
}

- (void)tearDown {
    [_beat invalidate];
    _beat = nil;
    if (_screenObserver) [NSNotificationCenter.defaultCenter removeObserver:_screenObserver];
    _screenObserver = nil;
    if (_token != NOTIFY_TOKEN_INVALID) {
        (void)notify_set_state(_token, 0);   // the keyboards need not wait for the time to run out
        (void)notify_cancel(_token);
        _token = NOTIFY_TOKEN_INVALID;
    }
    if (_activity) [NSProcessInfo.processInfo endActivity:_activity];
    _activity = nil;
    [_window orderOut:nil];
    [_window close];
    _window = nil;
}

/// The host is done with this run for now and waits to hear that we are.
- (void)deactivate {
    [self leave:_gate.close()];
}

/// On Allow the host calls Destroy without Deactivate, and an open window of this level would cover the desktop
/// until the host process ends.
- (void)destroy {
    [self leave:_gate.forget()];
}

/// On any thread. The host may be calling on the main thread, so nothing here waits for that one.
- (void)leave:(bool)first {
    if (first) {
        // Without regard to whether touch_acquire got through: the daemon may have come up in between.
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            (void)daemonRpc(@{ @"cmd": @"touch_release" }, 2000);
        });
    }
    dispatch_block_t end = ^{
        [self tearDown];
        self->_gate.answer([](AuthorizationEngineRef engine, const AuthorizationCallbacks *host) { (void)host->DidDeactivate(engine); });
    };
    if (NSThread.isMainThread) end();
    else dispatch_async(dispatch_get_main_queue(), end);
}

// ---- One submission at a time, all of these on the main thread

- (unsigned)submit:(OPDUnlockVerifyCallback)done {
    _tried = YES;
    [self beat];   // said now, not within a second: somebody may be about to give up and hold the power button
    _waiting = done;
    const unsigned n = _attempt.begin();
    __weak OPDUnlockSession *weak = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kAttemptMs * static_cast<int64_t>(NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        [weak end:n error:@"timeout" answer:nil passwordOnly:NO];
    });
    return n;
}

- (void)end:(unsigned)n error:(NSString *)error answer:(NSDictionary *)r passwordOnly:(BOOL)passwordOnly {
    if (!_gate.isOpen() || !_attempt.end(n)) return;
    if (error) pluginLog("not unlocked:", error.UTF8String);
    OPDUnlockVerifyCallback done = _waiting;
    _waiting = nil;
    done(error == nil, error, [r[@"failCount"] unsignedIntValue], [r[@"cooldownRemaining"] unsignedIntValue],
         [r[@"triesUntilNextLock"] unsignedIntValue], passwordOnly);
}

/// Hands name and password to the mechanisms that follow.
- (void)hand:(unsigned)n user:(const std::string &)user password:(std::string &)password by:(const char *)provider passwordOnly:(BOOL)passwordOnly {
    using Gate = decltype(_gate);
    if (!_attempt.isCurrent(n)) {   // too late, the user was told so
        secureZeroString(password);
        return;
    }
    const auto handed = _gate.hand(
        [&](AuthorizationEngineRef engine, const AuthorizationCallbacks *host) {
            AuthorizationValue uv = { user.size() + 1, const_cast<char *>(user.c_str()) };
            AuthorizationValue pv = { password.size() + 1, const_cast<char *>(password.c_str()) };
            return host->SetContextValue(engine, kAuthorizationEnvironmentUsername, kAuthorizationContextFlagExtractable, &uv) == errAuthorizationSuccess &&
                   host->SetContextValue(engine, kAuthorizationEnvironmentPassword, kAuthorizationContextFlagExtractable, &pv) == errAuthorizationSuccess;
        },
        [](AuthorizationEngineRef engine, const AuthorizationCallbacks *host) {
            return host->SetResult(engine, kAuthorizationResultAllow) == errAuthorizationSuccess;
        });
    secureZeroString(password);
    if (_gate.isSubmitted()) _submittedAt = monotonicMs();
    pluginLog(handed == Gate::Hand::Yes ? "handed over by" : "hand-over failed by", provider);
    [self end:n error:(handed == Gate::Hand::Yes ? nil : handed == Gate::Hand::TryAgain ? @"handoff_failed" : @"not_accepted")
       answer:nil passwordOnly:passwordOnly];
}

- (void)verify:(NSString *)command secret:(NSString *)secret done:(OPDUnlockVerifyCallback)done {
    const unsigned n = [self submit:done];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *r = daemonRpc(@{ @"cmd": command, @"secret": secret ?: @"" }, kPinMs);
        NSString *password = r[@"password"], *user = r[@"username"];
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([r[@"ok"] boolValue] && password.length > 0 && user.length > 0) {
                std::string p = password.UTF8String;
                [self hand:n user:user.UTF8String password:p by:command.UTF8String passwordOnly:NO];
            } else {
                [self end:n error:(r ? (r[@"error"] ?: @"bad_answer") : @"daemon_unreachable") answer:r
                    passwordOnly:!r || [r[@"forceNativePassword"] boolValue]];
            }
        });
    });
}

/// The system password. Without the daemon it is checked here if that works, and otherwise handed over
/// unchecked: builtin:authenticate, further down the rule, decides in any case.
- (void)verifyNative:(NSString *)password done:(OPDUnlockVerifyCallback)done {
    const unsigned n = [self submit:done];
    const std::string known = _user;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        const std::string user = known.empty() ? ownerName() : known;
        std::string p = password.UTF8String ?: "";
        NSDictionary *r = daemonRpc(@{ @"cmd": @"verify_native", @"password": password ?: @"" }, kNativeMs);
        BOOL wrong = [r[@"error"] isEqual:@"invalid_macos_password"];
        if (!r) wrong = checkMacOSPassword(user, p, kOfflineMs) == PasswordCheck::Wrong;
        __block std::string handed = wrong || user.empty() ? "" : p;
        secureZeroString(p);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_gate.isOpen() && self->_attempt.isCurrent(n)) self->_user = user;
            if (wrong || user.empty()) [self end:n error:(wrong ? @"wrong_password" : @"no_username") answer:nil passwordOnly:YES];
            else [self hand:n user:user password:handed by:(r ? "system password" : "system password, no daemon") passwordOnly:YES];
        });
    });
}

- (void)showWindow {
    NSScreen *screen = innerScreen();
    if (!screen) return;   // beat tries again
    const NSRect frame = screen.frame;
    OPDUnlockWindow *win = [[OPDUnlockWindow alloc] initWithContentRect:frame
                                                              styleMask:NSWindowStyleMaskBorderless
                                                                backing:NSBackingStoreBuffered
                                                                  defer:NO];
    win.backgroundColor = [NSColor blackColor];
    win.opaque = YES;
    win.hasShadow = NO;
    win.releasedWhenClosed = NO;
    win.level = NSScreenSaverWindowLevel + 10;
    win.canBecomeVisibleWithoutLogin = YES;
    win.hidesOnDeactivate = NO;
    win.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                             NSWindowCollectionBehaviorStationary |
                             NSWindowCollectionBehaviorFullScreenAuxiliary;

    __weak OPDUnlockSession *weak = self;
    NSView *root = OPDCreateUnlockRootView(
        _status,
        ^(NSString *pin, OPDUnlockVerifyCallback done) { [weak verify:@"verify_pin" secret:pin done:done]; },
        ^(NSString *pattern, OPDUnlockVerifyCallback done) { [weak verify:@"verify_pattern" secret:pattern done:done]; },
        ^(NSString *, NSString *password, OPDUnlockVerifyCallback done) { [weak verifyNative:password done:done]; },
        ^(NSString *mode, NSString *handedness, BOOL hidePattern) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                (void)daemonRpc(@{ @"cmd": @"set_prefs", @"defaultMode": mode, @"handedness": handedness,
                                   @"hidePattern": @(hidePattern ? true : false) }, 2000);
            });
        },
        ^(OPDUnlockStatusCallback done) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                NSDictionary *status = daemonRpc(@{ @"cmd": @"status" }, 2000);
                const BOOL ok = [status[@"ok"] boolValue];
                NSString *json = ok ? toJson(status) : offlineStatus();
                dispatch_async(dispatch_get_main_queue(), ^{
                    OPDUnlockSession *here = weak;
                    if (here && here->_gate.isOpen()) done(json);
                });
                if (ok) [weak acquire];   // it was away, and does not know about us
            });
        });
    root.frame = NSMakeRect(0, 0, frame.size.width, frame.size.height);
    root.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    win.contentView = root;
    _window = win;

    [NSApp activate];
    [win makeKeyAndOrderFront:nil];
    [win orderFrontRegardless];
    pluginLog("screen up", frame.size.width > frame.size.height ? "landscape" : "portrait");
}

@end

struct OPDUnlockPluginCtx {
    const AuthorizationCallbacks *callbacks;
};

struct OPDUnlockMechCtx {
    OPDUnlockPluginCtx *plugin;
    AuthorizationEngineRef engine;
    OPDUnlockSession * __strong session;
};

static OSStatus opdMechInvoke(AuthorizationMechanismRef inMechanism) {
    OPDUnlockMechCtx *m = static_cast<OPDUnlockMechCtx *>(inMechanism);
    pluginLog("invoke");
    [m->session destroy];   // asked again after a refusal further down the rule
    m->session = [[OPDUnlockSession alloc] initWithEngine:m->engine callbacks:m->plugin->callbacks];
    [m->session start];
    return errAuthorizationSuccess;
}

static OSStatus opdMechDeactivate(AuthorizationMechanismRef inMechanism) {
    OPDUnlockMechCtx *m = static_cast<OPDUnlockMechCtx *>(inMechanism);
    pluginLog("deactivate");
    if (!m->session) return m->plugin->callbacks->DidDeactivate(m->engine);
    [m->session deactivate];   // answers when the window is gone
    return errAuthorizationSuccess;
}

static OSStatus opdMechDestroy(AuthorizationMechanismRef inMechanism) {
    OPDUnlockMechCtx *m = static_cast<OPDUnlockMechCtx *>(inMechanism);
    pluginLog("destroy");
    [m->session destroy];
    delete m;
    return errAuthorizationSuccess;
}

static OSStatus opdMechCreate(AuthorizationPluginRef inPlugin,
                              AuthorizationEngineRef inEngine,
                              AuthorizationMechanismId,
                              AuthorizationMechanismRef *outMechanism) {
    OPDUnlockMechCtx *m = new OPDUnlockMechCtx();
    m->plugin = static_cast<OPDUnlockPluginCtx *>(inPlugin);
    m->engine = inEngine;
    *outMechanism = m;
    return errAuthorizationSuccess;
}

static OSStatus opdPluginDestroy(AuthorizationPluginRef inPlugin) {
    delete static_cast<OPDUnlockPluginCtx *>(inPlugin);
    return errAuthorizationSuccess;
}

static AuthorizationPluginInterface gOpdPluginInterface = {
    kAuthorizationPluginInterfaceVersion,
    opdPluginDestroy,
    opdMechCreate,
    opdMechInvoke,
    opdMechDeactivate,
    opdMechDestroy,
};

extern "C" OSStatus AuthorizationPluginCreate(
    const AuthorizationCallbacks *callbacks,
    AuthorizationPluginRef *outPlugin,
    const AuthorizationPluginInterface **outPluginInterface)
{
    OPDUnlockPluginCtx *p = new OPDUnlockPluginCtx();
    p->callbacks = callbacks;
    *outPlugin = p;
    *outPluginInterface = &gOpdPluginInterface;
    pluginLog("loaded");
    return errAuthorizationSuccess;
}
