#pragma once

namespace mhw_aillearn::core {

// 记录“内存不足，请开启虚拟内存”的日志提示（有节流，避免刷屏）。
void report_out_of_memory(const char* where) noexcept;

// 记录提示后抛出 std::bad_alloc；由调用方在安全边界捕获，避免异常穿透游戏代码。
[[noreturn]] void throw_out_of_memory(const char* where);

} // namespace mhw_aillearn::core
