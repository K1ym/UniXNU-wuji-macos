// SPDX-License-Identifier: BSD-2-Clause-Patent
// One request line, one answer line over the local socket, each against a single deadline, so that a
// silent or dripping peer cannot hold the other side. Shared by opd-unlockd.mm, the plugin and the tests.
#pragma once

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <sys/socket.h>
#include <time.h>
#include <chrono>
#include <future>
#include <memory>
#include <string>
#include <thread>

#include "OPDUnlockCore.h"

namespace opd_unlock {

constexpr size_t kMaxLine = 4096u;

inline int64_t monotonicMs() {
    struct timespec t = {};
    clock_gettime(CLOCK_MONOTONIC, &t);
    return static_cast<int64_t>(t.tv_sec) * 1000 + t.tv_nsec / 1000000;
}

/// For questions to macOS that have no time limit of their own: asks on another thread, and after `ms` goes on
/// with `otherwise`. A late answer goes nowhere; `ask` must hold all it needs, for it may outlive the caller.
template <class T, class Ask>
T within(int64_t ms, T otherwise, Ask ask) {
    auto answer = std::make_shared<std::promise<T>>();
    auto got = answer->get_future();
    std::thread([answer, ask = std::move(ask)]() mutable { answer->set_value(ask()); }).detach();
    return ms > 0 && got.wait_for(std::chrono::milliseconds(ms)) == std::future_status::ready ? got.get() : otherwise;
}

inline bool waitFor(int fd, short events, int64_t deadlineMs) {
    for (;;) {
        const int64_t left = deadlineMs - monotonicMs();
        if (left <= 0) return false;
        struct pollfd p = { fd, events, 0 };
        const int r = poll(&p, 1, static_cast<int>(left));
        if (r > 0) return true;
        if (r == 0 || errno != EINTR) return false;
    }
}

/// Exactly one line of at most kMaxLine bytes, without its newline. Anything else is refused and wiped.
inline bool readLine(int fd, std::string &line, int64_t deadlineMs) {
    char buf[1024];
    line.clear();
    line.reserve(kMaxLine + sizeof(buf));   // no regrowth: that would leave copies of a secret behind
    bool ok = false;
    while (line.size() <= kMaxLine && waitFor(fd, POLLIN, deadlineMs)) {
        const ssize_t n = recv(fd, buf, sizeof(buf), MSG_DONTWAIT);
        if (n < 0 && (errno == EAGAIN || errno == EINTR)) continue;
        if (n <= 0) break;
        line.append(buf, static_cast<size_t>(n));
        const size_t end = line.find('\n');
        if (end != std::string::npos) {
            ok = end + 1 == line.size() && end <= kMaxLine;
            break;
        }
    }
    secureZero(buf, sizeof(buf));
    if (ok) line.pop_back();
    else secureZeroString(line);
    return ok;
}

/// Leaves fd non-blocking: macOS's send() waits for room in spite of MSG_DONTWAIT, past any deadline.
inline bool writeLine(int fd, const std::string &text, int64_t deadlineMs) {
    const int flags = fcntl(fd, F_GETFL);
    if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) != 0) return false;
    const std::string newline = "\n";
    for (const std::string *part : { &text, &newline }) {
        size_t off = 0;
        while (off < part->size()) {
            if (!waitFor(fd, POLLOUT, deadlineMs)) return false;
            const ssize_t n = send(fd, part->data() + off, part->size() - off, 0);
            if (n < 0 && (errno == EAGAIN || errno == EINTR)) continue;
            if (n <= 0) return false;
            off += static_cast<size_t>(n);
        }
    }
    return true;
}

} // namespace opd_unlock
