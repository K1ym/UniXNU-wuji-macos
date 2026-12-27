// SPDX-License-Identifier: BSD-2-Clause-Patent
// The tablet's one user: name and password, asked of macOS. Used by opd-unlockd, and by the plugin for the
// password screen when opd-unlockd does not answer.
#pragma once

#import <Foundation/Foundation.h>
#import <OpenDirectory/OpenDirectory.h>

#include <pwd.h>
#include <unistd.h>
#include <cmath>
#include <mutex>
#include <string>

#include "OPDUnlockFlow.h"
#include "OPDUnlockIO.h"

namespace opd_unlock_sys {

constexpr int64_t kNameMs = 2000, kSetAtMs = 1000, kCheckMs = 4000;   // what the directory gets for each question

/// Empty when macOS did not say in time. Asked for once: the answer is kept.
inline std::string ownerName(int64_t ms = kNameMs) {
    static std::mutex lock;
    static std::string known;
    {
        std::lock_guard<std::mutex> hold(lock);
        if (!known.empty()) return known;
    }
    const std::string name = opd_unlock::within(ms, std::string(), [] {
        char buf[4096];
        struct passwd pw = {}, *found = nullptr;
        return std::string(getpwuid_r(opd_unlock::kOwnerUid, &pw, buf, sizeof(buf), &found) == 0 && found && pw.pw_name ? pw.pw_name : "");
    });
    std::lock_guard<std::mutex> hold(lock);
    if (!name.empty()) known = name;
    return name;
}

inline ODRecord *userRecord(const std::string &username, NSArray *attributes) {
    ODNode *node = [ODNode nodeWithSession:[ODSession defaultSession] type:kODNodeTypeLocalNodes error:nil];
    NSString *u = [NSString stringWithUTF8String:username.c_str()];
    return node && u.length > 0 ? [node recordWithRecordType:kODRecordTypeUsers name:u attributes:attributes error:nil] : nil;
}

/// Only a plain "wrong password" counts as wrong; a directory that is late or absent says nothing.
inline opd_unlock::PasswordCheck checkMacOSPassword(const std::string &username, const std::string &password, int64_t ms = kCheckMs) {
    using opd_unlock::PasswordCheck;
    if (password.empty()) return PasswordCheck::Wrong;
    return opd_unlock::within(ms, PasswordCheck::Unavailable, [username, p = password]() mutable {
        @autoreleasepool {
            NSString *typed = [NSString stringWithUTF8String:p.c_str()];
            opd_unlock::secureZeroString(p);
            ODRecord *rec = typed ? userRecord(username, nil) : nil;
            NSError *err = nil;
            if (!rec) return PasswordCheck::Unavailable;
            if ([rec verifyPassword:typed error:&err]) return PasswordCheck::Ok;
            return err.code == kODErrorCredentialsInvalid ? PasswordCheck::Wrong : PasswordCheck::Unavailable;
        }
    });
}

/// When the user's password was last set, in microseconds since 1970; 0 when macOS does not say. Root only.
inline uint64_t passwordSetAt(const std::string &username) {
    return opd_unlock::within(kSetAtMs, uint64_t{0}, [username]() -> uint64_t {
        @autoreleasepool {
            NSString *const key = @"dsAttrTypeNative:accountPolicyData";
            id value = [userRecord(username, @[ key ]) valuesForAttribute:key error:nil].firstObject;
            NSData *data = [value isKindOfClass:[NSString class]] ? [value dataUsingEncoding:NSUTF8StringEncoding] : value;
            if (![data isKindOfClass:[NSData class]]) return 0;
            NSDictionary *policy = [NSPropertyListSerialization propertyListWithData:data options:0 format:nil error:nil];
            NSNumber *at = [policy isKindOfClass:[NSDictionary class]] ? policy[@"passwordLastSetTime"] : nil;
            const double t = [at isKindOfClass:[NSNumber class]] ? at.doubleValue : 0;
            return t > 0 && t < 1e11 ? static_cast<uint64_t>(std::llround(t * 1e6)) : 0;
        }
    });
}

} // namespace opd_unlock_sys
