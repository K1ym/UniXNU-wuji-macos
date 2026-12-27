// SPDX-License-Identifier: BSD-2-Clause-Patent
// What opd-unlockd needs from macOS: the hardware identity, random bytes, root-only
// files, the login rule and the caller's identity. The decisions made with them are in OPDUnlockFlow.h.
// From UniXNU tools/tablet/OPDUnlock; wuji takes out the touch controller, display and auto-login parts.

#pragma once

#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <Security/Security.h>
#import <SystemConfiguration/SystemConfiguration.h>

#include <bsm/libbsm.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/un.h>
#include <unistd.h>
#include <string>
#include <vector>

#include "OPDUnlockAccount.h"
#include "OPDUnlockCore.h"
#include "OPDUnlockFlow.h"

namespace opd_unlock_sys {

static constexpr const char *kBaseDir         = "/Library/Application Support/org.unixnu.OPDUnlock";
static constexpr const char *kBackupDir       = "/Library/Application Support/org.unixnu.OPDUnlock/backup";
static constexpr const char *kConsoleBackup   = "/Library/Application Support/org.unixnu.OPDUnlock/backup/system.login.console.plist";
static constexpr const char *kSaverBackup     = "/Library/Application Support/org.unixnu.OPDUnlock/backup/system.login.screensaver.plist";
static constexpr const char *kVaultPath       = "/Library/Application Support/org.unixnu.OPDUnlock/vault.json";
static constexpr const char *kLockoutPath     = "/Library/Application Support/org.unixnu.OPDUnlock/lockout.json";
static constexpr const char *kGuardState      = "/Library/Application Support/org.unixnu.OPDUnlock/guard-state";    // written by opd-unlock-guard.sh
static constexpr const char *kGuardBeat       = "/var/run/opd-unlock-guard.beat";                                    // the same, every few seconds
static constexpr const char *kAutoRestored    = "/Library/Application Support/org.unixnu.OPDUnlock/auto-restored";  // why one of us switched it off
static constexpr const char *kRulePending     = "/Library/Application Support/org.unixnu.OPDUnlock/rule-pending";   // the start in which a change of the rule began and did not end
static constexpr const char *kRuleLock        = "/Library/Application Support/org.unixnu.OPDUnlock/authdb.lock";    // restore_authdb.sh takes the same one with lockf
static constexpr const char *kLoginPrefs      = "/Library/Preferences/com.apple.loginwindow.plist";
static constexpr const char *kSockPath        = "/var/run/org.unixnu.opdunlock.sock";
static constexpr const char *kPluginBundle    = "/Library/Security/SecurityAgentPlugins/OPDUnlockPlugin.bundle";
static constexpr const char *kPluginBinary    = "/Library/Security/SecurityAgentPlugins/OPDUnlockPlugin.bundle/Contents/MacOS/OPDUnlockPlugin";
static constexpr const char *kGuardScript     = "/private/var/ngpu/bin/opd-unlock-guard.sh";
static constexpr const char *kRestoreScript   = "/private/var/ngpu/bin/restore_authdb.sh";

inline std::string getHardwareUuid() {
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault,
                                                   IOServiceMatching("IOPlatformExpertDevice"));
    if (!svc) return "";
    CFTypeRef prop = IORegistryEntryCreateCFProperty(svc, CFSTR("IOPlatformUUID"), kCFAllocatorDefault, 0);
    IOObjectRelease(svc);
    if (!prop) return "";
    std::string out;
    if (CFGetTypeID(prop) == CFStringGetTypeID()) {
        const char *cstr = [(__bridge NSString *)prop UTF8String];
        if (cstr) out = cstr;
    }
    CFRelease(prop);
    return out;
}

inline bool randomBytes(uint8_t *buf, size_t len) {
    return SecRandomCopyBytes(kSecRandomDefault, len, buf) == errSecSuccess;
}

inline bool ensureBaseDir() {
    struct stat st = {};
    if (stat(kBaseDir, &st) != 0) {
        if (mkdir(kBaseDir, 0700) != 0) return false;
    }
    chmod(kBaseDir, 0700);
    chown(kBaseDir, 0, 0);
    return true;
}

inline opd_unlock::FileRead readTextFile(const char *path, std::string &out) {
    using opd_unlock::FileRead;
    out.clear();
    int fd = open(path, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) return errno == ENOENT ? FileRead::Missing : FileRead::Bad;
    char buf[4096];
    ssize_t n;
    while ((n = read(fd, buf, sizeof(buf))) > 0) {
        out.append(buf, static_cast<size_t>(n));
        if (out.size() > 1024 * 1024) { close(fd); out.clear(); return FileRead::Bad; }
    }
    close(fd);
    return n == 0 ? FileRead::Ok : FileRead::Bad;
}

