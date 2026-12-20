#include <windows.h>

#include <atomic>
#include <chrono>
#include <new>
#include <thread>

#include "ui/log_sink.hpp"
#include "ui/overlay.hpp"
#include "mhwai_runtime.hpp"

namespace {

mhw_aillearn::ui::LogSink& sink() {
    static mhw_aillearn::ui::LogSink* instance = new mhw_aillearn::ui::LogSink(2000);
    return *instance;
}

mhw_aillearn::ui::Overlay& overlay() {
    static mhw_aillearn::ui::Overlay* instance = new mhw_aillearn::ui::Overlay();
    return *instance;
}

std::atomic<bool> g_bootstrapped{false};

DWORD WINAPI bootstrap_thread(LPVOID) {
    // 延迟启动，避免在 Loader 的 DLL 加载锁内做窗口/Lua 初始化。
    std::this_thread::sleep_for(std::chrono::milliseconds(2000));
    sink().write_bilingual(mhw_aillearn::ui::LogLevel::Info,
        "[MHW-AILearn] 已加载", "[MHW-AILearn] Loaded");
    if (overlay().start(&sink())) {
        sink().write_bilingual(mhw_aillearn::ui::LogLevel::Info,
            "[MHW-AILearn] 日志面板已就绪（F6 显示/隐藏，F7 中/英切换）",
            "[MHW-AILearn] Log panel ready (F6 show/hide, F7 Chinese/English)");
    } else {
        sink().write_bilingual(mhw_aillearn::ui::LogLevel::Error,
            "[MHW-AILearn] 日志面板未启用（存在 no-overlay 文件或界面线程启动失败）",
            "[MHW-AILearn] Log panel not enabled (no-overlay file present or UI thread failed)");
    }
    if (!mhw_aillearn::runtime::start(&sink())) {
        sink().write_bilingual(mhw_aillearn::ui::LogLevel::Error,
            "[MHW-AILearn] AI 运行时启动失败",
            "[MHW-AILearn] AI runtime failed to start");
    }
    return 0;
}

void ensure_bootstrap() {
    if (g_bootstrapped.exchange(true)) return;
    HANDLE thread = CreateThread(nullptr, 0, bootstrap_thread, nullptr, 0, nullptr);
    if (thread) CloseHandle(thread);
}

} // namespace

extern "C" __declspec(dllexport) void MHW_AILearn_LogInfo(const char* text) {
    if (!text) return;
    try { sink().write(mhw_aillearn::ui::LogLevel::Info, text); }
    catch (const std::bad_alloc&) {}
    catch (...) {}
}

extern "C" __declspec(dllexport) void MHW_AILearn_LogWarn(const char* text) {
    if (!text) return;
    try { sink().write(mhw_aillearn::ui::LogLevel::Warn, text); }
    catch (const std::bad_alloc&) {}
    catch (...) {}
}

extern "C" __declspec(dllexport) void MHW_AILearn_LogError(const char* text) {
    if (!text) return;
    try { sink().write(mhw_aillearn::ui::LogLevel::Error, text); }
    catch (const std::bad_alloc&) {}
    catch (...) {}
}

extern "C" __declspec(dllexport) void MHW_AILearn_LogDebug(const char* text) {
    if (!text) return;
    try { sink().write(mhw_aillearn::ui::LogLevel::Debug, text); }
    catch (const std::bad_alloc&) {}
    catch (...) {}
}

extern "C" __declspec(dllexport) void MHW_AILearn_LogClear() {
    try { sink().clear(); } catch (...) {}
}

extern "C" __declspec(dllexport) void MHW_AILearn_WindowToggle() {
    overlay().toggle();
}

extern "C" __declspec(dllexport) void MHW_AILearn_WindowShow(int visible) {
    overlay().show(visible != 0);
}

extern "C" __declspec(dllexport) void MHW_AILearn_Shutdown() {
    mhw_aillearn::runtime::stop();
    overlay().stop();
}

// Stracker's Loader 兼容入口；Loader 约定名，不属于接口重命名范围。
extern "C" __declspec(dllexport) bool Load() {
    ensure_bootstrap();
    return true;
}

BOOL APIENTRY DllMain(HMODULE module, DWORD reason, LPVOID) {
    if (reason == DLL_PROCESS_ATTACH) {
        DisableThreadLibraryCalls(module);
        ensure_bootstrap();
    }
    return TRUE;
}
