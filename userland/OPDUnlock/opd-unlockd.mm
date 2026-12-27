// SPDX-License-Identifier: BSD-2-Clause-Patent
// opd-unlockd — root LaunchDaemon behind PIN and pattern unlock. Owns the vault and the count of failed
// tries (root only), switches the login rule over and back, and answers one-line JSON requests on
// /var/run/org.unixnu.opdunlock.sock from exactly two programs: Apple's login host, which runs our plugin,
// and WujiTouch, which has the settings. From UniXNU tools/tablet/OPDUnlock (OPPO Pad Mini).
// The log has stages and kinds of errors: no names, no secrets, no lengths.
//
//   opd-unlockd                  the daemon
//   opd-unlockd --check-plugin   exit 0 when the plugin can be loaded; the daemon runs this in a child

#import <Foundation/Foundation.h>
#import <SystemConfiguration/SystemConfiguration.h>
#import <os/log.h>
#include <dlfcn.h>
#include <libproc.h>
#include <mach-o/dyld.h>
#include <mach/mach_time.h>
#include <signal.h>
#include <sys/proc.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>
#include <atomic>
#include <cstring>
#include <ctime>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "OPDAudioSpinGuard.h"
#include "OPDUnlockCore.h"
#include "OPDUnlockFlow.h"
#include "OPDUnlockIO.h"
#include "OPDUnlockSystem.h"

using namespace opd_unlock;
using namespace opd_unlock_sys;

namespace {

std::mutex gStateMutex;    // vault and count; the login rule has RuleLock, taken first when both are needed
std::atomic<int> gClients{0};
volatile sig_atomic_t gRunning = 1;

constexpr int     kMaxClients    = 8;
constexpr int64_t kLineTimeoutMs = 5000;

void onSignal(int) {
    gRunning = 0;
}

class AudioSpinGuardRuntime {
public:
    void start() {
        mach_timebase_info(&tb_);
        if (tb_.numer == 0 || tb_.denom == 0) {
            tb_.numer = 1;
            tb_.denom = 1;
        }
        queue_ = dispatch_queue_create("org.unixnu.opdunlock.audioguard", DISPATCH_QUEUE_SERIAL);

        SCDynamicStoreContext ctx = {0, this, nullptr, nullptr, nullptr};
        store_ = SCDynamicStoreCreate(kCFAllocatorDefault, CFSTR("org.unixnu.opd-unlockd.audioguard"),
                                      &AudioSpinGuardRuntime::onStoreCallback, &ctx);
        if (store_) {
            CFStringRef consoleKey = SCDynamicStoreKeyCreateConsoleUser(kCFAllocatorDefault);
            if (consoleKey) {
                CFArrayRef keys = CFArrayCreate(kCFAllocatorDefault,
                                                reinterpret_cast<const void **>(&consoleKey),
                                                1, &kCFTypeArrayCallBacks);
                if (keys) {
                    SCDynamicStoreSetNotificationKeys(store_, keys, nullptr);
                    CFRelease(keys);
                }
                CFRelease(consoleKey);
            }
            SCDynamicStoreSetDispatchQueue(store_, queue_);
        }

        timer_ = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue_);
        dispatch_source_set_timer(timer_, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
        dispatch_source_set_event_handler(timer_, ^{
            this->onTimerTickLocked();
        });
        dispatch_resume(timer_);

        dispatch_sync(queue_, ^{
            started_ = true;
            consoleIsUid0_ = queryConsoleIsUid0Locked(/*fallbackValue=*/false);
            AudioMxdProbe p = probeAudioMxdLocked(/*needCpuTime=*/false);
            AudioSpinDecision d = guard_.onDaemonStartup(consoleIsUid0_, p.pid, p.isStopped);
            applyDecisionLocked(d, "startup");
            reconcileTimerLocked();
        });
    }

    void notifyTouchAcquire() {
        if (!queue_) return;
        dispatch_sync(queue_, ^{
            if (!started_) return;
            touchAcquired_ = true;
            consoleIsUid0_ = queryConsoleIsUid0Locked(consoleIsUid0_);
            reconcileTimerLocked();
        });
    }

