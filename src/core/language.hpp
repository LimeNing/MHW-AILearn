#pragma once

#include <atomic>

namespace mhw_aillearn {

inline std::atomic<bool>& english_flag() {
    static std::atomic<bool> value{false};
    return value;
}

inline bool is_english() {
    return english_flag().load(std::memory_order_relaxed);
}

inline void set_english(bool value) {
    english_flag().store(value, std::memory_order_relaxed);
}

inline bool toggle_language() {
    auto& flag = english_flag();
    const bool old = flag.load(std::memory_order_relaxed);
    flag.store(!old, std::memory_order_relaxed);
    return !old;
}

} // namespace mhw_aillearn
