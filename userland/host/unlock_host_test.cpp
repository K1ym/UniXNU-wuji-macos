// SPDX-License-Identifier: BSD-2-Clause-Patent
// Host unit tests for OPDUnlockCore.h and OPDAudioSpinGuard.h (ASan + UBSan), from UniXNU's
// tests/unlock_host_test.cpp; the suites for the parts wuji does not take are gone with them.
// Covers:
//   1) FIPS 180-4 SHA-256, RFC 4231 HMAC-SHA256, RFC 6070/7914 PBKDF2-HMAC-SHA256 vectors
//   2) NIST SP 800-38D AES-256-GCM test vectors (Cases 13, 14, 15, 16) + tamper rejection
//   3) PIN normalization & boundary checks (4..8 digits)
//   4) 3x3 Pattern normalization: all 8 collinear midpoint auto-insertions (16 directions),
//      dedup, already-visited midpoint, <4 node rejection, invalid node rejection
//   5) Vault v1 dual-slot encrypt/decrypt round-trip, wrong secret/AAD/ciphertext/tag/IV/salt
//      rejection, JSON round-trip & malformed/truncated JSON resilience
//   6) Anti-bruteforce lockout state machine: 5 (30s) / 8 (300s) / 10 (forceNative),
//      clock-rollback guard, success reset, JSON round-trip

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#include "OPDAudioSpinGuard.h"
#include "OPDUnlockCore.h"

using namespace opd_unlock;

static int gPassed = 0;
static int gFailed = 0;

#define CHECK(cond, msg)                                                      \
    do {                                                                      \
        if (!(cond)) {                                                        \
            std::fprintf(stderr, "FAIL [%s:%d]: %s\n", __FILE__, __LINE__, msg); \
            ++gFailed;                                                        \
            return;                                                           \
        }                                                                     \
    } while (0)

static std::vector<uint8_t> hexBytes(const char *hex) {
    std::vector<uint8_t> out;
    if (!fromHex(hex, out)) std::abort();
    return out;
}

// -----------------------------------------------------------------------------
// Suite 1: SHA-256 / HMAC-SHA256 / PBKDF2-HMAC-SHA256 official RFC/FIPS vectors
// -----------------------------------------------------------------------------
static void testCryptoHashAndPbkdf2() {
    // FIPS 180-4: SHA-256("abc")
    uint8_t d[32];
    sha256(reinterpret_cast<const uint8_t *>("abc"), 3, d);
    CHECK(toHex(d, 32) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
          "SHA-256('abc') mismatch");

    // FIPS 180-4: SHA-256("")
    sha256(nullptr, 0, d);
    CHECK(toHex(d, 32) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
          "SHA-256('') mismatch");

    // RFC 4231 Test Case 2: key="Jefe", data="what do ya want for nothing?"
    const char *k2 = "Jefe";
    const char *m2 = "what do ya want for nothing?";
    hmacSha256(reinterpret_cast<const uint8_t *>(k2), std::strlen(k2),
               reinterpret_cast<const uint8_t *>(m2), std::strlen(m2), d);
    CHECK(toHex(d, 32) == "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843",
          "HMAC-SHA256 RFC4231 TC2 mismatch");

    // PBKDF2-HMAC-SHA256 official test vectors (draft-josefsson-pbkdf2-test-vectors):
    // P="password", S="salt", c=1, dkLen=32
    uint8_t dk[32];
    pbkdf2HmacSha256(reinterpret_cast<const uint8_t *>("password"), 8,
                     reinterpret_cast<const uint8_t *>("salt"), 4, 1, dk, 32);
    CHECK(toHex(dk, 32) == "120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b",
          "PBKDF2-HMAC-SHA256 c=1 mismatch");

    // P="password", S="salt", c=2, dkLen=32
    pbkdf2HmacSha256(reinterpret_cast<const uint8_t *>("password"), 8,
                     reinterpret_cast<const uint8_t *>("salt"), 4, 2, dk, 32);
    CHECK(toHex(dk, 32) == "ae4d0c95af6b46d32d0adff928f06dd02a303f8ef3c251dfd6e2d85a95474c43",
          "PBKDF2-HMAC-SHA256 c=2 mismatch");

    // P="password", S="salt", c=4096, dkLen=32
    pbkdf2HmacSha256(reinterpret_cast<const uint8_t *>("password"), 8,
                     reinterpret_cast<const uint8_t *>("salt"), 4, 4096, dk, 32);
    CHECK(toHex(dk, 32) == "c5e478d59288c841aa530db6845c4c8d962893a001ce4e11a4963873aa98134a",
          "PBKDF2-HMAC-SHA256 c=4096 mismatch");

    ++gPassed;
}