    void notifyTouchRelease() {
        if (!queue_) return;
        dispatch_sync(queue_, ^{
            if (!started_) return;
            touchAcquired_ = false;
            AudioMxdProbe p = probeAudioMxdLocked(/*needCpuTime=*/false);
            AudioSpinDecision d = guard_.onTouchRelease(p.pid, p.isStopped);
            applyDecisionLocked(d, "touch_release");
            reconcileTimerLocked();
        });
    }

    void shutdown() {
        if (!queue_) return;
        dispatch_sync(queue_, ^{
            if (!started_) return;
            started_ = false;
            touchAcquired_ = false;
            if (timer_) {
                dispatch_source_cancel(timer_);
                timer_ = nullptr;
                timerArmed_ = false;
            }
            if (store_) {
                SCDynamicStoreSetDispatchQueue(store_, nullptr);
                CFRelease(store_);
                store_ = nullptr;
            }
            AudioMxdProbe p = probeAudioMxdLocked(/*needCpuTime=*/false);
            AudioSpinDecision d = guard_.onDaemonShutdown(p.pid, p.isStopped);
            applyDecisionLocked(d, "shutdown");
        });
    }

private:
    struct AudioMxdProbe {
        int32_t  pid        = -1;
        uint64_t cpuTimeNs  = 0;
        bool     hasCpuTime = false;
        bool     isStopped  = false;
    };

    static void onStoreCallback(SCDynamicStoreRef, CFArrayRef, void *info) {
        auto *self = static_cast<AudioSpinGuardRuntime *>(info);
        if (self) self->onConsoleStoreChangedLocked();
    }

    bool queryConsoleIsUid0Locked(bool fallbackValue) const {
        uid_t uid = 0;
        gid_t gid = 0;
        CFStringRef cfUser = SCDynamicStoreCopyConsoleUser(store_, &uid, &gid);
        if (!cfUser) {
            const int scErr = SCError();
            if (scErr == kSCStatusOK || scErr == kSCStatusNoKey) {
                return isConsoleAtLoginWindow(false, 0u, "");
            }
            return fallbackValue;
        }
        char buf[256] = {};
        std::string user;
        if (CFStringGetCString(cfUser, buf, sizeof(buf), kCFStringEncodingUTF8)) {
            user = buf;
        }
        CFRelease(cfUser);
        return isConsoleAtLoginWindow(true, static_cast<uint32_t>(uid), user);
    }

    bool verifyAudioMxdPid(int32_t pid, bool *outStopped = nullptr) const {
        if (pid <= 1) return false;
        struct proc_bsdshortinfo si = {};
        if (proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &si, sizeof(si)) != static_cast<int>(sizeof(si))) {
            return false;
        }
        char pathBuf[PROC_PIDPATHINFO_MAXSIZE] = {};
        const int pathLen = proc_pidpath(pid, pathBuf, sizeof(pathBuf));
        const std::string path = (pathLen > 0) ? std::string(pathBuf) : std::string();
        if (!isExpectedAudioMxdProcess(si.pbsi_comm, path)) {
            return false;
        }
        if (outStopped) {
            *outStopped = (si.pbsi_status == SSTOP);
        }
        return true;
    }

