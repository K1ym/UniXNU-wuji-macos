// SPDX-License-Identifier: BSD-2-Clause-Patent
// The daemon's decisions, its socket lines and the plugin's sign of life, run against made-up
// storage, directory and login rule. run.py also builds this with single checks broken and expects a failure.
#include <cassert>
#include <cstdio>
#include <cstdlib>
#include <thread>
#include <unistd.h>

#include "OPDUnlockCore.h"
#define kDefaultPbkdf2Iters kMinPbkdf2Iters   // the key itself is unlock_host_test's business; here it only takes time
#include "OPDUnlockFlow.h"
#include "OPDUnlockIO.h"
#include "OPDUnlockPresence.h"
#include "Plugin/OPDUnlockGate.h"

using namespace opd_unlock;

#undef assert
#define assert(x) do { if (!(x)) { std::fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #x); std::exit(1); } } while (0)
static bool is(const char *a, const char *b) { return std::string(a) == b; }

struct FakeStore {
    FileRead vaultState = FileRead::Missing, countState = FileRead::Missing;
    VaultEnvelope vault;
    LockoutState count;
    std::string name = "owner", uuid = "HW-1", password = "old one";
    uint64_t setAt = 0;   // 0: macOS does not say when the password was set
    bool directoryUp = true, canSaveCount = true, canSaveVault = true;

    FileRead loadVault(VaultEnvelope &v) { if (vaultState == FileRead::Ok) v = vault; return vaultState; }
    bool saveVault(const VaultEnvelope &v) {
        if (!canSaveVault) return false;
        vaultState = parseVaultJson(serializeVaultJson(v), vault) ? FileRead::Ok : FileRead::Bad;   // the real round trip
        return true;
    }
    FileRead loadLockout(LockoutState &c) { if (countState == FileRead::Ok) c = count; return countState; }
    bool saveLockout(const LockoutState &c) {
        if (!canSaveCount) return false;
        count = c; countState = FileRead::Ok;
        return true;
    }
    std::string username() { return name; }
    std::string hardwareUuid() { return uuid; }
    PasswordCheck checkPassword(const std::string &p) {
        return !directoryUp ? PasswordCheck::Unavailable : p == password ? PasswordCheck::Ok : PasswordCheck::Wrong;
    }
    uint64_t passwordSetAt() { return setAt; }
    void newPassword(const char *p) { password = p; if (setAt) setAt += 1000; }
    bool randomBytes(uint8_t *b, size_t n) { while (n--) b[n] = static_cast<uint8_t>(std::rand()); return true; }
};