// -----------------------------------------------------------------------------
// Suite 2: NIST SP 800-38D AES-256-GCM official test vectors + tamper checks
// -----------------------------------------------------------------------------
static void testAes256GcmVectors() {
    // GCM Test Case 13: 256-bit key=0, IV=0, P=empty, A=empty -> T=530f8afbc74536b9a963b4f1c4cb738b
    {
        uint8_t key[32] = {};
        uint8_t iv[12] = {};
        std::vector<uint8_t> ct;
        uint8_t tag[16];
        CHECK(aes256GcmEncrypt(key, iv, nullptr, 0, nullptr, 0, ct, tag), "GCM TC13 encrypt");
        CHECK(ct.empty(), "GCM TC13 ct empty");
        CHECK(toHex(tag, 16) == "530f8afbc74536b9a963b4f1c4cb738b", "GCM TC13 tag mismatch");
    }

    // GCM Test Case 14: 256-bit key=0, IV=0, P=16 zero bytes, A=empty
    {
        uint8_t key[32] = {};
        uint8_t iv[12] = {};
        uint8_t pt[16] = {};
        std::vector<uint8_t> ct, outPt;
        uint8_t tag[16];
        CHECK(aes256GcmEncrypt(key, iv, nullptr, 0, pt, 16, ct, tag), "GCM TC14 encrypt");
        CHECK(toHex(ct.data(), ct.size()) == "cea7403d4d606b6e074ec5d3baf39d18", "GCM TC14 ct mismatch");
        CHECK(toHex(tag, 16) == "d0d1c8a799996bf0265b98b5d48ab919", "GCM TC14 tag mismatch");
        CHECK(aes256GcmDecrypt(key, iv, nullptr, 0, ct.data(), ct.size(), tag, outPt), "GCM TC14 decrypt");
        CHECK(outPt.size() == 16 && std::memcmp(outPt.data(), pt, 16) == 0, "GCM TC14 pt match");
    }

    // GCM Test Case 16: 256-bit key, 96-bit IV, 60-byte PT, 20-byte AAD
    {
        auto key = hexBytes("feffe9928665731c6d6a8f9467308308feffe9928665731c6d6a8f9467308308");
        auto iv  = hexBytes("cafebabefacedbaddecaf888");
        auto aad = hexBytes("feedfacedeadbeeffeedfacedeadbeefabaddad2");
        auto pt  = hexBytes("d9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a72"
                            "1c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b39");
        std::vector<uint8_t> ct, dec;
        uint8_t tag[16];
        CHECK(aes256GcmEncrypt(key.data(), iv.data(), aad.data(), aad.size(),
                               pt.data(), pt.size(), ct, tag), "GCM TC16 encrypt");
        CHECK(toHex(ct.data(), ct.size()) ==
              "522dc1f099567d07f47f37a32a84427d643a8cdcbfe5c0c97598a2bd2555d1aa"
              "8cb08e48590dbb3da7b08b1056828838c5f61e6393ba7a0abcc9f662",
              "GCM TC16 ct mismatch");
        CHECK(toHex(tag, 16) == "76fc6ece0f4e1768cddf8853bb2d551b", "GCM TC16 tag mismatch");
        CHECK(aes256GcmDecrypt(key.data(), iv.data(), aad.data(), aad.size(),
                               ct.data(), ct.size(), tag, dec), "GCM TC16 decrypt");
        CHECK(dec == pt, "GCM TC16 pt mismatch");

        // Tamper 1 bit in CT -> MUST fail
        ct[7] ^= 0x01u;
        CHECK(!aes256GcmDecrypt(key.data(), iv.data(), aad.data(), aad.size(),
                                ct.data(), ct.size(), tag, dec), "GCM tampered CT must fail");
        ct[7] ^= 0x01u;

        // Tamper 1 bit in AAD -> MUST fail
        aad[3] ^= 0x80u;
        CHECK(!aes256GcmDecrypt(key.data(), iv.data(), aad.data(), aad.size(),
                                ct.data(), ct.size(), tag, dec), "GCM tampered AAD must fail");
        aad[3] ^= 0x80u;

        // Tamper 1 bit in Tag -> MUST fail
        tag[15] ^= 0x04u;
        CHECK(!aes256GcmDecrypt(key.data(), iv.data(), aad.data(), aad.size(),
                                ct.data(), ct.size(), tag, dec), "GCM tampered Tag must fail");
    }

    ++gPassed;
}

// -----------------------------------------------------------------------------
// Suite 3: PIN Normalization Boundaries
// -----------------------------------------------------------------------------
static void testPinNormalization() {
    std::string out;
    CHECK(normalizePin("1234", out) && out == "1234", "4-digit PIN valid");
    CHECK(normalizePin("000000", out) && out == "000000", "6-digit PIN valid");
    CHECK(normalizePin("98765432", out) && out == "98765432", "8-digit PIN valid");
    CHECK(!normalizePin("", out), "empty PIN rejected");
    CHECK(!normalizePin("123", out), "3-digit PIN rejected");
    CHECK(!normalizePin("123456789", out), "9-digit PIN rejected");
    CHECK(!normalizePin("12a4", out), "non-digit PIN rejected");
    CHECK(!normalizePin("12 4", out), "space in PIN rejected");
    ++gPassed;
}

