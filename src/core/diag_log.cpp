#include "core/diag_log.hpp"

#include <windows.h>

#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <string>

namespace mhw_aillearn::core {

std::wstring module_dir() {
    static std::wstring cached;
    static std::once_flag once;
    std::call_once(once, []() {
        HMODULE mod = nullptr;
        if (GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                reinterpret_cast<LPCWSTR>(&module_dir), &mod) && mod) {
            wchar_t path[MAX_PATH]{};
            const DWORD n = GetModuleFileNameW(mod, path, MAX_PATH);
            if (n > 0 && n < MAX_PATH) {
                cached.assign(path, n);
                const auto slash = cached.find_last_of(L"\\/");
                if (slash != std::wstring::npos) cached.resize(slash + 1);
            }
        }
    });
    return cached;
}

bool module_dir_has_file(const wchar_t* name) {
    const std::wstring dir = module_dir();
    if (dir.empty() || !name) return false;
    return GetFileAttributesW((dir + name).c_str()) != INVALID_FILE_ATTRIBUTES;
}

void diag_log(const char* text) noexcept {
    if (!text) return;
    try {
        static std::mutex lock;
        std::lock_guard<std::mutex> guard(lock);
        const std::wstring dir = module_dir();
        if (dir.empty()) return;
        const std::wstring file = dir + L"MHW-AILearn.log";
        HANDLE h = CreateFileW(file.c_str(), FILE_APPEND_DATA, FILE_SHARE_READ, nullptr,
            OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
        if (h == INVALID_HANDLE_VALUE) return;
        SYSTEMTIME st{};
        GetLocalTime(&st);
        char line[1024]{};
        const bool prefixed = std::strncmp(text, "[MHW-AILearn]", 13) == 0;
        const int len = std::snprintf(line, sizeof(line), "[%02u:%02u:%02u] %s%s\r\n",
            static_cast<unsigned>(st.wHour), static_cast<unsigned>(st.wMinute),
            static_cast<unsigned>(st.wSecond), prefixed ? "" : "[MHW-AILearn] ", text);
        if (len > 0) {
            DWORD written = 0;
            WriteFile(h, line, static_cast<DWORD>(len), &written, nullptr);
        }
        CloseHandle(h);
    } catch (...) {
    }
}

void diag_logf(const char* fmt, ...) noexcept {
    if (!fmt) return;
    char buf[800]{};
    va_list args;
    va_start(args, fmt);
    std::vsnprintf(buf, sizeof(buf), fmt, args);
    va_end(args);
    diag_log(buf);
}

} // namespace mhw_aillearn::core