static void testSecrets() {
    FakeStore s;
    int64_t now = 1000000;
    assert(is(verifyUnlock(s, false, "1234", now).error, "vault_corrupt"));   // nothing set up: only the system password
    assert(is(setUpSecret(s, false, "12a4", "old one", now), "invalid_format"));
    assert(is(setUpSecret(s, false, "1234", "wrong", now), "invalid_macos_password"));
    assert(s.vaultState == FileRead::Missing && s.countState == FileRead::Missing);
    s.canSaveCount = false;
    assert(is(setUpSecret(s, false, "1234", "old one", now), "counter_unavailable") && s.vaultState == FileRead::Missing);
    s.canSaveCount = true;
    assert(is(setUpSecret(s, false, "1234", "old one", now), ""));
    assert(is(setUpSecret(s, true, "0,1,2,5", "old one", now), ""));
    assert(s.vault.pinSlot.seq == 1 && s.vault.patternSlot.seq == 2 && s.vault.pinSlot.pinLength == 4);

    VerifyResult r = verifyUnlock(s, false, "1234", now);
    assert(is(r.error, "") && r.password == "old one" && r.username == "owner" && s.count.failCount == 0);
    r = verifyUnlock(s, true, "0,2,5", now);   // the midpoint fills in
    assert(is(r.error, "") && r.password == "old one");

    // Wrong ones count together, whichever way they are entered.
    for (int i = 1; i <= 5; i++) {
        r = verifyUnlock(s, i % 2, i % 2 ? "0,3,6,7" : "9999", now);
        assert(is(r.error, "wrong_secret") && r.password.empty() && s.count.failCount == uint32_t(i));
    }
    assert(r.lock.cooldownRemaining == 30);
    r = verifyUnlock(s, false, "1234", now + 29);
    assert(is(r.error, "locked_out") && r.password.empty() && !r.forceNative && s.count.failCount == 5);
    assert(is(verifyUnlock(s, false, "1234", now + 30).error, "") && s.count.failCount == 0);
    // Ten in all: only the system password, for as long as it takes.
    for (int i = 1; i <= 10; i++) r = verifyUnlock(s, false, "0000", now += 400);
    assert(is(r.error, "wrong_secret") && r.forceNative);
    r = verifyUnlock(s, false, "1234", now += 1000000);
    assert(is(r.error, "locked_out") && r.forceNative);
    assert(is(checkOwner(s, "wrong", now), "invalid_macos_password") && s.count.failCount == 10);
    assert(is(checkOwner(s, "old one", now), "") && s.count.failCount == 0);
    assert(is(verifyUnlock(s, false, "1234", now).error, ""));

    // No count, no guesses: unreadable, gone, or not writable.
    for (FileRead bad : { FileRead::Bad, FileRead::Missing }) {
        s.countState = bad;
        r = verifyUnlock(s, false, "1234", now);
        assert(is(r.error, "counter_unavailable") && r.forceNative && r.password.empty());
    }
    s.countState = FileRead::Ok; s.canSaveCount = false;
    r = verifyUnlock(s, false, "1234", now);
    assert(is(r.error, "counter_unavailable") && r.password.empty());
    s.canSaveCount = true;

    // A directory that does not answer proves nothing about the saved password.
    s.directoryUp = false;
    r = verifyUnlock(s, false, "1234", now);
    assert(is(r.error, "directory_unavailable") && r.password.empty() && s.vault.pinSlot.enabled && s.count.failCount == 0);
    assert(is(checkOwner(s, "old one", now), "directory_unavailable"));
    s.directoryUp = true;
    s.uuid = "";
    assert(is(verifyUnlock(s, false, "1234", now).error, "hw_uuid_missing"));
    assert(is(setUpSecret(s, false, "5678", "old one", now), "hw_uuid_missing") && s.vault.pinSlot.enabled);
    s.uuid = "HW-1";
    s.name = "somebody";
    assert(is(verifyUnlock(s, false, "1234", now).error, "vault_corrupt"));
    s.name = "";   // the name did not come in time: nothing is broken
    assert(is(verifyUnlock(s, false, "1234", now).error, "directory_unavailable"));
    s.name = "owner";

    // The system password changes: both go, whichever was tried, and each comes back on its own.
    s.password = "new one";
    r = verifyUnlock(s, true, "0,1,2,5", now);
    assert(is(r.error, "system_password_changed") && r.password.empty() && s.count.failCount == 0);
    assert(s.vault.pinSlot.stale && !s.vault.pinSlot.enabled && s.vault.pinSlot.ciphertext.empty());
    assert(s.vault.patternSlot.stale && !s.vault.patternSlot.enabled);
    assert(is(verifyUnlock(s, false, "1234", now).error, "system_password_changed"));
    assert(is(setUpSecret(s, false, "1234", "new one", now), ""));
    assert(s.vault.pinSlot.enabled && !s.vault.pinSlot.stale && s.vault.patternSlot.stale);
    assert(is(verifyUnlock(s, false, "1234", now).error, "") && is(verifyUnlock(s, true, "0,1,2,5", now).error, "system_password_changed"));
    // One set again after the change stays when the older one turns out to be stale.
    assert(is(setUpSecret(s, true, "0,1,2,5", "new one", now), ""));
    s.password = "third";
    assert(is(setUpSecret(s, true, "0,1,2,5", "third", now), ""));
    assert(is(verifyUnlock(s, false, "1234", now).error, "system_password_changed"));
    assert(s.vault.pinSlot.stale && s.vault.patternSlot.enabled && is(verifyUnlock(s, true, "0,1,2,5", now).error, ""));
}