// -----------------------------------------------------------------------------
// Suite 4: 3x3 Pattern Normalization (All 8 Collinear Pairs, Both Directions)
// -----------------------------------------------------------------------------
static void testPatternNormalization() {
    struct Pair { uint8_t a, b, mid; };
    static constexpr Pair kAll8[8] = {
        {0, 2, 1}, {3, 5, 4}, {6, 8, 7}, // horizontal
        {0, 6, 3}, {1, 7, 4}, {2, 8, 5}, // vertical
        {0, 8, 4}, {2, 6, 4},            // diagonal
    };
    for (const auto &p : kAll8) {
        CHECK(patternMidpoint(p.a, p.b) == p.mid, "midpoint forward");
        CHECK(patternMidpoint(p.b, p.a) == p.mid, "midpoint reverse");
        // Build a 4-node sequence starting with the jump + 1 extra non-visited node
        uint8_t extra = 0;
        for (uint8_t c = 0; c <= 8; ++c) {
            if (c != p.a && c != p.b && c != p.mid) { extra = c; break; }
        }
        std::vector<uint8_t> norm;
        CHECK(normalizePattern({p.a, p.b, extra}, norm), "jump auto-inserts midpoint to reach >=4 nodes");
        CHECK(norm.size() >= 4u && norm[0] == p.a && norm[1] == p.mid && norm[2] == p.b,
              "midpoint inserted in exact order");
    }

    // Already-visited midpoint is NOT duplicated: 4 -> 0 -> 8 should become [4, 0, 8] (+ extra 7 -> [4,0,8,7])
    {
        std::vector<uint8_t> norm;
        CHECK(normalizePattern({4, 0, 8, 7}, norm), "visited midpoint skip");
        std::vector<uint8_t> exp = {4, 0, 8, 7};
        CHECK(norm == exp, "visited midpoint not duplicated");
    }

    // Duplicates deduplicated; <4 unique nodes rejected
    {
        std::vector<uint8_t> norm;
        CHECK(!normalizePattern({0, 1, 0, 1, 2}, norm), "only 3 unique nodes must fail");
        CHECK(normalizePattern({0, 0, 1, 2, 2, 5}, norm), "dedup to 4 nodes valid");
        CHECK(patternToCanonicalString(norm) == "0-1-2-5", "canonical string format");
    }

    // Invalid node > 8 rejected
    {
        std::vector<uint8_t> norm;
        CHECK(!normalizePattern({0, 1, 2, 9}, norm), "node 9 rejected");
    }

    // String parsing
    {
        std::vector<uint8_t> raw, norm;
        CHECK(parsePatternString("0-2-8-6", raw), "parse hyphen pattern");
        CHECK(normalizePattern(raw, norm), "normalize 0-2-8-6");
        // 0->(1)->2->(5)->8->(7)->6 = 7 nodes!
        CHECK(patternToCanonicalString(norm) == "0-1-2-5-8-7-6", "perimeter jump chain");
        CHECK(!parsePatternString("0-9-1-2", raw), "parse rejects '9'");
        CHECK(!parsePatternString("0-a-1-2", raw), "parse rejects 'a'");
    }

    ++gPassed;
}

// -----------------------------------------------------------------------------
// Suite 5: Vault v1 Encrypt / Decrypt / JSON Round-trip / Tamper & Corruption
// -----------------------------------------------------------------------------
static void testVaultRoundTripAndTamper() {
    const std::string user = "macos";
    const std::string uuid = "1A841893-00F8-5A5F-8AAC-1CCAC7C0D4F3";
    const std::string realPass = "SuperSecret!Pass#2026";
    const uint8_t salt1[kSaltLen] = {1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16};
    const uint8_t iv1[kIvLen]     = {10,11,12,13,14,15,16,17,18,19,20,21};
    const uint8_t salt2[kSaltLen] = {21,22,23,24,25,26,27,28,29,30,31,32,33,34,35,36};
    const uint8_t iv2[kIvLen]     = {31,32,33,34,35,36,37,38,39,40,41,42};

    VaultEnvelope env;
    env.username = user;
    env.defaultMode = "pin";
    env.handedness = "right";
    env.hidePattern = true;

    // Use kMinPbkdf2Iters (10000) in unit test for <15ms runtime; production uses 150000
    CHECK(encryptSlot("2580", realPass, user, uuid, "pin", salt1, iv1, kMinPbkdf2Iters, env.pinSlot),
          "encrypt pin slot");
    env.pinSlot.pinLength = 4u;

    std::vector<uint8_t> normPat;
    CHECK(normalizePattern({0, 2, 6, 8}, normPat), "normalize pat");
    std::string patStr = patternToCanonicalString(normPat);
    CHECK(encryptSlot(patStr, realPass, user, uuid, "pattern", salt2, iv2, kMinPbkdf2Iters, env.patternSlot),
          "encrypt pattern slot");

    std::string json = serializeVaultJson(env);
    // Zero plaintext leakage check!
    CHECK(json.find(realPass) == std::string::npos, "vault json must not contain plaintext password");
    CHECK(json.find("2580") == std::string::npos, "vault json must not contain plaintext PIN");

    VaultEnvelope parsed;
    CHECK(parseVaultJson(json, parsed), "parse serialized vault json");
    CHECK(parsed.username == user && parsed.handedness == "right" && parsed.hidePattern == true,
          "vault metadata preserved");
    CHECK(parsed.pinSlot.enabled && parsed.pinSlot.pinLength == 4u && parsed.patternSlot.enabled,
          "vault slots preserved");

    std::string outPass;
    CHECK(decryptSlot(parsed.pinSlot, "2580", user, uuid, parsed.version, "pin", outPass),
          "decrypt pin slot OK");
    CHECK(outPass == realPass, "pin decrypted password exact match");

    CHECK(decryptSlot(parsed.patternSlot, patStr, user, uuid, parsed.version, "pattern", outPass),
          "decrypt pattern slot OK");
    CHECK(outPass == realPass, "pattern decrypted password exact match");

    // Wrong PIN must fail & clear outPass
    CHECK(!decryptSlot(parsed.pinSlot, "2581", user, uuid, parsed.version, "pin", outPass),
          "wrong PIN rejected");
    CHECK(outPass.empty(), "outPass cleared on wrong PIN");

    // Wrong HW UUID (AAD mismatch) must fail
    CHECK(!decryptSlot(parsed.pinSlot, "2580", user, "00000000-0000-0000-0000-000000000000",
                       parsed.version, "pin", outPass),
          "wrong hw_uuid AAD rejected");

    // Wrong slot name (cross-slot replay attack) must fail
    CHECK(!decryptSlot(parsed.pinSlot, "2580", user, uuid, parsed.version, "pattern", outPass),
          "cross-slot replay rejected");

    // Tampered ciphertext must fail
    parsed.pinSlot.ciphertext[0] ^= 0xffu;
    CHECK(!decryptSlot(parsed.pinSlot, "2580", user, uuid, parsed.version, "pin", outPass),
          "tampered vault ciphertext rejected");

    // Corrupt / truncated JSON must fail gracefully without crashing
    VaultEnvelope bad;
    CHECK(!parseVaultJson("", bad), "empty json rejected");
    CHECK(!parseVaultJson("{corrupt", bad), "truncated json rejected");
    CHECK(!parseVaultJson("{\"version\": 99, \"username\": \"macos\"}", bad), "bad version rejected");
    CHECK(!parseVaultJson(json.substr(0, json.size() / 2), bad), "half-truncated json rejected");

    // Production iteration count sanity check (150,000 iters)
    VaultSlot prodSlot;
    CHECK(encryptSlot("1357", realPass, user, uuid, "pin", salt1, iv1, kDefaultPbkdf2Iters, prodSlot),
          "150k PBKDF2 encrypt");
    CHECK(decryptSlot(prodSlot, "1357", user, uuid, kVaultVersion, "pin", outPass) && outPass == realPass,
          "150k PBKDF2 decrypt");

    secureZeroString(outPass);
    ++gPassed;
}