inline bool writeTextFileAtomic(const char *path, const std::string &content, mode_t mode) {
    if (!ensureBaseDir()) return false;
    std::string tmpPath = std::string(path) + ".tmp." + std::to_string(getpid());
    int fd = open(tmpPath.c_str(), O_WRONLY | O_CREAT | O_TRUNC, mode);
    if (fd < 0) return false;
    fchmod(fd, mode);
    fchown(fd, 0, 0);
    size_t off = 0;
    while (off < content.size()) {
        ssize_t w = write(fd, content.data() + off, content.size() - off);
        if (w <= 0) { close(fd); unlink(tmpPath.c_str()); return false; }
        off += static_cast<size_t>(w);
    }
    // On the disk before it counts, contents and name: a forced power-off is routine on this tablet.
    auto flushed = [](int what) { return fcntl(what, F_FULLFSYNC) == 0 || fsync(what) == 0; };
    const bool synced = flushed(fd);
    close(fd);
    if (!synced || rename(tmpPath.c_str(), path) != 0) {
        unlink(tmpPath.c_str());
        return false;
    }
    const int dir = open(tmpPath.substr(0, tmpPath.rfind('/')).c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    const bool named = dir >= 0 && flushed(dir);
    if (dir >= 0) close(dir);
    return named;
}

/// A new name for each start of the system.
inline std::string bootId() {
    char boot[64] = {};
    size_t len = sizeof(boot) - 1;
    return sysctlbyname("kern.bootsessionuuid", boot, &len, nullptr, 0) == 0 ? boot : "";
}

/// The storage and directory side of verifyUnlock(), setUpSecret() and checkOwner().
struct SystemStore {
    opd_unlock::FileRead loadVault(opd_unlock::VaultEnvelope &out) {
        std::string json;
        const auto r = readTextFile(kVaultPath, json);
        return r == opd_unlock::FileRead::Ok && !opd_unlock::parseVaultJson(json, out) ? opd_unlock::FileRead::Bad : r;
    }
    bool saveVault(const opd_unlock::VaultEnvelope &v) {
        return writeTextFileAtomic(kVaultPath, opd_unlock::serializeVaultJson(v), 0600);
    }
    opd_unlock::FileRead loadLockout(opd_unlock::LockoutState &out) {
        std::string json;
        const auto r = readTextFile(kLockoutPath, json);
        return r == opd_unlock::FileRead::Ok && !opd_unlock::parseLockoutJson(json, out) ? opd_unlock::FileRead::Bad : r;
    }
    bool saveLockout(const opd_unlock::LockoutState &st) {
        return writeTextFileAtomic(kLockoutPath, opd_unlock::serializeLockoutJson(st), 0600);
    }
    std::string username() { return ownerName(); }
    std::string hardwareUuid() { return getHardwareUuid(); }
    opd_unlock::PasswordCheck checkPassword(const std::string &p) { return checkMacOSPassword(ownerName(), p); }
    uint64_t passwordSetAt() { return opd_unlock_sys::passwordSetAt(ownerName()); }
    bool randomBytes(uint8_t *buf, size_t len) { return opd_unlock_sys::randomBytes(buf, len); }
};

/// Runs a system tool to its end, at most `seconds`; true when it succeeded.
inline bool runTask(NSString *launchPath, NSArray<NSString *> *args, NSData *stdinData, std::string *outStdout,
                    int seconds = 10) {
    @autoreleasepool {
        NSTask *task = [[NSTask alloc] init];
        task.executableURL = [NSURL fileURLWithPath:launchPath];
        task.arguments = args;
        NSPipe *outPipe = [NSPipe pipe], *inPipe = [NSPipe pipe];
        task.standardOutput = outPipe;
        task.standardError = [NSFileHandle fileHandleWithNullDevice];
        task.standardInput = inPipe;
        if (![task launchAndReturnError:nil]) return false;
        const pid_t pid = task.processIdentifier;
        dispatch_block_t tooLong = dispatch_block_create(static_cast<dispatch_block_flags_t>(0), ^{ kill(pid, SIGKILL); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, seconds * static_cast<int64_t>(NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), tooLong);
        // The rules are far smaller than a pipe holds, so writing first cannot block.
        if (stdinData) [inPipe.fileHandleForWriting writeData:stdinData error:nil];
        [inPipe.fileHandleForWriting closeAndReturnError:nil];
        NSData *out = [outPipe.fileHandleForReading readDataToEndOfFileAndReturnError:nil];
        [task waitUntilExit];
        dispatch_block_cancel(tooLong);
        if (outStdout) outStdout->assign(static_cast<const char *>(out.bytes ?: ""), out.length);
        return task.terminationReason == NSTaskTerminationReasonExit && task.terminationStatus == 0;
    }
}

/// One at a time changes the login rule, in this process or as restore_authdb.sh. False after `tries` tenths of a second without it.
class RuleLock {
public:
    explicit RuleLock(int tries = 200) {
        if (ensureBaseDir()) fd_ = open(kRuleLock, O_RDONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0600);
        for (int i = 0; fd_ >= 0 && flock(fd_, LOCK_EX | LOCK_NB) != 0; i++) {
            if (i == tries) { close(fd_); fd_ = -1; break; }
            usleep(100000);
        }
    }
    ~RuleLock() { if (fd_ >= 0) close(fd_); }
    RuleLock(const RuleLock &) = delete;
    explicit operator bool() const { return fd_ >= 0; }
private:
    int fd_ = -1;
};

/// The login rule, read and written with Apple's own `security authorizationdb`.
struct AuthDb {
    /// False: not a rule we understand; `out` then has its text and no mechanisms.
    static bool parse(const std::string &xml, opd_unlock::LoginRule &out, NSMutableDictionary *__strong *outPlist = nullptr) {
        out = {};
        out.plist = xml;
        @autoreleasepool {
            NSMutableDictionary *plist = [NSPropertyListSerialization
                propertyListWithData:[NSData dataWithBytes:xml.data() length:xml.size()]
                             options:NSPropertyListMutableContainersAndLeaves
                              format:nil
                               error:nil];
            if (![plist isKindOfClass:[NSMutableDictionary class]] || ![plist[@"class"] isEqual:@"evaluate-mechanisms"]) return false;
            NSMutableArray *mechs = plist[@"mechanisms"];
            if (![mechs isKindOfClass:[NSMutableArray class]]) return false;
            std::vector<std::string> names;
            for (NSString *m in mechs) {
                if (![m isKindOfClass:[NSString class]]) return false;
                names.emplace_back(m.UTF8String);
            }
            out.mechs = std::move(names);
            for (NSString *key in [plist.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
                if ([@[ @"mechanisms", @"created", @"modified", @"version" ] containsObject:key]) continue;
                out.rest += std::string(key.UTF8String) + "=" + [plist[key] description].UTF8String + "\n";
            }
            if (outPlist) *outPlist = plist;
            return true;
        }
    }
    bool read(opd_unlock::LoginRule &out) {
        std::string xml;
        if (!runTask(@"/usr/bin/security", @[@"authorizationdb", @"read", @"system.login.console"], nil, &xml) || xml.empty()) return false;
        (void)parse(xml, out);
        return true;
    }
    bool write(const opd_unlock::LoginRule &rule) {
        return runTask(@"/usr/bin/security", @[@"authorizationdb", @"write", @"system.login.console"],
                       [NSData dataWithBytes:rule.plist.data() length:rule.plist.size()], nullptr);
    }
    bool loadBackup(opd_unlock::LoginRule &out) {
        std::string xml;
        return readTextFile(kConsoleBackup, xml) == opd_unlock::FileRead::Ok && parse(xml, out);
    }
    /// The screensaver rule is kept for the record; nothing here ever writes it back.
    bool saveBackup(const opd_unlock::LoginRule &rule) {
        std::string saver;
        if (!ensureBaseDir() || (mkdir(kBackupDir, 0700) != 0 && errno != EEXIST)) return false;
        if (!runTask(@"/usr/bin/security", @[@"authorizationdb", @"read", @"system.login.screensaver"], nil, &saver)) return false;
        return writeTextFileAtomic(kSaverBackup, saver, 0600) && writeTextFileAtomic(kConsoleBackup, rule.plist, 0600);
    }
    bool replace(const opd_unlock::LoginRule &in, const char *from, const char *to, opd_unlock::LoginRule &out) {
        @autoreleasepool {
            NSMutableDictionary *plist = nil;
            if (!parse(in.plist, out, &plist)) return false;
            NSMutableArray *mechs = plist[@"mechanisms"];
            if (opd_unlock::countOf(out, from) != 1) return false;
            mechs[[mechs indexOfObject:@(from)]] = @(to);
            NSData *xml = [NSPropertyListSerialization dataWithPropertyList:plist format:NSPropertyListXMLFormat_v1_0 options:0 error:nil];
            return xml && parse(std::string(static_cast<const char *>(xml.bytes), xml.length), out);
        }
    }
    bool mark(bool on) {
        const std::string boot = bootId();
        return on ? !boot.empty() && writeTextFileAtomic(kRulePending, boot + "\n", 0600) : writeTextFileAtomic(kRulePending, "", 0600);
    }
};

enum class AutoLogin { Off, On, Unknown };

/// Read only: with it on, macOS would pass our screen by, so the settings refuse to switch ours on.
inline AutoLogin autoLogin() {
    std::string raw;
    switch (readTextFile(kLoginPrefs, raw)) {
    case opd_unlock::FileRead::Missing: return AutoLogin::Off;
    case opd_unlock::FileRead::Bad: return AutoLogin::Unknown;
    case opd_unlock::FileRead::Ok: break;
    }
    @autoreleasepool {
        NSDictionary *d = [NSPropertyListSerialization propertyListWithData:[NSData dataWithBytes:raw.data() length:raw.size()]
                                                                    options:0 format:nil error:nil];
        if (![d isKindOfClass:[NSDictionary class]]) return AutoLogin::Unknown;
        NSString *u = d[@"autoLoginUser"];
        return [u isKindOfClass:[NSString class]] && u.length > 0 ? AutoLogin::On : AutoLogin::Off;
    }
}

/// In place and unchanged since it was signed. Whether it can be loaded is another question: --check-plugin.
inline bool isPluginIntact() {
    @autoreleasepool {
        SecStaticCodeRef code = nullptr;
        NSURL *url = [NSURL fileURLWithPath:@(kPluginBundle)];
        if (access(kPluginBinary, R_OK) != 0 ||
            SecStaticCodeCreateWithPath((__bridge CFURLRef)url, kSecCSDefaultFlags, &code) != errSecSuccess) return false;
        const bool ok = SecStaticCodeCheckValidity(code, kSecCSStrictValidate, nullptr) == errSecSuccess;
        CFRelease(code);
        return ok;
    }
}

inline bool isRootOwned(const char *path) {
    struct stat st = {};
    return lstat(path, &st) == 0 && !S_ISLNK(st.st_mode) && st.st_uid == 0 && (st.st_mode & (S_IWGRP | S_IWOTH)) == 0;
}

/// 0 also when nobody is at the desktop.
inline uid_t consoleUid() {
    uid_t uid = 0;
    CFStringRef user = SCDynamicStoreCopyConsoleUser(nullptr, &uid, nullptr);
    if (!user) return 0;
    const bool loginWindow = CFEqual(user, CFSTR("loginwindow"));
    CFRelease(user);
    return loginWindow ? 0 : uid;
}

inline bool isAppleCode(const audit_token_t &token) {
    @autoreleasepool {
        NSDictionary *who = @{ (__bridge NSString *)kSecGuestAttributeAudit : [NSData dataWithBytes:&token length:sizeof(token)] };
        SecCodeRef code = nullptr;
        SecRequirementRef apple = nullptr;
        const bool ok = SecCodeCopyGuestWithAttributes(nullptr, (__bridge CFDictionaryRef)who, kSecCSDefaultFlags, &code) == errSecSuccess &&
                        SecRequirementCreateWithString(CFSTR("anchor apple"), kSecCSDefaultFlags, &apple) == errSecSuccess &&
                        SecCodeCheckValidity(code, kSecCSDefaultFlags, apple) == errSecSuccess;
        if (code) CFRelease(code);
        if (apple) CFRelease(apple);
        return ok;
    }
}

/// The kernel makes this token when asked, for the process that used the other end last; it is not tied to the
/// connection for good. Uid, path and signature all come from the one token, so they belong to one process.
inline opd_unlock::PeerFacts inspectPeer(int fd) {
    opd_unlock::PeerFacts p;
    audit_token_t token = {};
    socklen_t len = sizeof(token);
    char path[PROC_PIDPATHINFO_MAXSIZE] = {};
    if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &len) != 0 || len != sizeof(token) ||
        proc_pidpath_audittoken(&token, path, sizeof(path)) <= 0) return p;
    p.uid = audit_token_to_euid(token);
    p.path = path;
    if (p.path == opd_unlock::kLoginHostPath) p.appleSigned = isAppleCode(token);
    if (p.path == opd_unlock::kSettingsAppPath) {
        // /Applications belongs to the admin group, so the bundle could be swapped, but not for one owned by root.
        // shortcut: access lists are not read, only owner and mode; read them if this tablet gets a second user.
        p.rootOwned = isRootOwned("/Applications/WujiTouch.app") && isRootOwned("/Applications/WujiTouch.app/Contents") &&
                      isRootOwned("/Applications/WujiTouch.app/Contents/MacOS") && isRootOwned(opd_unlock::kSettingsAppPath);
        p.consoleUid = consoleUid();
    }
    return p;
}

} // namespace opd_unlock_sys