/// A new system password: PIN and pattern both go, whichever was set first and whichever is tried first, and
/// one that was set again since stays.
static void testNewPassword() {
    for (bool patternFirst : { false, true }) for (bool tryPattern : { false, true }) {
        const char *secret[] = { "1234", "0,1,2,5" };
        auto set = [&](FakeStore &s, bool pattern) { assert(is(setUpSecret(s, pattern, secret[pattern], s.password, 1000), "")); };
        auto left = [](const FakeStore &s) { return int(s.vault.pinSlot.enabled) + int(s.vault.patternSlot.enabled); };
        FakeStore s; s.setAt = 1766480000000001;
        set(s, patternFirst); set(s, !patternFirst);
        assert(left(s) == 2 && is(verifyUnlock(s, tryPattern, secret[tryPattern], 1000).error, ""));
        s.newPassword("updated");
        FakeStore full = s; full.canSaveVault = false;   // not written down: said, and still not let in
        assert(is(verifyUnlock(full, tryPattern, secret[tryPattern], 1000).error, "vault_save_failed") && left(full) == 2);
        FakeStore wrong = s;                              // the wrong PIN as well: said before anything is counted
        assert(is(verifyUnlock(wrong, tryPattern, tryPattern ? "0,1,2,3" : "9999", 1000).error, "system_password_changed") && left(wrong) == 0 && wrong.count.failCount == 0);
        assert(is(verifyUnlock(s, tryPattern, secret[tryPattern], 1000).error, "system_password_changed") && left(s) == 0);
        assert(s.vault.pinSlot.stale && s.vault.patternSlot.stale && s.count.failCount == 0);
        set(s, tryPattern);
        assert(left(s) == 1 && is(verifyUnlock(s, tryPattern, secret[tryPattern], 1000).error, ""));
        assert(is(verifyUnlock(s, !tryPattern, secret[!tryPattern], 1000).error, "system_password_changed") && left(s) == 1);

        // One is set again before the other is tried: the other goes with that.
        FakeStore again; again.setAt = 5; set(again, patternFirst); set(again, !patternFirst); again.newPassword("updated");
        set(again, tryPattern);
        assert(left(again) == 1 && is(verifyUnlock(again, tryPattern, secret[tryPattern], 1000).error, ""));

        // The time stays the same or is not known, and still the password is another one: both, as far as that can be known.
        FakeStore same; same.setAt = 5; set(same, patternFirst); set(same, !patternFirst); same.password = "updated";
        assert(is(verifyUnlock(same, tryPattern, secret[tryPattern], 1000).error, "system_password_changed") && left(same) == 0);
        FakeStore mute; set(mute, patternFirst); set(mute, !patternFirst); mute.newPassword("updated");
        assert(is(verifyUnlock(mute, tryPattern, secret[tryPattern], 1000).error, "system_password_changed"));
        assert(left(mute) == (tryPattern == patternFirst ? 1 : 0));
        // Known later, but not when it was set up: nothing to compare.
        FakeStore late; set(late, false); late.setAt = 7;
        assert(is(verifyUnlock(late, false, "1234", 1000).error, ""));
    }
}

/// Half a file, a number that wraps round, a stray byte: no count, so no guesses.
static void testCountFile() {
    LockoutState c, got;
    for (int i = 0; i < 6; i++) recordFailedAttempt(c, 1766480000);
    const std::string good = serializeLockoutJson(c);
    assert(parseLockoutJson(good, got) && got.failCount == 6 && got.lockoutUntilEpoch == c.lockoutUntilEpoch);
    for (size_t n = 0; n < good.size(); n++) assert(!parseLockoutJson(good.substr(0, n), got));
    for (size_t n = 0; n < good.size(); n++) {
        if (good[n] >= '0' && good[n] <= '9') continue;   // another number is another count
        std::string bad = good; bad[n] ^= 1;
        assert(!parseLockoutJson(bad, got));
    }
    for (const char *n : { "4294967296", "4294967302", "-1", "06", "6.0", "\"6\"", "" }) {
        std::string bad = good; bad.replace(bad.find(": 6,") + 2, 1, n);
        assert(!parseLockoutJson(bad, got));
    }
    assert(!parseLockoutJson(good + " ", got) && !parseLockoutJson("", got));
}

struct PowerCut {};