    AudioMxdProbe probeAudioMxdLocked(bool needCpuTime) {
        AudioMxdProbe out;
        bool stopped = false;
        if (cachedPid_ > 1 && verifyAudioMxdPid(cachedPid_, &stopped)) {
            out.pid = cachedPid_;
            out.isStopped = stopped;
        } else {
            cachedPid_ = -1;
            const int count = proc_listallpids(nullptr, 0);
            if (count > 0) {
                std::vector<pid_t> pids(static_cast<size_t>(count) + 64u, 0);
                const int n = proc_listallpids(pids.data(), static_cast<int>(pids.size() * sizeof(pid_t)));
                for (int i = 0; i < n; ++i) {
                    const pid_t pid = pids[static_cast<size_t>(i)];
                    if (pid <= 1) continue;
                    struct proc_bsdshortinfo si = {};
                    if (proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &si, sizeof(si)) != static_cast<int>(sizeof(si))) {
                        continue;
                    }
                    if (std::strcmp(si.pbsi_comm, "audiomxd") != 0) continue;
                    char pathBuf[PROC_PIDPATHINFO_MAXSIZE] = {};
                    const int pathLen = proc_pidpath(pid, pathBuf, sizeof(pathBuf));
                    const std::string path = (pathLen > 0) ? std::string(pathBuf) : std::string();
                    if (!isExpectedAudioMxdProcess(si.pbsi_comm, path)) continue;
                    cachedPid_ = static_cast<int32_t>(pid);
                    out.pid = cachedPid_;
                    out.isStopped = (si.pbsi_status == SSTOP);
                    break;
                }
            }
        }
        if (needCpuTime && out.pid > 1) {
            struct proc_taskinfo ti = {};
            if (proc_pidinfo(out.pid, PROC_PIDTASKINFO, 0, &ti, sizeof(ti)) == static_cast<int>(sizeof(ti))) {
                out.cpuTimeNs = machTicksToNs(ti.pti_total_user + ti.pti_total_system, tb_.numer, tb_.denom);
                out.hasCpuTime = true;
            }
        }
        return out;
    }

    void onConsoleStoreChangedLocked() {
        if (!started_) return;
        consoleIsUid0_ = queryConsoleIsUid0Locked(consoleIsUid0_);
        if (!consoleIsUid0_) {
            touchAcquired_ = false;
        }
        AudioMxdProbe p = probeAudioMxdLocked(/*needCpuTime=*/false);
        AudioSpinDecision d = guard_.onConsoleUserChanged(consoleIsUid0_, p.pid, p.isStopped);
        applyDecisionLocked(d, "console_user_changed");
        reconcileTimerLocked();
    }

    void onTimerTickLocked() {
        if (!started_) return;
        consoleIsUid0_ = queryConsoleIsUid0Locked(consoleIsUid0_);
        if (!consoleIsUid0_) {
            touchAcquired_ = false;
        }
        AudioMxdProbe p = probeAudioMxdLocked(/*needCpuTime=*/consoleIsUid0_);
        if (p.pid <= 0 && guard_.isPausedByGuard() && kill(guard_.pausedPid(), 0) != 0 && errno == ESRCH) {
            guard_.onStopSignalFailed();   // it is gone, nothing left to resume
        }
        AudioSpinSample s;
        s.nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        s.consoleIsUid0 = consoleIsUid0_ && touchAcquired_;   // without our screen up nothing is paused, and what is goes on
        s.touchAcquired = touchAcquired_;
        s.targetPid = p.pid;
        s.targetCpuTimeNs = p.cpuTimeNs;
        s.targetCpuTimeValid = p.hasCpuTime;
        s.targetIsStopped = p.isStopped;
        AudioSpinDecision d = guard_.evaluateSample(s);
        applyDecisionLocked(d, "tick");
        reconcileTimerLocked();
    }

    void applyDecisionLocked(const AudioSpinDecision &d, const char *reason) {
        if (d.action == AudioSpinAction::StopTarget && d.actionPid > 1) {
            if (!verifyAudioMxdPid(d.actionPid) || kill(d.actionPid, SIGSTOP) != 0) {
                guard_.onStopSignalFailed();
                os_log(OS_LOG_DEFAULT,
                       "[opd-unlockd] audio_spin_guard SIGSTOP skipped/failed pid=%d reason=%{public}s",
                       d.actionPid, reason);
            } else {
                os_log(OS_LOG_DEFAULT,
                       "[opd-unlockd] audio_spin_guard SIGSTOP audiomxd pid=%d cpu=%.1f%% reason=%{public}s",
                       d.actionPid, static_cast<double>(d.cpuPermille) / 10.0, reason);
            }
        } else if (d.action == AudioSpinAction::ResumeTarget && d.actionPid > 1) {
            const bool done = verifyAudioMxdPid(d.actionPid) && kill(d.actionPid, SIGCONT) == 0;
            if (!done) guard_.onResumeFailed(d.actionPid);   // the timer tries again
            os_log(OS_LOG_DEFAULT, "[opd-unlockd] audio_spin_guard SIGCONT audiomxd pid=%d done=%d reason=%{public}s",
                   d.actionPid, done, reason);
        }
    }

    void reconcileTimerLocked() {
        if (!timer_) return;
        const bool wantPoll = guard_.shouldPoll(consoleIsUid0_ && touchAcquired_, touchAcquired_);
        if (wantPoll && !timerArmed_) {
            dispatch_source_set_timer(timer_,
                                      dispatch_time(DISPATCH_TIME_NOW, 100LL * NSEC_PER_MSEC),
                                      1ULL * NSEC_PER_SEC,
                                      100ULL * NSEC_PER_MSEC);
            timerArmed_ = true;
        } else if (!wantPoll && timerArmed_) {
            dispatch_source_set_timer(timer_, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
            timerArmed_ = false;
        }
    }

    dispatch_queue_t          queue_         = nullptr;
    dispatch_source_t         timer_         = nullptr;
    SCDynamicStoreRef         store_         = nullptr;
    mach_timebase_info_data_t tb_            = {1, 1};
    AudioSpinGuard            guard_;
    bool                      touchAcquired_ = false;
    bool                      consoleIsUid0_ = false;
    bool                      timerArmed_    = false;
    bool                      started_       = false;
    int32_t                   cachedPid_     = -1;
};

