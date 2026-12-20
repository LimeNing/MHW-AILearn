#include "core/memory.hpp"

#include <windows.h>

#include <atomic>
#include <cstdio>
#include <new>

extern "C" void MHW_AILearn_LogError(const char* text);

namespace mhw_aillearn::core {
namespace {

std::atomic<ULONGLONG> g_last_report{0};

} // namespace

void report_out_of_memory(const char* where) noexcept {
    const ULONGLONG now = GetTickCount64();
    ULONGLONG previous = g_last_report.load();
    if (previous != 0 && now - previous < 5000) return;
    if (!g_last_report.compare_exchange_strong(previous, now)) return;

    char message[512]{};
    std::snprintf(message, sizeof(message),
        "[MHW-AILearn] 内存不足（%s）：请开启系统虚拟内存（页面文件）后重试",
        where ? where : "unknown");
    // 此函数是 noexcept：日志写入失败时不能从此处抛出。
    try {
        MHW_AILearn_LogError(message);
    } catch (...) {
    }
}

void throw_out_of_memory(const char* where) {
    report_out_of_memory(where);
    throw std::bad_alloc();
}

} // namespace mhw_aillearn::core