struct FakeDb {
    LoginRule rule, backup;
    bool marked = false, canMark = true;
    int stepsLeft = -1;   // then the power goes
    void step() { if (stepsLeft == 0) throw PowerCut{}; if (stepsLeft > 0) stepsLeft--; }
    bool haveBackup = false, readable = true, writable = true, canBackup = true, dropsWrite = false, mangles = false, forgets = false;
    int writes = 0, backups = 0;
    bool mark(bool on) { step(); if (canMark) marked = on; return canMark; }
    bool read(LoginRule &r) { step(); r = rule; return readable; }
    bool write(const LoginRule &r) {
        step();
        writes++;
        if (!writable) return false;
        if (!dropsWrite) rule = r;
        if (mangles && countOf(r, kPluginMechanism)) rule.mechs.pop_back();
        if (forgets && countOf(r, kPluginMechanism)) rule.rest.clear();
        return true;
    }
    bool loadBackup(LoginRule &r) { r = backup; return haveBackup; }
    bool saveBackup(const LoginRule &r) { step(); backups++; if (canBackup) { backup = r; haveBackup = true; } return canBackup; }
    bool replace(const LoginRule &in, const char *from, const char *to, LoginRule &out) {
        out = in;
        return countOf(in, from) == 1 && (*std::find(out.mechs.begin(), out.mechs.end(), from) = to, true);
    }
};

static LoginRule factory() {
    return { { "builtin:prelogin", "builtin:policy-banner", "loginwindow:login", "builtin:login-begin",
               "builtin:reset-password,privileged", "loginwindow:FDESupport,privileged", "builtin:forward-login,privileged",
               "builtin:auto-login,privileged", "builtin:authenticate,privileged", "builtin:login-success",
               "loginwindow:success", "HomeDirMechanism:login,privileged", "HomeDirMechanism:status", "MCXMechanism:login",
               "CryptoTokenKit:login", "loginwindow:done" }, "shared=1\ntries=10000\n", "" };
}