AudioSpinGuardRuntime gAudioSpinGuard;

std::string jsonBool(bool b) { return b ? "true" : "false"; }

/// `full` adds what only the settings ask for; it runs a system tool, so the login screen does without.
std::string buildStatusJson(bool full) {
    SystemStore store;
    VaultEnvelope env;
    LockoutState count;
    FileRead vault, counter;
    bool kept = true;
    {
        std::lock_guard<std::mutex> lock(gStateMutex);
        vault = store.loadVault(env);
        counter = store.loadLockout(count);
        if (vault == FileRead::Ok && retireOlder(env, store.passwordSetAt())) kept = store.saveVault(env);
    }
    const std::string owner = ownerName();
    // A name that did not come says nothing about the vault; the check of a PIN will ask again.
    const bool usable = vault == FileRead::Ok && (owner.empty() || env.username == owner);
    if (!usable) env = VaultEnvelope{};
    const bool counted = counter == FileRead::Ok || vault == FileRead::Missing;
    const LockoutDecision dec = evaluateLockout(count, static_cast<int64_t>(std::time(nullptr)));

    std::string resp = "{";
    resp += "\"ok\":true";
    resp += ",\"username\":\"" + json_detail::escape(owner) + "\"";
    resp += ",\"vaultCorrupt\":" + jsonBool(vault != FileRead::Missing && !usable);
    resp += ",\"vaultSaveFailed\":" + jsonBool(!kept);
    resp += ",\"counterOk\":" + jsonBool(counted);
    resp += ",\"pinEnabled\":" + jsonBool(env.pinSlot.enabled);
    resp += ",\"pinStale\":" + jsonBool(env.pinSlot.stale);
    resp += ",\"pinLength\":" + std::to_string(env.pinSlot.enabled ? env.pinSlot.pinLength : 4u);
    resp += ",\"patternEnabled\":" + jsonBool(env.patternSlot.enabled);
    resp += ",\"patternStale\":" + jsonBool(env.patternSlot.stale);
    resp += ",\"defaultMode\":\"" + json_detail::escape(env.defaultMode) + "\"";
    resp += ",\"handedness\":\"" + json_detail::escape(env.handedness) + "\"";
    resp += ",\"hidePattern\":" + jsonBool(env.hidePattern);
    resp += ",\"failCount\":" + std::to_string(dec.failCount);
    resp += ",\"cooldownRemaining\":" + std::to_string(dec.cooldownRemaining);
    resp += ",\"triesUntilNextLock\":" + std::to_string(dec.triesUntilNextLock);
    resp += ",\"forceNativePassword\":" + jsonBool(dec.forceNativePassword || !counted);
    if (full) {
        AuthDb db;
        LoginRule rule, original;
        std::string why;
        RuleKind kind = RuleKind::Bad;   // also when it cannot be read, or somebody is changing it just now: not decided
        {
            RuleLock rules(10);
            if (rules && db.read(rule)) kind = kindOf(db, rule, original);
        }
        const AutoLogin automatic = autoLogin();
        (void)readTextFile(kAutoRestored, why);
        resp += ",\"authdbKnown\":" + jsonBool(kind != RuleKind::Bad);
        resp += ",\"authdbEnabled\":" + jsonBool(kind == RuleKind::Ours);
        resp += ",\"autoLoginEnabled\":" + jsonBool(automatic == AutoLogin::On);
        resp += ",\"autoLoginKnown\":" + jsonBool(automatic != AutoLogin::Unknown);
        resp += ",\"autoRestored\":\"" + json_detail::escape(why) + "\"";
    }
    resp += "}";
    return resp;
}

