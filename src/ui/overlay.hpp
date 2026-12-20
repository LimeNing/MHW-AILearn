#pragma once

#include <windows.h>

#include <atomic>
#include <cstdint>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include <d3d11.h>
#include <dxgi1_2.h>

#include "ui/log_sink.hpp"

namespace mhw_aillearn::ui {

// 游戏内置 D3D11 overlay：
//   - 用 SafetyHook inline hook 挂 IDXGISwapChain::Present / Present1，不修改 DXGI 的共享 vtable；
//   - 用 GDI 把日志面板画到 CPU DIB，再上传为 D3D11 纹理，用自己的 shader 在 back buffer 上混合绘制。
//   - 不依赖 Direct2D 设备互操作（游戏 D3D11 设备可能没有 BGRA 支持）。
class Overlay {
public:
    Overlay() = default;
    ~Overlay();
    Overlay(const Overlay&) = delete;
    Overlay& operator=(const Overlay&) = delete;

    bool start(LogSink* sink);
    void stop();
    void toggle();
    void show(bool visible);
    bool visible() const;

    // 由 Present detour 在游戏渲染线程调用。
    void on_present(IDXGISwapChain* swapchain);

private:
    bool install_hooks();
    void uninstall_hooks();
    bool ensure_device(IDXGISwapChain* swapchain);
    bool create_pipeline();
    void release_device_resources();
    void refresh_log_cache();
    bool update_panel_texture(int panel_w, int panel_h);
    void render(IDXGISwapChain* swapchain);
    void ui_thread_main();
    static LRESULT CALLBACK window_proc(HWND hwnd, UINT msg, WPARAM wparam, LPARAM lparam);
    void on_ui_timer(HWND hwnd);
    void paint_window(HWND hwnd);
    void paint_panel(HDC dc, int panel_w, int panel_h);

    struct CachedLine {
        LogLevel level = LogLevel::Info;
        std::wstring text;
    };

    LogSink* sink_ = nullptr;
    std::atomic<bool> visible_{true};
    std::atomic<bool> running_{false};
    std::atomic<bool> draw_disabled_{false};
    bool f6_down_ = false;
    bool f7_down_ = false;
    std::mutex render_mutex_;

    std::uint64_t last_generation_ = 0;
    std::vector<CachedLine> cached_;

    ID3D11Device* device_ = nullptr;
    ID3D11DeviceContext* context_ = nullptr;
    ID3D11VertexShader* vs_ = nullptr;
    ID3D11PixelShader* ps_ = nullptr;
    ID3D11InputLayout* input_layout_ = nullptr;
    ID3D11BlendState* blend_ = nullptr;
    ID3D11RasterizerState* raster_ = nullptr;
    ID3D11SamplerState* sampler_ = nullptr;
    ID3D11Buffer* vertex_buffer_ = nullptr;
    ID3D11Buffer* param_cb_ = nullptr;
    ID3D11Texture2D* panel_tex_ = nullptr;
    ID3D11ShaderResourceView* panel_srv_ = nullptr;
    int tex_w_ = 0;
    int tex_h_ = 0;
    std::uint64_t tex_generation_ = 0;
    std::uint64_t next_pipeline_retry_ = 0;
    bool pipeline_ready_ = false;
    bool hooks_installed_ = false;
    bool skipped_ = false;

    // 独立透明窗口（不依赖游戏 DXGI 交换链，DX11/DX12 均可用）。
    std::thread ui_thread_;
    std::atomic<bool> quit_{false};
    std::atomic<HWND> window_{nullptr};
    std::uint64_t painted_generation_ = 0;
    int last_win_x_ = -1;
    int last_win_y_ = -1;
    int last_win_w_ = 0;
    int last_win_h_ = 0;

    // 面板背景图（GDI+ 加载，与 DLL 同目录的 MHW-AILearn.panel.jpg）
    void* background_image_ = nullptr;
    ULONG_PTR gdiplus_token_ = 0;
};

} // namespace mhw_aillearn::ui