static void testLoginRule() {
    const auto stock = factory().mechs;
    auto on = stock;
    on[2] = kPluginMechanism;
    {   // what the settings show as on, as off, and as not decided
        FakeDb d;
        LoginRule r = factory(), original;
        assert(kindOf(d, r, original) == RuleKind::Apple);
        r.mechs = on; assert(kindOf(d, r, original) == RuleKind::Ours && original.mechs == stock);
        r.mechs.erase(r.mechs.begin() + 8); assert(kindOf(d, r, original) == RuleKind::Bad);   // our screen, and nobody checks the password
        r.mechs = on; r.mechs.push_back(kNativeMechanism); assert(kindOf(d, r, original) == RuleKind::Bad);
        r.mechs.clear(); assert(kindOf(d, r, original) == RuleKind::Bad);
    }
    {
        FakeDb d; d.rule = factory();
        assert(is(disablePlugin(d), "") && d.writes == 0);   // nothing to undo: nothing written
        assert(is(enablePlugin(d), "") && d.rule.mechs == on && d.backup.mechs == stock && d.writes == 1);
        assert(is(enablePlugin(d), "") && d.writes == 1 && d.backups == 1 && d.backup.mechs == stock);
        assert(is(disablePlugin(d), "") && d.rule.mechs == stock);
        assert(is(enablePlugin(d), "") && d.backups == 1);
    }
    {   // a backup that holds the plugin, or nothing, is no backup; the rule itself still leads back
        FakeDb d; d.rule = factory(); d.rule.mechs = on; d.backup = d.rule; d.haveBackup = true;
        assert(is(enablePlugin(d), "") && d.backup.mechs == stock && d.writes == 0);
        d.backup.mechs = on;
        assert(is(disablePlugin(d), "") && d.rule.mechs == stock);
        d.rule.mechs = on; d.haveBackup = false;
        assert(is(disablePlugin(d), "") && d.rule.mechs == stock);
    }
    {   // what others put into the rule since is not ours to take out; the first backup stays what it was
        FakeDb d; d.rule = factory();
        assert(is(enablePlugin(d), "") && !d.marked);
        d.rule.mechs.insert(d.rule.mechs.begin() + 1, "New:policy");
        d.rule.rest += "timeout=300\n";
        assert(is(enablePlugin(d), "") && d.backups == 1 && d.writes == 1);
        assert(is(disablePlugin(d), "") && countOf(d.rule, "New:policy") == 1 && isOriginal(d.rule));
        assert(d.rule.mechs.size() == stock.size() + 1 && d.rule.rest == "shared=1\ntries=10000\ntimeout=300\n");
        assert(is(enablePlugin(d), "") && d.backups == 1 && d.backup.mechs == stock);
        assert(is(disablePlugin(d), ""));
    }
    for (int kind = 0; kind < 4; kind++) {   // read, and no good any more: now the backup, if that is one
        FakeDb d; d.backup = factory(); d.haveBackup = true; d.rule = factory();
        auto &m = d.rule.mechs;
        if (kind == 0) m.clear();
        if (kind == 1) m[2] = "builtin:nothing";
        if (kind == 2) m.insert(m.begin() + 2, kPluginMechanism);
        if (kind == 3) m[2] = m[3] = kPluginMechanism;
        const auto bad = m;
        d.haveBackup = false; assert(is(disablePlugin(d), "backup_invalid") && d.writes == 0 && d.rule.mechs == bad);
        d.haveBackup = true;  d.readable = false; assert(is(disablePlugin(d), "authdb_unreadable") && d.writes == 0);
        d.readable = true;    assert(is(disablePlugin(d), "") && d.rule.mechs == stock);
    }
    {   // the power goes at every step in turn: the next start finds Apple's rule, or the mark, or a rule that was read back
        int cuts = 0;
        for (int n = 0; ; n++) {
            FakeDb d; d.rule = factory(); d.stepsLeft = n;
            try { assert(is(enablePlugin(d), "")); assert(!d.marked && d.rule.mechs == on); break; } catch (PowerCut) { cuts++; }
            assert(d.marked ? isOriginal(d.backup) && d.haveBackup : d.rule.mechs == stock);
            d.stepsLeft = -1;
            assert(is(disablePlugin(d), "") && !d.marked && d.rule.mechs == stock && d.rule.rest == factory().rest);
        }
        assert(cuts == 6);   // read, backup, mark, write, read back, mark off
    }
    for (int kind = 0; kind < 5; kind++) {   // rules we do not understand are left alone
        FakeDb d; d.rule = factory();
        auto &m = d.rule.mechs;
        if (kind == 0) m.clear();
        if (kind == 1) m.erase(m.begin() + 2);
        if (kind == 2) m.push_back(kNativeMechanism);
        if (kind == 3) m.erase(m.begin() + 8);
        if (kind == 4) m.push_back("OPDUnlockPlugin:other");
        assert(is(enablePlugin(d), "authdb_unexpected") && d.writes == 0 && d.backups == 0);
    }
    {
        FakeDb d; d.rule = factory(); d.readable = false;
        assert(is(enablePlugin(d), "authdb_unreadable") && is(disablePlugin(d), "authdb_unreadable") && d.writes == 0);
    }
    { FakeDb d; d.rule = factory(); d.canBackup = false; assert(is(enablePlugin(d), "backup_failed") && d.writes == 0); }
    { FakeDb d; d.rule = factory(); d.dropsWrite = true; assert(is(enablePlugin(d), "authdb_write_failed") && d.rule.mechs == stock); }
    { FakeDb d; d.rule = factory(); d.mangles = true; assert(is(enablePlugin(d), "authdb_write_failed") && d.rule.mechs == stock); }
    { FakeDb d; d.rule = factory(); d.forgets = true; assert(is(enablePlugin(d), "authdb_write_failed") && d.rule.rest == factory().rest && !d.marked); }
    { FakeDb d; d.rule = factory(); d.canMark = false; assert(is(enablePlugin(d), "backup_failed") && d.writes == 0); }
    { FakeDb d; d.rule = factory(); d.writable = false; assert(is(enablePlugin(d), "rollback_failed") && d.rule.mechs == stock && d.marked); }
    { FakeDb d; d.rule = factory(); d.rule.mechs = on; d.writable = false; assert(is(disablePlugin(d), "authdb_write_failed")); }
}

