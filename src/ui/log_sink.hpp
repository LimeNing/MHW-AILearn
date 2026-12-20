#pragma once

#include <cstddef>
#include <cstdint>
#include <deque>
#include <mutex>
#include <string>
#include <string_view>
#include <vector>

namespace mhw_aillearn::ui {

enum class LogLevel : std::uint8_t {
    Debug = 0,
    Info = 1,
    Warn = 2,
    Error = 3,
};

struct LogLine {
    std::string time;
    LogLevel level = LogLevel::Info;
    std::string text;
    std::string text_en;
};

// 线程安全环形日志缓冲：窗口线程只取快照，绘制时不持锁。
class LogSink {
public:
    explicit LogSink(std::size_t capacity = 2000);

    void write(LogLevel level, std::string_view text);
    void write_bilingual(LogLevel level, std::string_view zh, std::string_view en);
    void bump_generation();
    void clear();
    std::vector<LogLine> snapshot() const;
    std::uint64_t generation() const;
    std::size_t size() const;

private:
    mutable std::mutex mutex_;
    std::deque<LogLine> lines_;
    std::size_t capacity_;
    std::uint64_t generation_ = 0;
};

} // namespace mhw_aillearn::ui