std::string errJson(const std::string &code) {
    return "{\"ok\":false,\"error\":\"" + code + "\"}";
}

std::string text(NSDictionary *req, NSString *key) {
    NSString *v = req[key];
    const char *c = [v isKindOfClass:[NSString class]] ? v.UTF8String : nullptr;
    return c ? c : "";
}

/// The watcher that switches us off after a failed login has to be there, and at work right now.
bool isGuardReady() {
    std::string state, beat;
    struct stat st = {};
    return isRootOwned(kGuardScript) && isRootOwned(kRestoreScript) && stat(kGuardBeat, &st) == 0 &&
           readTextFile(kGuardBeat, beat) == FileRead::Ok && readTextFile(kGuardState, state) == FileRead::Ok &&
           isGuardAlive(bootId(), beat, static_cast<int64_t>(std::time(nullptr)) - st.st_mtimespec.tv_sec, state);
}

/// Unchanged since it was signed, and it loads: a child tries, so a plugin that crashes on loading only ends the child.
bool isPluginUsable() {
    char self[PATH_MAX] = {};
    uint32_t len = sizeof(self);
    return isPluginIntact() && _NSGetExecutablePath(self, &len) == 0 && runTask(@(self), @[ @"--check-plugin" ], nil, nullptr, 20);
}

/// Everything that can be known beforehand, then the one change. Empty when it is on.
const char *switchOn(const std::string &password) {
    RuleLock rules;
    if (!rules) return "authdb_busy";
    {
        std::lock_guard<std::mutex> lock(gStateMutex);
        SystemStore store;
        VaultEnvelope env;
        const char *e = checkOwner(store, password, static_cast<int64_t>(std::time(nullptr)));
        if (*e) return e;
        if (store.loadVault(env) != FileRead::Ok || env.username != ownerName() ||
            !(env.pinSlot.enabled || env.patternSlot.enabled)) return "nothing_set_up";
    }
    const AutoLogin automatic = autoLogin();
    if (automatic != AutoLogin::Off) return automatic == AutoLogin::On ? "auto_login_on" : "auto_login_unknown";
    if (!isPluginUsable()) return "plugin_not_usable";
    if (!isGuardReady()) return "guard_not_running";   // last: the plugin's turn may have taken a while
    AuthDb db;
    const char *e = enablePlugin(db);
    if (!*e) (void)writeTextFileAtomic(kAutoRestored, "", 0600);
    return e;
}