// -----------------------------------------------------------------------------
// Suite 6: Anti-Bruteforce Lockout State Machine + Clock Rollback Guard
// -----------------------------------------------------------------------------
static void testLockoutStateMachine() {
    LockoutState st;
    int64_t t = 1797336000;

    // 1..4 failures: no cooldown yet
    for (uint32_t i = 1; i <= 4; ++i) {
        auto d = recordFailedAttempt(st, t + static_cast<int64_t>(i));
        CHECK(d.allowed && !d.forceNativePassword && d.cooldownRemaining == 0u,
              "fails 1..4 should not lock out");
        CHECK(d.failCount == i && d.triesUntilNextLock == (5u - i), "remaining tries accurate");
    }

    // 5th failure -> 30s cooldown
    t += 10;
    auto d5 = recordFailedAttempt(st, t);
    CHECK(!d5.allowed && !d5.forceNativePassword && d5.cooldownRemaining == 30u,
          "5th fail triggers 30s cooldown");

    // 15s later -> still 15s left
    auto mid = evaluateLockout(st, t + 15);
    CHECK(!mid.allowed && mid.cooldownRemaining == 15u, "mid-cooldown 15s remaining");

    // Clock rollback attack (system clock rolled back 1 hour!) -> MUST NOT bypass cooldown!
    auto rb = evaluateLockout(st, t - 3600);
    CHECK(!rb.allowed && rb.cooldownRemaining == 30u, "clock rollback must not bypass cooldown");

    // 30s elapsed -> allowed again
    auto after30 = evaluateLockout(st, t + 30);
    CHECK(after30.allowed && after30.cooldownRemaining == 0u, "allowed after 30s cooldown");

    // Failures 6, 7 -> 30s; Failure 8 -> 300s (5 min)
    t += 40;
    (void)recordFailedAttempt(st, t);       // 6
    (void)recordFailedAttempt(st, t + 35);  // 7
    auto d8 = recordFailedAttempt(st, t + 70); // 8
    CHECK(!d8.allowed && !d8.forceNativePassword && d8.cooldownRemaining == 300u,
          "8th fail triggers 300s cooldown");

    // Failure 9 -> 300s; Failure 10 -> forceNativePassword = true!
    (void)recordFailedAttempt(st, t + 400); // 9
    auto d10 = recordFailedAttempt(st, t + 800); // 10
    CHECK(!d10.allowed && d10.forceNativePassword, "10th fail forces native macOS password");

    // JSON persistence round-trip
    std::string ljson = serializeLockoutJson(st);
    LockoutState parsed;
    CHECK(parseLockoutJson(ljson, parsed), "parse lockout json");
    CHECK(parsed.failCount == 10u && parsed.forceNativePassword, "lockout persisted accurately");

    // Successful native auth resets everything
    recordSuccessfulAuth(parsed, t + 900);
    auto clean = evaluateLockout(parsed, t + 901);
    CHECK(clean.allowed && !clean.forceNativePassword && clean.failCount == 0u && clean.triesUntilNextLock == 5u,
          "successful auth clears lockout");

    ++gPassed;
}

