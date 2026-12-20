#pragma once

#include <string>

namespace mhw_aillearn::core {

// 仅用于低频生命周期/错误诊断，不得在每帧/每条 Lua 日志里调用。
std::wstring module_dir();
bool module_dir_has_file(const wchar_t* name);
void diag_log(const char* text) noexcept;
void diag_logf(const char* fmt, ...) noexcept;

} // namespace mhw_aillearn::core