static void testGuardAlive() {
    assert(isGuardAlive("B-2", "B-2\n", 0, "B-2 ok 0\n") && isGuardAlive("B-2", "B-2\n", 15, "B-2 shown 1\n"));
    assert(!isGuardAlive("B-2", "B-2\n", 16, "B-2 ok 0\n") && !isGuardAlive("B-2", "B-2\n", -9, "B-2 ok 0\n"));   // it stopped
    assert(!isGuardAlive("B-2", "B-1\n", 1, "B-2 ok 0\n") && !isGuardAlive("B-2", "", 1, "B-2 ok 0\n"));
    assert(!isGuardAlive("B-2", "B-2\n", 1, "B-1 tried 0\n") && !isGuardAlive("", "\n", 1, " ok 0\n"));           // still putting the last start right
}

static void testPeers() {
    const PeerFacts host { 92, kLoginHostPath, true, true, 0 }, app { 501, kSettingsAppPath, false, true, 501 };
    assert(roleOf(host) == PeerRole::LoginHost && roleOf(app) == PeerRole::Settings);
    PeerFacts p = host; p.appleSigned = false; assert(roleOf(p) == PeerRole::None);
    p = host; p.uid = 501; assert(roleOf(p) == PeerRole::None);
    p = host; p.path = "/tmp/SecurityAgent.bundle/SecurityAgentHelper-arm64"; assert(roleOf(p) == PeerRole::None);
    p = app; p.rootOwned = false; assert(roleOf(p) == PeerRole::None);
    p = app; p.uid = 502; assert(roleOf(p) == PeerRole::None);
    p = app; p.consoleUid = 0; assert(roleOf(p) == PeerRole::None);
    p = app; p.path = "~/WujiTouch.app/Contents/MacOS/WujiTouch"; assert(roleOf(p) == PeerRole::None);
    p = app; p.uid = 0; p.path = "/bin/sh"; assert(roleOf(p) == PeerRole::None);
    for (const char *c : { "verify_pin", "verify_pattern", "verify_native", "touch_acquire" })
        assert(mayAsk(PeerRole::LoginHost, c) && !mayAsk(PeerRole::Settings, c) && !mayAsk(PeerRole::None, c));
    for (const char *c : { "setup_pin", "setup_pattern", "enable_authdb", "disable_authdb", "reset_lockout" })
        assert(!mayAsk(PeerRole::LoginHost, c) && mayAsk(PeerRole::Settings, c) && !mayAsk(PeerRole::None, c));
    assert(!mayAsk(PeerRole::None, "status") && !mayAsk(PeerRole::Settings, "") && !mayAsk(PeerRole::Settings, "anything"));
}

static void testLines() {
    int fd[2];
    auto open = [&] { assert(socketpair(AF_UNIX, SOCK_STREAM, 0, fd) == 0); };
    auto shut = [&] { close(fd[0]); close(fd[1]); };
    std::string got;
    open();
    assert(writeLine(fd[0], "{\"cmd\":\"status\"}", monotonicMs() + 500) && readLine(fd[1], got, monotonicMs() + 500));
    assert(got == "{\"cmd\":\"status\"}");
    const std::string full(kMaxLine, 'x');
    assert(writeLine(fd[0], full, monotonicMs() + 500) && readLine(fd[1], got, monotonicMs() + 500) && got == full);
    assert(writeLine(fd[0], full + "x", monotonicMs() + 500) && !readLine(fd[1], got, monotonicMs() + 500) && got.empty());
    shut(); open();
    assert(writeLine(fd[0], "a\nb", monotonicMs() + 500) && !readLine(fd[1], got, monotonicMs() + 500));   // two at once
    shut(); open();
    assert(send(fd[0], "half", 4, 0) == 4);
    shutdown(fd[0], SHUT_WR);
    assert(!readLine(fd[1], got, monotonicMs() + 500) && got.empty());   // no newline: not a request
    shut(); open();
    int64_t t = monotonicMs();
    assert(!readLine(fd[1], got, t + 200) && monotonicMs() - t < 400);   // silent
    std::thread drip([&] { for (int i = 0; i < 12; i++) { (void)!send(fd[0], "x", 1, MSG_NOSIGNAL); usleep(50000); } });
    t = monotonicMs();
    assert(!readLine(fd[1], got, t + 300) && monotonicMs() - t < 450);   // a byte now and then does not stretch it
    drip.join();
    shut(); open();
    t = monotonicMs();
    assert(!writeLine(fd[0], std::string(8u << 20, 'x'), t + 200) && monotonicMs() - t < 450);   // nobody reads
    shut();
}