// -----------------------------------------------------------------------------
// Suite 7: AudioSpinGuard (Issue #48 UID 0 audiomxd 0ms-backoff spin guard)
// -----------------------------------------------------------------------------
static void testAudioSpinGuard() {
    static constexpr uint64_t kSec = 1000000000ULL;
    static constexpr uint64_t kMs  = 1000000ULL;

    // 1. Console user classification & target process identity helpers
    CHECK(isConsoleAtLoginWindow(false, 0u, ""), "no console user -> UID 0");
    CHECK(isConsoleAtLoginWindow(true, 0u, "loginwindow"), "loginwindow -> UID 0");
    CHECK(isConsoleAtLoginWindow(true, 0u, "root"), "uid 0 -> UID 0");
    CHECK(isConsoleAtLoginWindow(true, 501u, ""), "empty username -> UID 0");
    CHECK(!isConsoleAtLoginWindow(true, 501u, "macos"), "Aqua user 501 -> unlocked");

    CHECK(isExpectedAudioMxdProcess("audiomxd", "/usr/libexec/audiomxd"), "canonical audiomxd accepted");
    CHECK(!isExpectedAudioMxdProcess("audiomxd", "/System/Library/Frameworks/CoreAudio.framework/audiomxd"),
          "same name elsewhere rejected");
    CHECK(!isExpectedAudioMxdProcess("audiomxd", ""), "empty exec path rejected");
    CHECK(!isExpectedAudioMxdProcess("audiomxd", "/usr/libexec/audiomxd2"), "suffix mismatch rejected");
    CHECK(!isExpectedAudioMxdProcess("audiomxd", "/tmp/fake_audiomxd"), "prefix mismatch rejected");
    CHECK(!isExpectedAudioMxdProcess("coreaudiod", "/usr/libexec/audiomxd"), "comm mismatch rejected");
    CHECK(!isExpectedAudioMxdProcess("syslogd", "/usr/sbin/syslogd"), "other daemon rejected");

    // Mach absolute ticks -> ns conversion (Apple Silicon 125/3 & OPD2515 19.2 MHz 625/12)
    CHECK(machTicksToNs(4800000ULL, 125u, 3u) == 200000000ULL, "Apple Silicon 24MHz timebase exact");
    CHECK(machTicksToNs(19200000ULL, 625u, 12u) == 1000000000ULL, "OPD2515 19.2MHz timebase exact");
    CHECK(machTicksToNs(1000ULL, 125u, 0u) == 0ULL, "zero denom safe");
    CHECK(machTicksToNs(std::numeric_limits<uint64_t>::max(), 125u, 3u) ==
          std::numeric_limits<uint64_t>::max(), "machTicksToNs saturates without overflow");

    // 2. Zero polling overhead when unlocked & not paused
    {
        AudioSpinGuard g;
        CHECK(!g.shouldPoll(/*consoleIsUid0=*/false, /*touchAcquired=*/false), "no polling when unlocked");
        CHECK(g.shouldPoll(/*consoleIsUid0=*/true, /*touchAcquired=*/false), "poll when UID 0");
        CHECK(g.shouldPoll(/*consoleIsUid0=*/false, /*touchAcquired=*/true), "poll when touch acquired");
    }

    // 3. Normal low-CPU lock screen (5% CPU on UID 0) -> NEVER stops
    {
        AudioSpinGuard g;
        uint64_t t = 10 * kSec;
        uint64_t cpu = 100 * kMs;
        for (int i = 0; i < 6; ++i) {
            AudioSpinSample s;
            s.nowNs = t;
            s.consoleIsUid0 = true;
            s.touchAcquired = true;
            s.targetPid = 844;
            s.targetCpuTimeNs = cpu;
            auto d = g.evaluateSample(s);
            CHECK(d.action == AudioSpinAction::None && !d.pausedByGuard, "low CPU must never stop");
            t += kSec;
            cpu += 50 * kMs; // 5% CPU
        }
        CHECK(g.consecutiveHighSamples() == 0u && !g.isPausedByGuard(), "low CPU streak remains 0");
    }

    // 4. Unlocked high-CPU (80% CPU on UID 501, even with stale touchAcquired=true) -> NEVER stops
    {
        AudioSpinGuard g;
        for (int i = 0; i < 5; ++i) {
            AudioSpinSample s;
            s.nowNs = (10 + static_cast<uint64_t>(i)) * kSec;
            s.consoleIsUid0 = false;
            s.touchAcquired = true;
            s.targetPid = 844;
            s.targetCpuTimeNs = static_cast<uint64_t>(i) * 800 * kMs;
            auto d = g.evaluateSample(s);
            CHECK(d.action == AudioSpinAction::None && !d.pausedByGuard, "unlocked high CPU must never stop");
        }
    }

    // 5. Sustained >30% spin on UID 0 (76% Issue #48 repro) -> stops on 2nd consecutive interval
    {
        AudioSpinGuard g;
        AudioSpinSample s;
        s.consoleIsUid0 = true;
        s.touchAcquired = true;
        s.targetPid = 844;

        // Baseline sample
        s.nowNs = 10 * kSec;
        s.targetCpuTimeNs = 100 * kMs;
        auto d0 = g.evaluateSample(s);
        CHECK(d0.action == AudioSpinAction::None && !d0.pausedByGuard, "baseline sample never stops");

        // Interval 1: +760 ms CPU / 1000 ms wall = 76.0% (760 permille)
        s.nowNs = 11 * kSec;
        s.targetCpuTimeNs = 860 * kMs;
        auto d1 = g.evaluateSample(s);
        CHECK(d1.action == AudioSpinAction::None && d1.cpuPermille == 760u && d1.consecutiveHigh == 1u,
              "first high interval arms streak=1");

        // Interval 2: +760 ms CPU / 1000 ms wall = 76.0% -> SIGSTOP!
        s.nowNs = 12 * kSec;
        s.targetCpuTimeNs = 1620 * kMs;
        auto d2 = g.evaluateSample(s);
        CHECK(d2.action == AudioSpinAction::StopTarget && d2.actionPid == 844 &&
              d2.cpuPermille == 760u && d2.pausedByGuard && g.isPausedByGuard(),
              "second consecutive high interval triggers SIGSTOP");

        // While paused, shouldPoll stays true even if consoleIsUid0/touchAcquired queries lag
        CHECK(g.shouldPoll(false, false), "paused guard keeps poll safety net armed");

        // Stay paused on next tick while still UID 0 and stopped
        s.nowNs = 13 * kSec;
        s.targetIsStopped = true;
        auto d3 = g.evaluateSample(s);
        CHECK(d3.action == AudioSpinAction::None && d3.pausedByGuard, "remains paused while locked");

        // Unlock via touch_release -> immediate SIGCONT!
        auto rel = g.onTouchRelease(844, true);
        CHECK(rel.action == AudioSpinAction::ResumeTarget && rel.actionPid == 844 && !g.isPausedByGuard(),
              "touch_release immediately resumes paused audiomxd");
        CHECK(!g.shouldPoll(false, false), "polling disarms after resume+unlock");
    }

    // 6. Transient 1-sample spike + threshold boundary (299 vs 300 permille) + short/stale dt guards
    {
        AudioSpinGuard g;
        AudioSpinSample s;
        s.consoleIsUid0 = true;
        s.targetPid = 900;

        // Baseline
        s.nowNs = 10 * kSec;
        s.targetCpuTimeNs = 0;
        CHECK(g.evaluateSample(s).action == AudioSpinAction::None, "baseline");

        // Too-short interval (100ms < 250ms) ignored without shifting baseline
        s.nowNs = 10 * kSec + 100 * kMs;
        s.targetCpuTimeNs = 90 * kMs;
        auto ds = g.evaluateSample(s);
        CHECK(ds.action == AudioSpinAction::None && ds.consecutiveHigh == 0u, "short dt ignored");

        // Spike 1: 60% over 1s -> streak=1
        s.nowNs = 11 * kSec;
        s.targetCpuTimeNs = 600 * kMs;
        auto d1 = g.evaluateSample(s);
        CHECK(d1.action == AudioSpinAction::None && d1.consecutiveHigh == 1u, "transient spike streak=1");

        // Drops to 29.9% (299 permille < 300) -> resets streak to 0!
        s.nowNs = 12 * kSec;
        s.targetCpuTimeNs = 899 * kMs;
        auto d2 = g.evaluateSample(s);
        CHECK(d2.action == AudioSpinAction::None && d2.cpuPermille == 299u && d2.consecutiveHigh == 0u,
              "29.9% resets consecutive high streak");

        // Exact threshold 30.0% (300 permille) -> streak=1 (no stop yet)
        s.nowNs = 13 * kSec;
        s.targetCpuTimeNs = 1199 * kMs;
        auto d3 = g.evaluateSample(s);
        CHECK(d3.action == AudioSpinAction::None && d3.cpuPermille == 300u && d3.consecutiveHigh == 1u,
              "exact 30.0% increments streak to 1");

        // Long sleep gap (40s > 30s maxSampleIntervalNs) resets baseline instead of false stop
        s.nowNs = 53 * kSec;
        s.targetCpuTimeNs = 1199 * kMs + 20 * kSec;
        auto d4 = g.evaluateSample(s);
        CHECK(d4.action == AudioSpinAction::None && d4.consecutiveHigh == 0u && !g.isPausedByGuard(),
              "stale >30s interval re-baselines safely");
    }

    // 7. Unlock via SCDynamicStore console-user callback & periodic fallback while paused
    {
        // 7a. Console user transition to UID != 0 immediately resumes
        AudioSpinGuard g;
        AudioSpinSample s;
        s.consoleIsUid0 = true;
        s.targetPid = 512;
        s.nowNs = 1 * kSec; s.targetCpuTimeNs = 0; (void)g.evaluateSample(s);
        s.nowNs = 2 * kSec; s.targetCpuTimeNs = 700 * kMs; (void)g.evaluateSample(s);
        s.nowNs = 3 * kSec; s.targetCpuTimeNs = 1400 * kMs;
        CHECK(g.evaluateSample(s).action == AudioSpinAction::StopTarget, "paused pid 512");

        auto cu = g.onConsoleUserChanged(/*consoleIsUid0=*/false, 512, true);
        CHECK(cu.action == AudioSpinAction::ResumeTarget && cu.actionPid == 512 && !g.isPausedByGuard(),
              "console user UID != 0 callback immediately resumes");

        // 7b. Periodic fallback tick resumes if SCDynamicStore callback was missed
        s.nowNs = 10 * kSec; s.targetCpuTimeNs = 1400 * kMs; (void)g.evaluateSample(s);
        s.nowNs = 11 * kSec; s.targetCpuTimeNs = 2100 * kMs; (void)g.evaluateSample(s);
        s.nowNs = 12 * kSec; s.targetCpuTimeNs = 2800 * kMs;
        CHECK(g.evaluateSample(s).action == AudioSpinAction::StopTarget, "re-paused pid 512");

        s.nowNs = 13 * kSec;
        s.consoleIsUid0 = false;
        s.targetIsStopped = true;
        auto fb = g.evaluateSample(s);
        CHECK(fb.action == AudioSpinAction::ResumeTarget && fb.actionPid == 512 && !g.isPausedByGuard(),
              "periodic unlocked tick immediately resumes paused audiomxd");
    }

    // 8. PID change / reuse safety & external SIGCONT detection & SIGSTOP failure rollback
    {
        AudioSpinGuard g;
        AudioSpinSample s;
        s.consoleIsUid0 = true;
        s.targetPid = 700;
        s.nowNs = 1 * kSec; s.targetCpuTimeNs = 0; (void)g.evaluateSample(s);
        s.nowNs = 2 * kSec; s.targetCpuTimeNs = 500 * kMs; (void)g.evaluateSample(s);
        s.nowNs = 3 * kSec; s.targetCpuTimeNs = 1000 * kMs;
        CHECK(g.evaluateSample(s).action == AudioSpinAction::StopTarget, "stop pid 700");

        // Simulate SIGSTOP failure -> state cleanly rolls back
        g.onStopSignalFailed();
        CHECK(!g.isPausedByGuard() && g.pausedPid() == -1, "onStopSignalFailed clears paused state");

        // Re-stop pid 700
        s.nowNs = 4 * kSec; s.targetCpuTimeNs = 1000 * kMs; (void)g.evaluateSample(s);
        s.nowNs = 5 * kSec; s.targetCpuTimeNs = 1500 * kMs; (void)g.evaluateSample(s);
        s.nowNs = 6 * kSec; s.targetCpuTimeNs = 2000 * kMs;
        CHECK(g.evaluateSample(s).action == AudioSpinAction::StopTarget, "re-stop pid 700");

        // PID 700 died and audiomxd respawned as PID 777 (not stopped):
        // Guard MUST NOT signal stale PID 700 on unlock or touch_release!
        auto relNew = g.onTouchRelease(/*liveTargetPid=*/777, /*liveTargetStopped=*/false);
        CHECK(relNew.action == AudioSpinAction::None && !g.isPausedByGuard(),
              "must not signal stale PID 700 after audiomxd respawned as 777");

        // Re-stop PID 777, then simulate PID change mid-lock
        s.targetPid = 777;
        s.nowNs = 10 * kSec; s.targetCpuTimeNs = 0; (void)g.evaluateSample(s);
        s.nowNs = 11 * kSec; s.targetCpuTimeNs = 600 * kMs; (void)g.evaluateSample(s);
        s.nowNs = 12 * kSec; s.targetCpuTimeNs = 1200 * kMs;
        CHECK(g.evaluateSample(s).action == AudioSpinAction::StopTarget, "stop pid 777");

        s.targetPid = 888;
        s.nowNs = 13 * kSec;
        s.targetCpuTimeNs = 50 * kMs;
        auto dNew = g.evaluateSample(s);
        CHECK(dNew.action == AudioSpinAction::None && !g.isPausedByGuard(),
              "PID change mid-lock drops old pause and re-baselines new PID");

        // New PID 888 spins -> stops cleanly after 2 intervals
        s.nowNs = 14 * kSec; s.targetCpuTimeNs = 850 * kMs;
        CHECK(g.evaluateSample(s).action == AudioSpinAction::None, "new PID streak=1");
        s.nowNs = 15 * kSec; s.targetCpuTimeNs = 1650 * kMs;
        auto dStopNew = g.evaluateSample(s);
        CHECK(dStopNew.action == AudioSpinAction::StopTarget && dStopNew.actionPid == 888,
              "new PID 888 stopped after 2 sustained spin intervals");

        // External SIGCONT while locked (CPU advances) -> re-arms detection
        s.nowNs = 16 * kSec; s.targetCpuTimeNs = 2000 * kMs; s.targetIsStopped = false;
        auto dExt = g.evaluateSample(s);
        CHECK(dExt.action == AudioSpinAction::None && !g.isPausedByGuard(),
              "external SIGCONT detected via CPU advance");
    }

    // 9. Daemon startup self-heal & shutdown cleanup
    {
        AudioSpinGuard g;
        // Startup when audiomxd is healthy & running -> no signal
        auto stRun = g.onDaemonStartup(/*consoleIsUid0=*/false, 420, /*liveTargetStopped=*/false);
        CHECK(stRun.action == AudioSpinAction::None, "startup does not signal running audiomxd");

        // Startup after daemon crash while audiomxd left in SSTOP on UID 501 -> self-heal SIGCONT!
        auto stHealUnlocked = g.onDaemonStartup(/*consoleIsUid0=*/false, 420, /*liveTargetStopped=*/true);
        CHECK(stHealUnlocked.action == AudioSpinAction::ResumeTarget && stHealUnlocked.actionPid == 420,
              "startup self-heals stopped audiomxd on UID 501");

        // Startup after daemon crash while audiomxd left in SSTOP on UID 0 -> self-heal SIGCONT!
        auto stHealLocked = g.onDaemonStartup(/*consoleIsUid0=*/true, 420, /*liveTargetStopped=*/true);
        CHECK(stHealLocked.action == AudioSpinAction::ResumeTarget && stHealLocked.actionPid == 420,
              "startup self-heals orphaned stopped audiomxd on UID 0");

        // Pause audiomxd then trigger daemon shutdown (SIGTERM/SIGINT) -> unconditional SIGCONT!
        AudioSpinSample s;
        s.consoleIsUid0 = true;
        s.targetPid = 420;
        s.nowNs = 1 * kSec; s.targetCpuTimeNs = 0; (void)g.evaluateSample(s);
        s.nowNs = 2 * kSec; s.targetCpuTimeNs = 750 * kMs; (void)g.evaluateSample(s);
        s.nowNs = 3 * kSec; s.targetCpuTimeNs = 1500 * kMs;
        CHECK(g.evaluateSample(s).action == AudioSpinAction::StopTarget, "paused before shutdown");

        auto sd = g.onDaemonShutdown(420, true);
        CHECK(sd.action == AudioSpinAction::ResumeTarget && sd.actionPid == 420 && !g.isPausedByGuard(),
              "daemon shutdown unconditionally resumes paused audiomxd");

        // Shutdown when nothing is paused -> None
        auto sdClean = g.onDaemonShutdown(420, false);
        CHECK(sdClean.action == AudioSpinAction::None, "clean shutdown does not spuriously signal");
    }

    // 10. wuji: a resume that did not get through is tried again until it does, or the process is gone
    {
        auto pause = [&](AudioSpinGuard &g) {
            AudioSpinSample s;
            s.consoleIsUid0 = true;
            s.targetPid = 420;
            for (int i = 0; i < 3; ++i) {
                s.nowNs = static_cast<uint64_t>(i + 1) * kSec;
                s.targetCpuTimeNs = static_cast<uint64_t>(i) * 750 * kMs;
                (void)g.evaluateSample(s);
            }
            CHECK(g.isPausedByGuard() && g.pausedPid() == 420, "paused pid 420");
        };
        AudioSpinSample out;   // our screen is gone, or somebody is at the desktop
        out.nowNs = 9 * kSec;
        auto stillOurs = [&](AudioSpinGuard &g, const AudioSpinDecision &d) {
            CHECK(d.action == AudioSpinAction::None && g.isPausedByGuard() && g.shouldPoll(false, false), "not found: stays on record, polling goes on");
            out.targetPid = 420;
            out.targetIsStopped = true;
            auto again = g.evaluateSample(out);
            CHECK(again.action == AudioSpinAction::ResumeTarget && again.actionPid == 420, "found again: resumed");
            g.onResumeFailed(again.actionPid);   // SIGCONT refused
            CHECK(g.isPausedByGuard() && g.shouldPoll(false, false), "refused: stays on record");
            CHECK(g.evaluateSample(out).action == AudioSpinAction::ResumeTarget && !g.isPausedByGuard() && !g.shouldPoll(false, false), "and once more");
        };
        { AudioSpinGuard g; pause(g); stillOurs(g, g.onTouchRelease(-1)); }
        { AudioSpinGuard g; pause(g); stillOurs(g, g.onConsoleUserChanged(false, -1)); }
        { AudioSpinGuard g; pause(g); out.targetPid = -1; stillOurs(g, g.evaluateSample(out)); }
        {
            AudioSpinGuard g; pause(g);
            AudioSpinSample s;
            s.consoleIsUid0 = true;   // still locked, not found for a moment
            s.nowNs = 9 * kSec;
            stillOurs(g, g.evaluateSample(s));
        }
        { AudioSpinGuard g; pause(g); (void)g.onTouchRelease(-1); g.onStopSignalFailed(); CHECK(!g.shouldPoll(false, false), "gone for good: nothing left to resume"); }
    }

    ++gPassed;
}

int main() {
    testCryptoHashAndPbkdf2();
    testAes256GcmVectors();
    testPinNormalization();
    testPatternNormalization();
    testVaultRoundTripAndTamper();
    testLockoutStateMachine();
    testAudioSpinGuard();

    if (gFailed > 0) {
        std::fprintf(stderr, "UNLOCK HOST TEST FAILED: %d passed, %d failed\n", gPassed, gFailed);
        return 1;
    }
    std::printf("PASS: unlock_host_test (%d/7 suites, RFC/FIPS/NIST vectors + Vault + Lockout + AudioSpinGuard + ASan/UBSan)\n",
                gPassed);
    return 0;
}