std::string handleRequest(NSDictionary *req, PeerRole role) {
    const std::string cmd = text(req, @"cmd");
    if (!mayAsk(role, cmd)) return errJson("unauthorized");
    const bool full = role == PeerRole::Settings;
    const int64_t now = static_cast<int64_t>(std::time(nullptr));
    SystemStore store;

    if (cmd == "status") return buildStatusJson(full);

    // The names are from OPPO, whose touch controller changed modes here. What is left of them is the
    // pair that brackets the login screen for the audiomxd guard.
    if (cmd == "touch_acquire" || cmd == "touch_release") {
        if (cmd == "touch_acquire") gAudioSpinGuard.notifyTouchAcquire();
        else gAudioSpinGuard.notifyTouchRelease();
        os_log(OS_LOG_DEFAULT, "[opd-unlockd] %{public}s", cmd.c_str());
        return "{\"ok\":true}";
    }

    if (cmd == "verify_pin" || cmd == "verify_pattern") {
        std::string secret = text(req, @"secret");
        VerifyResult r;
        {
            std::lock_guard<std::mutex> lock(gStateMutex);
            r = verifyUnlock(store, cmd == "verify_pattern", secret, now);
        }
        secureZeroString(secret);
        os_log(OS_LOG_DEFAULT, "[opd-unlockd] unlock: %{public}s", *r.error ? r.error : "ok");
        std::string resp = "{\"ok\":" + jsonBool(!*r.error);
        if (*r.error) {
            resp += ",\"error\":\"" + std::string(r.error) + "\"";
        } else {
            resp.reserve(kMaxLine);
            resp += ",\"username\":\"" + json_detail::escape(r.username) + "\"";
            std::string escaped = json_detail::escape(r.password);
            resp += ",\"password\":\"";
            resp += escaped;
            resp += "\"";
            secureZeroString(escaped);
        }
        secureZeroString(r.password);
        resp += ",\"failCount\":" + std::to_string(r.lock.failCount);
        resp += ",\"cooldownRemaining\":" + std::to_string(r.lock.cooldownRemaining);
        resp += ",\"triesUntilNextLock\":" + std::to_string(r.lock.triesUntilNextLock);
        resp += ",\"forceNativePassword\":" + jsonBool(r.forceNative) + "}";
        return resp;
    }

    if (cmd == "set_prefs") {
        const std::string mode = text(req, @"defaultMode"), hand = text(req, @"handedness");
        NSNumber *hide = req[@"hidePattern"];
        {
            std::lock_guard<std::mutex> lock(gStateMutex);
            VaultEnvelope env;
            if (store.loadVault(env) != FileRead::Ok) return errJson("vault_missing");
            if ((mode == "pin" && env.pinSlot.enabled) || (mode == "pattern" && env.patternSlot.enabled)) env.defaultMode = mode;
            if (hand == "center" || hand == "left" || hand == "right") env.handedness = hand;
            if ([hide isKindOfClass:[NSNumber class]]) env.hidePattern = hide.boolValue;
            if (!store.saveVault(env)) return errJson("vault_save_failed");
        }
        return buildStatusJson(full);
    }

    if (cmd == "disable_authdb") {
        const char *e;
        {
            RuleLock rules;
            AuthDb db;
            e = rules ? disablePlugin(db) : "authdb_busy";
        }
        os_log(OS_LOG_DEFAULT, "[opd-unlockd] switch off: %{public}s", *e ? e : "ok");
        return *e ? errJson(e) : buildStatusJson(full);
    }

    // The rest needs the owner's password.
    std::string password = text(req, @"password");
    const char *e = "bad_request";
    if (cmd == "verify_native" || cmd == "reset_lockout") {
        std::lock_guard<std::mutex> lock(gStateMutex);
        e = checkOwner(store, password, now);
        // A count that cannot be cleared is no reason to keep the owner out.
        if (cmd == "verify_native" && std::string(e) == "counter_unavailable") e = "";
    } else if (cmd == "setup_pin" || cmd == "setup_pattern") {
        std::string secret = text(req, @"secret");
        std::lock_guard<std::mutex> lock(gStateMutex);
        e = setUpSecret(store, cmd == "setup_pattern", secret, password, now);
        secureZeroString(secret);
    } else if (cmd == "enable_authdb") {
        e = switchOn(password);
    }
    secureZeroString(password);
    os_log(OS_LOG_DEFAULT, "[opd-unlockd] %{public}s: %{public}s", cmd.c_str(), *e ? e : "ok");
    if (*e) return errJson(e);
    return cmd == "verify_native" ? "{\"ok\":true}" : buildStatusJson(full);
}

void handleClient(int cfd) {
    @autoreleasepool {
        int one = 1;
        setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
        const PeerRole role = roleOf(inspectPeer(cfd));
        std::string req, resp = errJson("unauthorized");
        if (role == PeerRole::None) {
            os_log(OS_LOG_DEFAULT, "[opd-unlockd] caller refused");
        } else if (readLine(cfd, req, monotonicMs() + kLineTimeoutMs)) {
            NSData *data = [NSData dataWithBytesNoCopy:req.data() length:req.size() freeWhenDone:NO];
            NSDictionary *dict = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            resp = [dict isKindOfClass:[NSDictionary class]] ? handleRequest(dict, role) : errJson("bad_request");
        } else {
            resp = errJson("bad_request");
        }
        secureZeroString(req);
        (void)writeLine(cfd, resp, monotonicMs() + kLineTimeoutMs);
        secureZeroString(resp);
        close(cfd);
    }
    --gClients;
}