static void testWithin() {   // a directory that never answers holds nobody up, and its late answer hurts nobody
    int64_t t = monotonicMs();
    assert(within(5000, 1, [] { return 2; }) == 2 && monotonicMs() - t < 1000);
    std::string secret(100, 's');
    t = monotonicMs();
    assert(within(100, std::string("none"), [secret] { usleep(400000); return secret; }) == "none" && monotonicMs() - t < 300);
    assert(within(0, 1, [] { return 2; }) == 1);
    usleep(500000);
}

struct FakeEngine { int values = 0, results = 0, answers = 0; bool takesValues = true, takesResult = true; };

static void testGate() {
    using Gate = EngineGate<FakeEngine *, int>;
    using Hand = Gate::Hand;
    const int host = 0;
    auto hand = [](Gate &g) {
        return g.hand([](FakeEngine *e, const int *) { e->values++; return e->takesValues; },
                      [](FakeEngine *e, const int *) { e->results++; return e->takesResult; });
    };
    auto answer = [](Gate &g) { g.answer([](FakeEngine *e, const int *) { e->answers++; }); };
    {   // values refused: again. Handed over: once, also when the host then says no.
        for (bool taken : { true, false }) {
            FakeEngine e; Gate g; g.open(&e, &host);
            e.takesValues = false; assert(hand(g) == Hand::TryAgain && e.results == 0 && !g.isSubmitted() && g.isOpen());
            e.takesValues = true; e.takesResult = taken;
            assert(hand(g) == (taken ? Hand::Yes : Hand::Refused) && g.isSubmitted());
            e.takesResult = true; assert(hand(g) == Hand::Refused && e.results == 1 && e.values == 2);
        }
    }
    {   // the host ends the run from inside SetResult: known as submitted by then, and the engine is left alone afterwards
        FakeEngine e; Gate g; g.open(&e, &host);
        g.hand([](FakeEngine *, const int *) { return true; }, [&](FakeEngine *, const int *) { assert(g.isSubmitted() && g.forget()); return true; });
        assert(!g.isOpen()); answer(g); assert(e.answers == 0);
    }
    {   // Deactivate: one answer, when asked for, and nothing else any more
        FakeEngine e; Gate g; g.open(&e, &host);
        answer(g); assert(e.answers == 0);
        assert(g.close() && !g.close() && !g.isOpen() && hand(g) == Hand::Refused && e.values == 0);
        answer(g); answer(g); assert(e.answers == 1);
    }
    {   // Destroy before the window was gone: the answer is not wanted any more
        FakeEngine e; Gate g; g.open(&e, &host);
        assert(g.close() && !g.forget()); answer(g); assert(e.answers == 0 && hand(g) == Hand::Refused);
        Gate never; assert(!never.isOpen() && !never.close() && hand(never) == Hand::Refused); answer(never);
    }
    {   // the time runs out, the user tries again, and the first answer comes after all
        Attempt a; const unsigned first = a.begin();
        assert(a.isCurrent(first) && a.end(first) && !a.isCurrent(first) && !a.end(first));
        const unsigned second = a.begin();
        assert(!a.end(first) && a.isCurrent(second) && a.end(second) && !a.end(second));
    }
}

static void testPresence() {
    const uint64_t now = 1766480000;
    for (bool tried : { false, true }) for (bool asleep : { false, true }) {
        const uint64_t s = OPDPresenceState(now, asleep, tried);
        assert((s & 1) == tried && (s >> 1 & 1) == asleep && s / 4 == now && OPDPresenceIsFresh(s, now) && OPDPresenceIsFresh(s, now + 3) && !OPDPresenceIsFresh(s, now + 4));
        assert(!OPDPresenceIsFresh(s, now - 4));   // the clock was set back
    }
    assert(!OPDPresenceIsFresh(0, now) && !OPDPresenceIsFresh(0, 0) && !OPDPresenceIsFresh(3, 2));
}

int main() {
    testSecrets();
    testNewPassword();
    testCountFile();
    testLoginRule();
    testGuardAlive();
    testPeers();
    testLines();
    testWithin();
    testGate();
    testPresence();
    std::puts("PASS: flow_test (secrets + count, new system password, login rule + power cuts, guard, peers, socket lines, time limits, host gate, presence)");
}
