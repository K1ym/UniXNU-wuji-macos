// SPDX-License-Identifier: BSD-2-Clause-Patent
// The decisions of opd-unlockd, free of Apple frameworks so that the host tests run the very same code:
// who may ask for what, checking and saving a PIN or pattern, switching the login rule over and back.
#pragma once

#include <algorithm>
#include <string>
#include <vector>

#include "OPDUnlockCore.h"

namespace opd_unlock {

constexpr const char *kPluginMechanism = "OPDUnlockPlugin:pin";
constexpr const char *kNativeMechanism = "loginwindow:login";
constexpr const char *kLoginHostPath =
    "/System/Library/Frameworks/Security.framework/Versions/A/MachServices/SecurityAgent.bundle/Contents/"
    "XPCServices/SecurityAgentHelper-arm64.xpc/Contents/MacOS/SecurityAgentHelper-arm64";
constexpr const char *kSettingsAppPath = "/Applications/WujiTouch.app/Contents/MacOS/WujiTouch";
constexpr uint32_t kOwnerUid = 501u;   // the tablet's one user; its name is looked up, never written down

// ---- Who is asking -----------------------------------------------------------------------------

enum class PeerRole { None, LoginHost, Settings };

struct PeerFacts {
    uint32_t    uid = 65534u;
    std::string path;                 // of the running program, by audit token
    bool        appleSigned = false;
    bool        rootOwned   = false;  // the program and its bundle belong to root, nobody else can write
    uint32_t    consoleUid  = 0u;
};

inline PeerRole roleOf(const PeerFacts &p) {
    if (p.path == kLoginHostPath && p.appleSigned && p.uid < 500u) return PeerRole::LoginHost;
    if (p.path == kSettingsAppPath && p.rootOwned && p.uid == kOwnerUid && p.consoleUid == kOwnerUid) return PeerRole::Settings;
    return PeerRole::None;
}

inline bool mayAsk(PeerRole role, const std::string &cmd) {
    auto in = [&](std::initializer_list<const char *> list) {
        return std::any_of(list.begin(), list.end(), [&](const char *c) { return cmd == c; });
    };
    switch (role) {
    case PeerRole::LoginHost:
        return in({ "status", "verify_pin", "verify_pattern", "verify_native", "set_prefs", "touch_acquire", "touch_release" });
    case PeerRole::Settings:
        return in({ "status", "setup_pin", "setup_pattern", "set_prefs", "enable_authdb", "disable_authdb", "reset_lockout" });
    case PeerRole::None:
        break;
    }
    return false;
}

// ---- Secrets -----------------------------------------------------------------------------------

enum class FileRead { Ok, Missing, Bad };
enum class PasswordCheck { Ok, Wrong, Unavailable };   // Unavailable: the directory did not answer, says nothing about the password

struct VerifyResult {
    const char     *error = "";       // empty: unlocked
    std::string     username, password;
    LockoutDecision lock;
    bool            forceNative = false;
};

inline bool canonicalSecret(bool pattern, const std::string &raw, std::string &out) {
    if (!pattern) return normalizePin(raw, out);
    std::vector<uint8_t> nodes, norm;
    if (!parsePatternString(raw, nodes) || !normalizePattern(nodes, norm)) return false;
    out = patternToCanonicalString(norm);
    return true;
}

/// `Store`: loadVault, saveVault, loadLockout, saveLockout, username, hardwareUuid, checkPassword, passwordSetAt, randomBytes.
template <class Store>
VerifyResult verifyUnlock(Store &store, bool pattern, const std::string &secret, int64_t now) {
    VerifyResult r;
    auto stop = [&](const char *error, bool forceNative) {
        r.error = error;
        r.forceNative = forceNative;
        return r;
    };
    VaultEnvelope env;
    const std::string user = store.username();
    if (user.empty()) return stop("directory_unavailable", true);
    if (store.loadVault(env) != FileRead::Ok || env.username != user) return stop("vault_corrupt", true);
    const bool kept = !retireOlder(env, store.passwordSetAt()) || store.saveVault(env);
    LockoutState count;
    if (store.loadLockout(count) != FileRead::Ok) return stop("counter_unavailable", true);
    r.lock = evaluateLockout(count, now);
    if (!r.lock.allowed) return stop("locked_out", r.lock.forceNativePassword);
    const VaultSlot &slot = pattern ? env.patternSlot : env.pinSlot;
    if (slot.stale) return stop(kept ? "system_password_changed" : "vault_save_failed", true);
    if (!slot.enabled) return stop("not_set_up", false);
    const std::string hw = store.hardwareUuid();
    if (hw.empty()) return stop("hw_uuid_missing", true);
    std::string canonical;
    if (!canonicalSecret(pattern, secret, canonical)) return stop("invalid_format", false);

    // Counted before it is tried: neither a power cut nor a full disk buys a free guess.
    const LockoutState before = count;
    const LockoutDecision after = recordFailedAttempt(count, now);
    if (!store.saveLockout(count)) {
        secureZeroString(canonical);
        return stop("counter_unavailable", true);
    }
    std::string password;
    const bool opened = decryptSlot(slot, canonical, env.username, hw, env.version, pattern ? "pattern" : "pin", password);
    secureZeroString(canonical);
    if (!opened) {
        r.lock = after;
        return stop("wrong_secret", after.forceNativePassword);
    }
    const PasswordCheck check = store.checkPassword(password);
    if (check != PasswordCheck::Ok) {
        secureZeroString(password);
        (void)store.saveLockout(before);   // the secret was right
        if (check == PasswordCheck::Unavailable) return stop("directory_unavailable", true);
        retireSlots(env, slot);
        return stop(store.saveVault(env) ? "system_password_changed" : "vault_save_failed", true);
    }
    recordSuccessfulAuth(count, now);
    (void)store.saveLockout(count);
    r.username = env.username;
    r.password = std::move(password);
    r.lock = evaluateLockout(count, now);
    return r;
}

/// The owner's own password clears the count. Empty when it is right.
template <class Store>
const char *checkOwner(Store &store, const std::string &password, int64_t now) {
    switch (store.checkPassword(password)) {
    case PasswordCheck::Wrong: return "invalid_macos_password";
    case PasswordCheck::Unavailable: return "directory_unavailable";
    case PasswordCheck::Ok: break;
    }
    LockoutState count;
    recordSuccessfulAuth(count, now);
    return store.saveLockout(count) ? "" : "counter_unavailable";
}

template <class Store>
const char *setUpSecret(Store &store, bool pattern, const std::string &secret, const std::string &password, int64_t now) {
    std::string canonical;
    if (!canonicalSecret(pattern, secret, canonical)) return "invalid_format";
    const uint64_t setAt = store.passwordSetAt();   // before the check: a change in between must not go unnoticed
    const char *error = checkOwner(store, password, now);   // also writes the first count, before there is a vault to guess at
    const std::string hw = store.hardwareUuid(), user = store.username();
    if (!*error && user.empty()) error = "directory_unavailable";
    if (!*error && hw.empty()) error = "hw_uuid_missing";
    VaultEnvelope env;
    if (!*error && (store.loadVault(env) != FileRead::Ok || env.username != user)) env = VaultEnvelope{};
    env.username = user;
    (void)retireOlder(env, setAt);
    VaultSlot fresh;
    uint8_t salt[kSaltLen], iv[kIvLen];
    if (!*error && !(store.randomBytes(salt, sizeof(salt)) && store.randomBytes(iv, sizeof(iv)))) error = "rng_failed";
    if (!*error && !encryptSlot(canonical, password, user, hw, pattern ? "pattern" : "pin", salt, iv, kDefaultPbkdf2Iters, fresh)) error = "encrypt_failed";
    if (!*error) {
        fresh.seq = env.seq() + 1u;
        fresh.passwordSetAt = setAt;
        if (!pattern) fresh.pinLength = static_cast<uint32_t>(canonical.size());
        (pattern ? env.patternSlot : env.pinSlot) = fresh;
        if (!(pattern ? env.pinSlot : env.patternSlot).enabled) env.defaultMode = pattern ? "pattern" : "pin";
        if (!store.saveVault(env)) error = "vault_save_failed";
    }
    secureZeroString(canonical);
    return error;
}

// ---- The login rule ---------------------------------------------------------------------------

struct LoginRule {
    std::vector<std::string> mechs;   // empty: read, but not a rule we understand
    std::string              rest;    // all else in it except the three keys authd counts up itself
    std::string              plist;   // the whole rule as `security authorizationdb` reads and writes it
};

inline long countOf(const LoginRule &r, const char *mechanism) {
    return std::count(r.mechs.begin(), r.mechs.end(), mechanism);
}

/// Apple's own rule: one loginwindow:login, authentication after it, nothing of ours.
inline bool isOriginal(const LoginRule &r) {
    const auto login = std::find(r.mechs.begin(), r.mechs.end(), kNativeMechanism);
    return countOf(r, kNativeMechanism) == 1 &&
           std::find(login, r.mechs.end(), "builtin:authenticate,privileged") != r.mechs.end() &&
           std::none_of(r.mechs.begin(), r.mechs.end(), [](const std::string &m) { return m.rfind("OPDUnlock", 0) == 0; });
}

enum class RuleKind { Apple, Ours, Bad };   // as kind() in restore_authdb.sh tells them apart

/// `original`: the rule without us, for Bad nothing that can be used.
/// `Db`: read, write (system.login.console; read is false only when macOS did not answer); loadBackup, saveBackup;
/// replace(rule, from, to, out); mark(on): on the disk, "the rule is being changed". Every call under RuleLock (OPDUnlockSystem.h).
template <class Db>
RuleKind kindOf(Db &db, const LoginRule &rule, LoginRule &original) {
    original = rule;
    if (isOriginal(rule)) return RuleKind::Apple;
    const bool ours = countOf(rule, kPluginMechanism) == 1 && db.replace(rule, kPluginMechanism, kNativeMechanism, original) && isOriginal(original);
    return ours ? RuleKind::Ours : RuleKind::Bad;
}

template <class Db>
bool writeChecked(Db &db, const LoginRule &want) {
    LoginRule got;
    return db.write(want) && db.read(got) && got.mechs == want.mechs && got.rest == want.rest;
}

/// Empty when the rule now names the plugin. On any error the rule is what it was, except "rollback_failed".
/// The mark is off only when what is in place has been read back; with it on, the next start goes back to Apple's.
template <class Db>
const char *enablePlugin(Db &db) {
    LoginRule now, original, kept, want;
    if (!db.read(now)) return "authdb_unreadable";
    const RuleKind kind = kindOf(db, now, original);
    if (kind == RuleKind::Bad) return "authdb_unexpected";
    auto haveBackup = [&] { return db.loadBackup(kept) && isOriginal(kept); };
    if (!haveBackup() && !(db.saveBackup(original) && haveBackup())) return "backup_failed";   // the first one stays for good
    if (kind == RuleKind::Ours) return db.mark(false) ? "" : "backup_failed";
    if (!db.replace(now, kNativeMechanism, kPluginMechanism, want) || countOf(want, kPluginMechanism) != 1) return "authdb_unexpected";
    if (!db.mark(true)) return "backup_failed";
    if (writeChecked(db, want) && db.mark(false)) return "";
    if (!writeChecked(db, original)) return "rollback_failed";
    (void)db.mark(false);
    return "authdb_write_failed";
}

/// Turns our one entry back and leaves the rest of the rule as it is by now. The backup only comes in for a
/// rule that was read and is no good any more.
template <class Db>
const char *disablePlugin(Db &db) {
    LoginRule now, want, got;
    if (!db.read(now)) return "authdb_unreadable";
    const RuleKind kind = kindOf(db, now, want);
    if (kind != RuleKind::Apple) {
        if (kind == RuleKind::Bad && !(db.loadBackup(want) && isOriginal(want))) return "backup_invalid";
        if (!(db.write(want) && db.read(got) && got.mechs == want.mechs)) return "authdb_write_failed";
    }
    (void)db.mark(false);
    return "";
}

/// opd-unlock-guard.sh writes the name of this start into `beat` every few seconds, `age` seconds ago for the
/// last time, and into `state` as soon as nothing is left to be put right from the start before.
inline bool isGuardAlive(const std::string &boot, const std::string &beat, int64_t age, const std::string &state) {
    return !boot.empty() && beat == boot + "\n" && age >= -3 && age <= 15 && state.rfind(boot + " ", 0) == 0;
}

} // namespace opd_unlock
