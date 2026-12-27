// SPDX-License-Identifier: BSD-2-Clause-Patent
// What the plugin may say to its host, and when. Free of Apple's types, so that the host tests run this very code.
#pragma once

#include <mutex>

namespace opd_unlock {

/// One run of the mechanism. The host may end it from any thread while an answer is still on its way, and with
/// Destroy the engine is gone: everything that comes back later has to pass here first.
template <class Engine, class Callbacks>
class EngineGate {
public:
    enum class Hand { Yes, TryAgain, Refused };

    void open(Engine engine, const Callbacks *callbacks) {
        engine_ = engine;
        callbacks_ = callbacks;
    }
    bool isOpen() const {
        std::lock_guard<std::recursive_mutex> hold(lock_);
        return engine_ && !closed_;
    }
    bool isSubmitted() const {
        std::lock_guard<std::recursive_mutex> hold(lock_);
        return submitted_;
    }
    /// `fill` puts name and password in place, `submit` calls SetResult; both say whether it worked.
    /// TryAgain: nothing was let through. Refused: SetResult was called in this run, and is not called twice.
    template <class Fill, class Submit>
    Hand hand(Fill fill, Submit submit) {
        std::lock_guard<std::recursive_mutex> hold(lock_);   // recursive: the host may call back from inside
        if (!engine_ || closed_ || submitted_) return Hand::Refused;
        if (!fill(engine_, callbacks_)) return Hand::TryAgain;
        submitted_ = true;
        return submit(engine_, callbacks_) ? Hand::Yes : Hand::Refused;
    }
    /// Deactivate: the engine gets nothing more but one answer(). True the first time.
    bool close() {
        std::lock_guard<std::recursive_mutex> hold(lock_);
        const bool first = engine_ && !closed_;
        closed_ = true;
        return first;
    }
    /// Once the window is gone. Says nothing before close(), after forget(), or a second time.
    template <class Say>
    void answer(Say say) {
        std::lock_guard<std::recursive_mutex> hold(lock_);
        if (!engine_ || !closed_ || answered_) return;
        answered_ = true;
        say(engine_, callbacks_);
    }
    /// Destroy: the engine is no longer there. True when close() had not been called.
    bool forget() {
        std::lock_guard<std::recursive_mutex> hold(lock_);
        const bool first = close();
        engine_ = {};
        callbacks_ = nullptr;
        return first;
    }

private:
    mutable std::recursive_mutex lock_;
    Engine engine_ = {};
    const Callbacks *callbacks_ = nullptr;
    bool closed_ = false, submitted_ = false, answered_ = false;
};

/// The one submission somebody is waiting for. Its result and its time limit both come to end(); the first
/// one counts, and what belongs to an earlier submission never does. Main thread only.
class Attempt {
public:
    unsigned begin() { waiting_ = true; return ++last_; }
    bool isCurrent(unsigned n) const { return waiting_ && n == last_; }
    bool end(unsigned n) {
        if (!isCurrent(n)) return false;
        waiting_ = false;
        return true;
    }
private:
    unsigned last_ = 0;
    bool waiting_ = false;
};

} // namespace opd_unlock
