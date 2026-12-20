#include "ui/log_sink.hpp"

#include <windows.h>

#include <algorithm>
#include <cstdio>
#include <utility>

namespace mhw_aillearn::ui {
namespace {

constexpr std::size_t kMaxLineBytes = 4096;

std::string clock_stamp() {
    SYSTEMTIME st{};
    GetLocalTime(&st);
    char buf[16]{};
    std::snprintf(buf, sizeof(buf), "%02u:%02u:%02u",
        static_cast<unsigned>(st.wHour),
        static_cast<unsigned>(st.wMinute),
        static_cast<unsigned>(st.wSecond));
    return std::string(buf);
}

std::vector<std::string_view> split_lines(std::string_view text) {
    std::vector<std::string_view> out;
    std::size_t start = 0;
    while (start < text.size()) {
        std::size_t end = text.find('\n', start);
        if (end == std::string_view::npos) end = text.size();
        std::string_view line = text.substr(start, end - start);
        if (!line.empty() && line.back() == '\r') line.remove_suffix(1);
        if (!line.empty()) out.push_back(line);
        start = end + 1;
    }
    return out;
}

} // namespace

LogSink::LogSink(std::size_t capacity) : capacity_(capacity ? capacity : 2000) {}

void LogSink::write(LogLevel level, std::string_view text) {
    write_bilingual(level, text, {});
}

void LogSink::write_bilingual(LogLevel level, std::string_view zh, std::string_view en) {
    if (zh.empty() && en.empty()) return;
    const std::string stamp = clock_stamp();
    const auto zh_lines = split_lines(zh);
    const auto en_lines = split_lines(en);
    const std::size_t count = std::max(zh_lines.size(), en_lines.size());
    std::lock_guard<std::mutex> lock(mutex_);
    for (std::size_t i = 0; i < count; ++i) {
        const std::string_view z = (i < zh_lines.size()) ? zh_lines[i]
            : (i < en_lines.size() ? en_lines[i] : std::string_view{});
        const std::string_view e = (i < en_lines.size()) ? en_lines[i]
            : (i < zh_lines.size() ? zh_lines[i] : std::string_view{});
        if (z.empty() && e.empty()) continue;
        LogLine item;
        item.time = stamp;
        item.level = level;
        item.text.assign(z.data(), std::min(z.size(), kMaxLineBytes));
        item.text_en.assign(e.data(), std::min(e.size(), kMaxLineBytes));
        lines_.push_back(std::move(item));
        while (lines_.size() > capacity_) lines_.pop_front();
        ++generation_;
    }
}

void LogSink::bump_generation() {
    std::lock_guard<std::mutex> lock(mutex_);
    ++generation_;
}

void LogSink::clear() {
    std::lock_guard<std::mutex> lock(mutex_);
    lines_.clear();
    ++generation_;
}

std::vector<LogLine> LogSink::snapshot() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return std::vector<LogLine>(lines_.begin(), lines_.end());
}

std::uint64_t LogSink::generation() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return generation_;
}

std::size_t LogSink::size() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return lines_.size();
}

} // namespace mhw_aillearn::ui