int checkPlugin() {
    void *h = dlopen(kPluginBinary, RTLD_NOW | RTLD_LOCAL);
    return h && dlsym(h, "AuthorizationPluginCreate") ? 0 : 1;
}

/// Once after each start, until there is an answer: a change of the rule that was cut off, a rule that is neither
/// Apple's nor ours, and one naming a plugin that is gone, damaged or does not load, are put back.
/// opd-unlock-guard.sh does much the same without us.
void repairRule() {
    int unusable = 0;
    for (unsigned wait = 2;; wait = std::min(wait * 2, 60u)) {
        @autoreleasepool {
            RuleLock rules;
            AuthDb db;
            LoginRule rule, original;
            std::string cut;
            if (rules && db.read(rule)) {
                const bool interrupted = readTextFile(kRulePending, cut) == FileRead::Ok && !cut.empty();
                const RuleKind kind = kindOf(db, rule, original);
                if (!interrupted && (kind == RuleKind::Apple || (kind == RuleKind::Ours && isPluginUsable()))) return;
                if (interrupted || kind == RuleKind::Bad || ++unusable == 2) {   // twice: the first look may have come too early in the start
                    unusable = 1;
                    const char *why = interrupted ? "switch_interrupted" : kind == RuleKind::Bad ? "rule_damaged" : "plugin_damaged";
                    const std::string e = disablePlugin(db);
                    os_log(OS_LOG_DEFAULT, "[opd-unlockd] %{public}s, switch off: %{public}s", why, e.empty() ? "ok" : e.c_str());
                    if (e.empty()) (void)writeTextFileAtomic(kAutoRestored, std::string(why) + "\n", 0600);
                    if (e.empty() || e == "backup_invalid") return;   // the last: nothing to go back to
                }
            }
        }
        sleep(wait);
    }
}

} // namespace

int main(int argc, char **argv) {
    if (argc == 2 && std::strcmp(argv[1], "--check-plugin") == 0) return checkPlugin();
    if (getuid() != 0) {
        fprintf(stderr, "opd-unlockd must run as root\n");
        return 1;
    }
    signal(SIGPIPE, SIG_IGN);
    struct sigaction sa = {};
    sa.sa_handler = onSignal;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = 0; // No SA_RESTART so SIGTERM/SIGINT wakes accept() for clean SIGCONT shutdown
    sigaction(SIGTERM, &sa, nullptr);
    sigaction(SIGINT, &sa, nullptr);

    ensureBaseDir();
    gAudioSpinGuard.start();

    unlink(kSockPath);
    int sfd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (sfd < 0) {
        perror("socket");
        return 1;
    }
    struct sockaddr_un addr = {};
    addr.sun_family = AF_UNIX;
    strlcpy(addr.sun_path, kSockPath, sizeof(addr.sun_path));
    if (bind(sfd, reinterpret_cast<struct sockaddr *>(&addr), sizeof(addr)) != 0) {
        perror("bind");
        close(sfd);
        return 1;
    }
    chmod(kSockPath, 0666);
    if (listen(sfd, 16) != 0) {
        perror("listen");
        close(sfd);
        return 1;
    }

    os_log(OS_LOG_DEFAULT, "[opd-unlockd] Listening on %{public}s (pid=%d)", kSockPath, getpid());
    std::thread(repairRule).detach();

    while (gRunning) {
        int cfd = accept(sfd, nullptr, nullptr);
        if (cfd < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (++gClients > kMaxClients) {
            --gClients;
            close(cfd);
            continue;
        }
        std::thread(handleClient, cfd).detach();
    }

    gAudioSpinGuard.shutdown();
    close(sfd);
    unlink(kSockPath);
    return 0;
}
