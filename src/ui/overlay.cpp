#include "ui/overlay.hpp"
#include "core/diag_log.hpp"
#include "core/language.hpp"
#include "core/memory.hpp"

#include <safetyhook.hpp>
#include <d3dcompiler.h>
#include <gdiplus.h>

#pragma comment(lib, "gdiplus.lib")

#include <algorithm>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <cwchar>
#include <mutex>
#include <new>
#include <string>
#include <utility>

namespace mhw_aillearn::ui {
namespace {

constexpr float kPanelX = 24.0f;
constexpr float kPanelY = 24.0f;
constexpr int kPanelRightMargin = 30;  // 面板距客户区右边缘 30px
constexpr int kPanelMaxW = 820;  // 面板宽
constexpr int kPanelMaxH = 500;  // 面板高
constexpr int kUsageLineHeight = 20;
constexpr int kTitleLineHeight = 24;
constexpr int kLogLineHeight = 20;
constexpr int kTextLeft = 36;
constexpr int kTextRight = 24;
constexpr int kTextTop = 26;
constexpr wchar_t kPanelWindowClass[] = L"MHW-AILearn.PanelWindow";
constexpr UINT_PTR kPanelTimerId = 1;
constexpr UINT kPanelTimerMs = 16;
constexpr BYTE kPanelWindowAlpha = 128; // 0 全透明 ~ 255 不透明（约 50% 不透明）

const wchar_t* const kUsageLinesZh[] = {
    L"本面板只显示日志与基础使用说明  学习已自动开启，对局期间按 'Del' 开启代理并迭代学习",
    L"'F5' 一键自动化学习并代理   'F6' 显示/隐藏本面板，'F7' 中文/English Language切换   'F12' 连招/单招模式切换",
    L"'Insert' 开始学习/暂停   'Delete' 代理出招/迭代出招   'Home' 代理退出→原生学习",
    L"注意！学习路径在Monster Hunter World\\MHW-AILearn\\data\\...",
};

const wchar_t* const kUsageLinesEn[] = {
    L"This panel only shows logs and basic usage instructions  Learning is auto-enabled; press 'Del' during a quest to start proxy and learn iteratively",
    L"'F5' one-key auto learning & proxy   'F6' show/hide this panel, 'F7' Chinese/English Language toggle   'F12' combo/single-skill mode toggle",
    L"'Insert' start/pause learning   'Delete' control attacks/iterate attacks   'Home' exit control -> native learning",
    L"Note! Data path: Monster Hunter World\\MHW-AILearn\\data\\...",
};

const wchar_t* const kTitleZh = L"世界-智能代理";
const wchar_t* const kTitleEn = L"MHW-AILearn";

constexpr char kVsSource[] = R"(
struct VS_IN {
    float3 pos : POSITION;
    float2 uv : TEXCOORD0;
};
struct PS_IN {
    float4 pos : SV_Position;
    float2 uv : TEXCOORD0;
};
PS_IN VSMain(VS_IN input) {
    PS_IN output;
    output.pos = float4(input.pos.x, input.pos.y, input.pos.z, 1.0f);
    output.uv = input.uv;
    return output;
}
)";

constexpr char kPsSource[] = R"(
cbuffer Params : register(b0) {
    float2 panel_size;
    float corner_radius;
    float border_width;
};
Texture2D tex : register(t0);
SamplerState samp : register(s0);
struct PS_IN {
    float4 pos : SV_Position;
    float2 uv : TEXCOORD0;
};
float4 PSMain(PS_IN input) : SV_Target {
    float2 p = input.uv * panel_size;
    float2 half_size = panel_size * 0.5;
    float2 q = abs(p - half_size) - (half_size - corner_radius);
    float dist = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - corner_radius;
    if (dist > 0.0) discard;
    float4 c = tex.Sample(samp, input.uv);
    float luma = max(c.r, max(c.g, c.b));
    float content = saturate((luma - 0.16) * 2.4);
    float alpha = lerp(0.62, 1.0, content);
    float3 color = c.rgb * lerp(0.88, 1.05, 1.0 - input.uv.y);
    float inside = -dist;
    if (inside < border_width) {
        float t = saturate(inside / max(border_width, 0.001));
        color = lerp(float3(0.78, 0.68, 0.45), color, t);
        alpha = lerp(0.95, alpha, t);
    }
    return float4(color, alpha);
}
)";

struct OverlayVertex {
    float x;
    float y;
    float z;
    float u;
    float v;
};

Overlay* g_hook_owner = nullptr;
safetyhook::InlineHook g_hook_present;
safetyhook::InlineHook g_hook_present1;
std::atomic<bool> g_present_logged{false};

HRESULT WINAPI present_detour(IDXGISwapChain* self, UINT sync_interval, UINT flags) {
    if (g_hook_owner) {
        try {
            g_hook_owner->on_present(self);
        } catch (const std::bad_alloc&) {
            mhw_aillearn::core::report_out_of_memory("Present 渲染回调");
        } catch (...) {
        }
    }
    if (g_hook_present) {
        return g_hook_present.call<HRESULT>(self, sync_interval, flags);
    }
    return S_OK;
}

HRESULT WINAPI present1_detour(IDXGISwapChain* self, UINT sync_interval, UINT flags,
    const DXGI_PRESENT_PARAMETERS* params) {
    if (g_hook_owner) {
        try {
            g_hook_owner->on_present(self);
        } catch (const std::bad_alloc&) {
            mhw_aillearn::core::report_out_of_memory("Present1 渲染回调");
        } catch (...) {
        }
    }
    if (g_hook_present1) {
        return g_hook_present1.call<HRESULT>(self, sync_interval, flags, params);
    }
    if (g_hook_present) {
        return g_hook_present.call<HRESULT>(self, sync_interval, flags);
    }
    return S_OK;
}

bool foreground_is_current_process() {
    const HWND fg = GetForegroundWindow();
    if (!fg) return false;
    DWORD pid = 0;
    GetWindowThreadProcessId(fg, &pid);
    return pid == GetCurrentProcessId();
}

std::wstring utf8_to_wide(std::string_view text) {
    if (text.empty()) return {};
    const int n = MultiByteToWideChar(CP_UTF8, 0, text.data(),
        static_cast<int>(text.size()), nullptr, 0);
    if (n <= 0) return {};
    std::wstring out(static_cast<std::size_t>(n), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, text.data(), static_cast<int>(text.size()), out.data(), n);
    return out;
}

// 程序化花纹：沿用当前黄/暗金配色，只添加边框、角花、顶部卷草与菱形装饰。
void draw_ornaments(HDC dc, int w, int h) {
    if (!dc || w < 120 || h < 100) return;
    const HPEN outer_pen = CreatePen(PS_SOLID, 1, RGB(96, 82, 50));
    const HPEN inner_pen = CreatePen(PS_SOLID, 1, RGB(150, 128, 78));
    const HPEN accent_pen = CreatePen(PS_SOLID, 1, RGB(190, 165, 105));
    const HGDIOBJ old_pen = SelectObject(dc, outer_pen);
    const HGDIOBJ old_brush = SelectObject(dc, GetStockObject(NULL_BRUSH));

    // 双线边框
    Rectangle(dc, 2, 2, w - 2, h - 2);
    SelectObject(dc, inner_pen);
    Rectangle(dc, 7, 7, w - 7, h - 7);

    // 四角对称卷草
    auto draw_corner = [&](bool right, bool bottom) {
        const auto px = [&](int x) { return right ? (w - 1 - x) : (x + 1); };
        const auto py = [&](int y) { return bottom ? (h - 1 - y) : (y + 1); };
        SelectObject(dc, inner_pen);
        POINT a[4] = { {px(7), py(27)}, {px(7), py(13)}, {px(13), py(7)}, {px(27), py(7)} };
        PolyBezier(dc, a, 4);
        POINT b[4] = { {px(13), py(25)}, {px(13), py(18)}, {px(18), py(13)}, {px(25), py(13)} };
        PolyBezier(dc, b, 4);
        SelectObject(dc, accent_pen);
        POINT leaf[5] = { {px(24), py(16)}, {px(29), py(21)}, {px(24), py(26)}, {px(19), py(21)}, {px(24), py(16)} };
        Polyline(dc, leaf, 5);
    };
    draw_corner(false, false);
    draw_corner(true, false);
    draw_corner(false, true);
    draw_corner(true, true);

    // 顶部中央对称卷草与菱形
    const int cx = w / 2;
    SelectObject(dc, inner_pen);
    POINT tl[4] = { {cx - 7, 7}, {cx - 20, 7}, {cx - 32, 15}, {cx - 23, 23} };
    POINT tr[4] = { {cx + 7, 7}, {cx + 20, 7}, {cx + 32, 15}, {cx + 23, 23} };
    PolyBezier(dc, tl, 4);
    PolyBezier(dc, tr, 4);
    POINT tl2[4] = { {cx - 14, 12}, {cx - 23, 12}, {cx - 29, 17}, {cx - 22, 21} };
    POINT tr2[4] = { {cx + 14, 12}, {cx + 23, 12}, {cx + 29, 17}, {cx + 22, 21} };
    PolyBezier(dc, tl2, 4);
    PolyBezier(dc, tr2, 4);
    SelectObject(dc, accent_pen);
    POINT top_diamond[4] = { {cx, 4}, {cx + 6, 10}, {cx, 16}, {cx - 6, 10} };
    Polygon(dc, top_diamond, 4);

    // 底部中央菱形与左右中点菱形
    POINT bottom_diamond[4] = { {cx, h - 18}, {cx + 6, h - 12}, {cx, h - 6}, {cx - 6, h - 12} };
    Polygon(dc, bottom_diamond, 4);
    POINT left_diamond[4] = { {10, h / 2 - 6}, {16, h / 2}, {10, h / 2 + 6}, {4, h / 2} };
    POINT right_diamond[4] = { {w - 10, h / 2 - 6}, {w - 4, h / 2}, {w - 10, h / 2 + 6}, {w - 16, h / 2} };
    Polygon(dc, left_diamond, 4);
    Polygon(dc, right_diamond, 4);

    SelectObject(dc, old_pen);
    SelectObject(dc, old_brush);
    DeleteObject(accent_pen);
    DeleteObject(inner_pen);
    DeleteObject(outer_pen);
}

} // namespace

Overlay::~Overlay() {
    stop();
}

bool Overlay::start(LogSink* sink) {
    if (running_.exchange(true)) return true;
    sink_ = sink;
    if (!sink_) {
        running_.store(false);
        return false;
    }
    core::diag_log("面板启动：独立透明窗口（GDI，不挂钩 DXGI Present，兼容 DLSS4/Steam 叠加层）");
    if (core::module_dir_has_file(L"MHW-AILearn.no-overlay")) {
        core::diag_log("跳过面板启动：存在 MHW-AILearn.no-overlay 文件");
        running_.store(false);
        return false;
    }
    draw_disabled_.store(core::module_dir_has_file(L"MHW-AILearn.no-draw"));
    quit_.store(false);

    // 背景图：与 DLL 同目录的 MHW-AILearn.panel.jpg；不存在时回退纯色背景
    Gdiplus::GdiplusStartupInput gp_input;
    if (Gdiplus::GdiplusStartup(&gdiplus_token_, &gp_input, nullptr) == Gdiplus::Ok) {
        const std::wstring bg_path = core::module_dir() + L"MHW-AILearn.panel.jpg";
        Gdiplus::Image* img = new Gdiplus::Image(bg_path.c_str());
        if (img->GetLastStatus() == Gdiplus::Ok) {
            background_image_ = img;
            core::diag_log("面板背景图已加载：MHW-AILearn.panel.jpg");
            if (sink_) {
                sink_->write_bilingual(LogLevel::Info,
                    "[MHW-AILearn] 面板背景图已加载：MHW-AILearn.panel.jpg",
                    "[MHW-AILearn] Panel background image loaded: MHW-AILearn.panel.jpg");
            }
        } else {
            delete img;
            core::diag_log("面板背景图未找到，使用纯色背景");
            if (sink_) {
                sink_->write_bilingual(LogLevel::Info,
                    "[MHW-AILearn] 面板背景图未找到，使用纯色背景",
                    "[MHW-AILearn] Panel background image not found, using solid color background");
            }
        }
    } else {
        gdiplus_token_ = 0;
    }

    try {
        ui_thread_ = std::thread(&Overlay::ui_thread_main, this);
    } catch (...) {
        if (background_image_) { delete static_cast<Gdiplus::Image*>(background_image_); background_image_ = nullptr; }
        if (gdiplus_token_) { Gdiplus::GdiplusShutdown(gdiplus_token_); gdiplus_token_ = 0; }
        core::diag_log("面板启动失败：无法创建界面线程");
        running_.store(false);
        return false;
    }
    core::diag_log("面板线程已启动");
    return true;
}

void Overlay::stop() {
    running_.store(false);
    quit_.store(true);
    const HWND window = window_.load();
    if (window) PostMessageW(window, WM_CLOSE, 0, 0);
    if (ui_thread_.joinable()) ui_thread_.join();
    window_.store(nullptr);
    if (background_image_) { delete static_cast<Gdiplus::Image*>(background_image_); background_image_ = nullptr; }
    if (gdiplus_token_) { Gdiplus::GdiplusShutdown(gdiplus_token_); gdiplus_token_ = 0; }
    g_hook_owner = nullptr;
    release_device_resources();
}

void Overlay::toggle() {
    visible_.store(!visible_.load());
}

void Overlay::show(bool visible) {
    visible_.store(visible);
}

bool Overlay::visible() const {
    return visible_.load();
}

bool Overlay::install_hooks() {
    if (hooks_installed_) return true;

    core::diag_log("安装钩子：创建临时 D3D11 交换链");
    WNDCLASSEXW wc{};
    wc.cbSize = sizeof(wc);
    wc.lpfnWndProc = DefWindowProcW;
    wc.hInstance = GetModuleHandleW(nullptr);
    wc.lpszClassName = L"MHW-AILearn.DummySwapChain";
    RegisterClassExW(&wc);
    HWND hwnd = CreateWindowExW(0, wc.lpszClassName, L"MHW-AILearn Dummy", WS_OVERLAPPED,
        0, 0, 1, 1, nullptr, nullptr, wc.hInstance, nullptr);
    if (!hwnd) {
        core::diag_log("安装钩子：CreateWindowExW 失败");
        return false;
    }
    core::diag_log("安装钩子：临时窗口已创建");

    DXGI_SWAP_CHAIN_DESC desc{};
    desc.BufferCount = 1;
    desc.BufferDesc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    desc.OutputWindow = hwnd;
    desc.SampleDesc.Count = 1;
    desc.Windowed = TRUE;
    desc.SwapEffect = DXGI_SWAP_EFFECT_DISCARD;

    IDXGISwapChain* swapchain = nullptr;
    ID3D11Device* device = nullptr;
    ID3D11DeviceContext* context = nullptr;
    D3D_FEATURE_LEVEL level{};
    const HRESULT hr = D3D11CreateDeviceAndSwapChain(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, 0,
        nullptr, 0, D3D11_SDK_VERSION, &desc, &swapchain, &device, &level, &context);
    core::diag_logf("安装钩子：D3D11CreateDeviceAndSwapChain 返回 hr=0x%08X 交换链=%p",
        static_cast<unsigned>(hr), static_cast<void*>(swapchain));
    if (FAILED(hr) || !swapchain) {
        core::diag_log("安装钩子：D3D11CreateDeviceAndSwapChain 失败");
        if (swapchain) swapchain->Release();
        if (context) context->Release();
        if (device) device->Release();
        DestroyWindow(hwnd);
        return false;
    }

    void* present_addr = nullptr;
    void* present1_addr = nullptr;
    void** vtbl = *reinterpret_cast<void***>(swapchain);
    if (vtbl) present_addr = vtbl[8];

    IDXGISwapChain1* swapchain1 = nullptr;
    if (SUCCEEDED(swapchain->QueryInterface(IID_PPV_ARGS(&swapchain1))) && swapchain1) {
        void** vtbl1 = *reinterpret_cast<void***>(swapchain1);
        if (vtbl1) present1_addr = vtbl1[22];
        swapchain1->Release();
    }

    swapchain->Release();
    context->Release();
    device->Release();
    DestroyWindow(hwnd);
    UnregisterClassW(wc.lpszClassName, wc.hInstance);

    if (!present_addr) {
        core::diag_log("安装钩子：未找到 Present 地址");
        return false;
    }

    core::diag_logf("安装钩子：Present 地址=%p Present1 地址=%p",
        present_addr, present1_addr);

    // 只对 dxgi.dll 自己的 Present 实现安装内联钩子。
    // 如果 vtable[8] 已经是别的插件的钩子（例如 MHW-DLSS4 的 Reflex 在 DX12 下把
    // Present 换成自己的 HookPresent，Steam 叠加层也类似），再对那个函数入口做内联
    // 改写，会破坏其它叠加层原本单向的虚表调用链，出现它们互相回调的栈溢出
    // （0xc00000fd）。这时跳过叠加层：AI 学习与日志不受影响。
    const HMODULE dxgi_module = GetModuleHandleW(L"dxgi.dll");
    if (dxgi_module) {
        HMODULE present_module = nullptr;
        const bool owns_present =
            GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                                   GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                static_cast<LPCWSTR>(present_addr), &present_module) &&
            present_module == dxgi_module;
        if (!owns_present) {
            core::diag_logf(
                "安装钩子：Present=%p 不属于 dxgi.dll（已被其他插件以虚表链接管），跳过叠加层以避免钩子链冲突",
                present_addr);
            skipped_ = true;
            return false;
        }
    }
    bool hook_present1 = present1_addr && present1_addr != present_addr;
    if (hook_present1 && dxgi_module) {
        HMODULE present1_module = nullptr;
        hook_present1 =
            GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                                   GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                static_cast<LPCWSTR>(present1_addr), &present1_module) &&
            present1_module == dxgi_module;
        if (!hook_present1) {
            core::diag_logf("安装钩子：Present1=%p 不属于 dxgi.dll，跳过 Present1 钩子", present1_addr);
        }
    }
    core::diag_log("安装钩子：创建 Present SafetyHook");
    g_hook_present = safetyhook::create_inline(present_addr,
        reinterpret_cast<void*>(&present_detour), safetyhook::InlineHook::StartDisabled);
    core::diag_logf("安装钩子：Present SafetyHook 已创建=%d",
        g_hook_present ? 1 : 0);
    if (!g_hook_present) {
        core::diag_log("安装钩子：创建 Present SafetyHook 失败");
        return false;
    }
    core::diag_log("安装钩子：启用 Present 钩子");
    {
        const auto result = g_hook_present.enable();
        core::diag_logf("安装钩子：Present 钩子已启用=%d", result.has_value() ? 1 : 0);
        if (!result.has_value()) {
            g_hook_present.reset();
            return false;
        }
    }
    bool ok = true;
    if (hook_present1) {
        core::diag_log("安装钩子：创建 Present1 SafetyHook");
        g_hook_present1 = safetyhook::create_inline(present1_addr,
            reinterpret_cast<void*>(&present1_detour), safetyhook::InlineHook::StartDisabled);
        core::diag_logf("安装钩子：Present1 SafetyHook 已创建=%d", g_hook_present1 ? 1 : 0);
        if (g_hook_present1) {
            const auto result1 = g_hook_present1.enable();
            core::diag_logf("安装钩子：Present1 钩子已启用=%d", result1.has_value() ? 1 : 0);
            if (!result1.has_value()) g_hook_present1.reset();
        }
    }
    hooks_installed_ = ok;
    core::diag_log("安装钩子：Present 内联钩子已安装");
    return ok;
}

void Overlay::uninstall_hooks() {
    if (!hooks_installed_) return;
    g_hook_present1.reset();
    g_hook_present.reset();
    hooks_installed_ = false;
}

bool Overlay::ensure_device(IDXGISwapChain* swapchain) {
    if (device_ && context_ && pipeline_ready_) return true;
    if (!swapchain) return false;
    if (GetTickCount64() < next_pipeline_retry_) return false;

    ID3D11Device* device = nullptr;
    if (FAILED(swapchain->GetDevice(IID_PPV_ARGS(&device))) || !device) {
        static std::atomic<bool> logged{false};
        if (!logged.exchange(true)) core::diag_log("确保设备：swapchain->GetDevice(ID3D11Device) 失败");
        return false;
    }
    ID3D11DeviceContext* context = nullptr;
    device->GetImmediateContext(&context);
    if (!context) {
        device->Release();
        return false;
    }
    if (device_ || context_) release_device_resources();
    device_ = device;
    context_ = context;
    if (!create_pipeline()) {
        core::diag_log("确保设备：创建渲染管线失败（5 秒后重试）");
        release_device_resources();
        next_pipeline_retry_ = GetTickCount64() + 5000;
        return false;
    }
    next_pipeline_retry_ = 0;
    core::diag_log("确保设备：D3D11 渲染管线已创建");
    return true;
}

bool Overlay::create_pipeline() {
    if (pipeline_ready_) return true;
    if (!device_) return false;

    ID3DBlob* vs_blob = nullptr;
    ID3DBlob* ps_blob = nullptr;
    ID3DBlob* error_blob = nullptr;
    HRESULT hr = D3DCompile(kVsSource, sizeof(kVsSource) - 1, "mhw_aillearn_vs.hlsl",
        nullptr, nullptr, "VSMain", "vs_5_0", D3DCOMPILE_OPTIMIZATION_LEVEL3, 0, &vs_blob, &error_blob);
    if (FAILED(hr) || !vs_blob) {
        if (error_blob) {
            core::diag_log(static_cast<const char*>(error_blob->GetBufferPointer()));
            error_blob->Release();
        }
        core::diag_log("创建渲染管线：顶点着色器编译失败");
        return false;
    }
    if (error_blob) { error_blob->Release(); error_blob = nullptr; }

    hr = D3DCompile(kPsSource, sizeof(kPsSource) - 1, "mhw_aillearn_ps.hlsl",
        nullptr, nullptr, "PSMain", "ps_5_0", D3DCOMPILE_OPTIMIZATION_LEVEL3, 0, &ps_blob, &error_blob);
    if (FAILED(hr) || !ps_blob) {
        if (error_blob) {
            core::diag_log(static_cast<const char*>(error_blob->GetBufferPointer()));
            error_blob->Release();
        }
        vs_blob->Release();
        core::diag_log("创建渲染管线：像素着色器编译失败");
        return false;
    }
    if (error_blob) { error_blob->Release(); error_blob = nullptr; }

    hr = device_->CreateVertexShader(vs_blob->GetBufferPointer(), vs_blob->GetBufferSize(), nullptr, &vs_);
    if (FAILED(hr) || !vs_) {
        vs_blob->Release(); ps_blob->Release();
        core::diag_log("创建渲染管线：CreateVertexShader 失败");
        return false;
    }
    hr = device_->CreatePixelShader(ps_blob->GetBufferPointer(), ps_blob->GetBufferSize(), nullptr, &ps_);
    if (FAILED(hr) || !ps_) {
        vs_blob->Release(); ps_blob->Release();
        core::diag_log("创建渲染管线：CreatePixelShader 失败");
        return false;
    }

    const D3D11_INPUT_ELEMENT_DESC elements[] = {
        { "POSITION", 0, DXGI_FORMAT_R32G32B32_FLOAT, 0, 0, D3D11_INPUT_PER_VERTEX_DATA, 0 },
        { "TEXCOORD", 0, DXGI_FORMAT_R32G32_FLOAT, 0, 12, D3D11_INPUT_PER_VERTEX_DATA, 0 },
    };
    hr = device_->CreateInputLayout(elements, 2, vs_blob->GetBufferPointer(), vs_blob->GetBufferSize(), &input_layout_);
    vs_blob->Release();
    ps_blob->Release();
    if (FAILED(hr) || !input_layout_) {
        core::diag_log("创建渲染管线：CreateInputLayout 失败");
        return false;
    }

    D3D11_BLEND_DESC blend_desc{};
    blend_desc.RenderTarget[0].BlendEnable = TRUE;
    blend_desc.RenderTarget[0].SrcBlend = D3D11_BLEND_SRC_ALPHA;
    blend_desc.RenderTarget[0].DestBlend = D3D11_BLEND_INV_SRC_ALPHA;
    blend_desc.RenderTarget[0].BlendOp = D3D11_BLEND_OP_ADD;
    blend_desc.RenderTarget[0].SrcBlendAlpha = D3D11_BLEND_ONE;
    blend_desc.RenderTarget[0].DestBlendAlpha = D3D11_BLEND_INV_SRC_ALPHA;
    blend_desc.RenderTarget[0].BlendOpAlpha = D3D11_BLEND_OP_ADD;
    blend_desc.RenderTarget[0].RenderTargetWriteMask = D3D11_COLOR_WRITE_ENABLE_ALL;
    if (FAILED(device_->CreateBlendState(&blend_desc, &blend_)) || !blend_) {
        core::diag_log("创建渲染管线：CreateBlendState 失败");
        return false;
    }

    D3D11_RASTERIZER_DESC raster_desc{};
    raster_desc.FillMode = D3D11_FILL_SOLID;
    raster_desc.CullMode = D3D11_CULL_NONE;
    raster_desc.ScissorEnable = FALSE;
    raster_desc.DepthClipEnable = FALSE;
    if (FAILED(device_->CreateRasterizerState(&raster_desc, &raster_)) || !raster_) {
        core::diag_log("创建渲染管线：CreateRasterizerState 失败");
        return false;
    }

    D3D11_SAMPLER_DESC sampler_desc{};
    sampler_desc.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR;
    sampler_desc.AddressU = D3D11_TEXTURE_ADDRESS_CLAMP;
    sampler_desc.AddressV = D3D11_TEXTURE_ADDRESS_CLAMP;
    sampler_desc.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
    sampler_desc.ComparisonFunc = D3D11_COMPARISON_NEVER;
    sampler_desc.MinLOD = 0.0f;
    sampler_desc.MaxLOD = D3D11_FLOAT32_MAX;
    if (FAILED(device_->CreateSamplerState(&sampler_desc, &sampler_)) || !sampler_) {
        core::diag_log("创建渲染管线：CreateSamplerState 失败");
        return false;
    }

    D3D11_BUFFER_DESC vb_desc{};
    vb_desc.ByteWidth = static_cast<UINT>(sizeof(OverlayVertex) * 4);
    vb_desc.Usage = D3D11_USAGE_DYNAMIC;
    vb_desc.BindFlags = D3D11_BIND_VERTEX_BUFFER;
    vb_desc.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
    if (FAILED(device_->CreateBuffer(&vb_desc, nullptr, &vertex_buffer_)) || !vertex_buffer_) {
        core::diag_log("创建渲染管线：创建顶点缓冲区失败");
        return false;
    }

    D3D11_BUFFER_DESC cb_desc{};
    cb_desc.ByteWidth = 16;
    cb_desc.Usage = D3D11_USAGE_DEFAULT;
    cb_desc.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
    if (FAILED(device_->CreateBuffer(&cb_desc, nullptr, &param_cb_)) || !param_cb_) {
        core::diag_log("创建渲染管线：创建常量缓冲区失败");
        return false;
    }

    pipeline_ready_ = true;
    return true;
}

void Overlay::release_device_resources() {
    if (panel_srv_) { panel_srv_->Release(); panel_srv_ = nullptr; }
    if (panel_tex_) { panel_tex_->Release(); panel_tex_ = nullptr; }
    if (param_cb_) { param_cb_->Release(); param_cb_ = nullptr; }
    if (vertex_buffer_) { vertex_buffer_->Release(); vertex_buffer_ = nullptr; }
    if (sampler_) { sampler_->Release(); sampler_ = nullptr; }
    if (raster_) { raster_->Release(); raster_ = nullptr; }
    if (blend_) { blend_->Release(); blend_ = nullptr; }
    if (input_layout_) { input_layout_->Release(); input_layout_ = nullptr; }
    if (ps_) { ps_->Release(); ps_ = nullptr; }
    if (vs_) { vs_->Release(); vs_ = nullptr; }
    if (context_) { context_->Release(); context_ = nullptr; }
    if (device_) { device_->Release(); device_ = nullptr; }
    tex_w_ = 0;
    tex_h_ = 0;
    tex_generation_ = 0;
    pipeline_ready_ = false;
}

void Overlay::refresh_log_cache() {
    if (!sink_) return;
    const std::uint64_t gen = sink_->generation();
    if (gen == last_generation_) return;
    last_generation_ = gen;
    cached_.clear();
    const auto lines = sink_->snapshot();
    cached_.reserve(lines.size());
    for (const auto& line : lines) {
        CachedLine item;
        item.level = line.level;
        std::wstring text;
        text.reserve(line.time.size() + line.text.size() + 4);
        text += L"[";
        text.append(line.time.begin(), line.time.end());
        text += L"] ";
        text += utf8_to_wide(mhw_aillearn::is_english() ? line.text_en : line.text);
        item.text = std::move(text);
        cached_.push_back(std::move(item));
    }
}

bool Overlay::update_panel_texture(int panel_w, int panel_h) {
    if (!device_ || !context_ || !pipeline_ready_) return false;
    if (panel_w <= 0 || panel_h <= 0) return false;
    if (panel_srv_ && tex_w_ == panel_w && tex_h_ == panel_h && tex_generation_ == last_generation_) {
        return true;
    }

    HDC screen = GetDC(nullptr);
    HDC mem = CreateCompatibleDC(screen);
    if (screen) ReleaseDC(nullptr, screen);
    if (!mem) return false;

    BITMAPINFO bmi{};
    bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bmi.bmiHeader.biWidth = panel_w;
    bmi.bmiHeader.biHeight = -panel_h;
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 32;
    bmi.bmiHeader.biCompression = BI_RGB;
    void* bits = nullptr;
    HBITMAP dib = CreateDIBSection(mem, &bmi, DIB_RGB_COLORS, &bits, nullptr, 0);
    if (!dib || !bits) {
        DeleteDC(mem);
        return false;
    }
    const HGDIOBJ old_bmp = SelectObject(mem, dib);

    const HBRUSH bg = CreateSolidBrush(RGB(20, 18, 16));
    RECT all{ 0, 0, panel_w, panel_h };
    FillRect(mem, &all, bg);
    DeleteObject(bg);
    SetBkMode(mem, TRANSPARENT);
    draw_ornaments(mem, panel_w, panel_h);

    HFONT title_font = CreateFontW(-19, 0, 0, 0, FW_BOLD, FALSE, FALSE, FALSE,
        DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
        CLEARTYPE_QUALITY, DEFAULT_PITCH | FF_DONTCARE, L"Microsoft YaHei UI");
    HFONT usage_font = CreateFontW(-15, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
        DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
        CLEARTYPE_QUALITY, DEFAULT_PITCH | FF_DONTCARE, L"Microsoft YaHei UI");
    HFONT log_font = CreateFontW(-14, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
        DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
        CLEARTYPE_QUALITY, DEFAULT_PITCH | FF_DONTCARE, L"Microsoft YaHei UI");

    int y = kTextTop;
    const HGDIOBJ old_font = SelectObject(mem, title_font);
    SetTextColor(mem, RGB(214, 196, 160));
    {
        RECT tr{ kTextLeft, y, panel_w - kTextRight, y + kTitleLineHeight };
        const wchar_t* title = mhw_aillearn::is_english() ? kTitleEn : kTitleZh;
        DrawTextW(mem, title, -1, &tr, DT_LEFT | DT_TOP | DT_NOPREFIX | DT_SINGLELINE | DT_END_ELLIPSIS);
        y += kTitleLineHeight;
    }
    SelectObject(mem, usage_font);
    DeleteObject(title_font);
    const wchar_t* const* usage_lines = mhw_aillearn::is_english() ? kUsageLinesEn : kUsageLinesZh;
    constexpr int usage_count = 4;
    for (int i = 0; i < usage_count; ++i) {
        const wchar_t* line = usage_lines[i];
        RECT lr{ kTextLeft, y, panel_w - kTextRight, y + kUsageLineHeight };
        DrawTextW(mem, line, -1, &lr, DT_LEFT | DT_TOP | DT_NOPREFIX | DT_SINGLELINE | DT_END_ELLIPSIS);
        y += kUsageLineHeight;
    }

    {
        const HBRUSH sep_brush = CreateSolidBrush(RGB(120, 105, 75));
        RECT sep{ kTextLeft, y + 2, panel_w - kTextRight, y + 3 };
        FillRect(mem, &sep, sep_brush);
        DeleteObject(sep_brush);
        y += 8;
    }

    SelectObject(mem, log_font);
    int max_lines = (panel_h - y - 8) / kLogLineHeight;
    if (max_lines < 0) max_lines = 0;
    const int total = static_cast<int>(cached_.size());
    const int start = std::max(0, total - max_lines);
    for (int i = start; i < total; ++i) {
        const CachedLine& line = cached_[static_cast<std::size_t>(i)];
        const bool agent_success = line.text.find(L"代理当前招=") != std::wstring::npos
            || line.text.find(L"control current=") != std::wstring::npos;
        const bool agent_weight_skip = line.text.find(L"攻击占比不足") != std::wstring::npos
            || line.text.find(L"attack ratio too low") != std::wstring::npos;
        const bool agent_random_skip = line.text.find(L"交给原生 AI") != std::wstring::npos
            || line.text.find(L"handing back to native AI") != std::wstring::npos;
        if (agent_success) {
            SetTextColor(mem, RGB(110, 230, 130));
        } else if (agent_weight_skip) {
            SetTextColor(mem, RGB(255, 96, 96));
        } else if (agent_random_skip) {
            SetTextColor(mem, RGB(90, 200, 255));
        } else {
            switch (line.level) {
            case LogLevel::Error: SetTextColor(mem, RGB(235, 110, 100)); break;
            case LogLevel::Warn: SetTextColor(mem, RGB(240, 200, 90)); break;
            case LogLevel::Debug: SetTextColor(mem, RGB(160, 150, 138)); break;
            case LogLevel::Info:
            default: SetTextColor(mem, RGB(214, 196, 160)); break;
            }
        }
        RECT lr{ kTextLeft, y + (i - start) * kLogLineHeight,
                 panel_w - kTextRight, y + (i - start + 1) * kLogLineHeight };
        DrawTextW(mem, line.text.c_str(), static_cast<int>(line.text.size()), &lr,
            DT_LEFT | DT_TOP | DT_NOPREFIX | DT_SINGLELINE | DT_END_ELLIPSIS);
    }

    SelectObject(mem, old_font);
    if (usage_font) DeleteObject(usage_font);
    if (log_font) DeleteObject(log_font);

    if (!panel_tex_ || tex_w_ != panel_w || tex_h_ != panel_h) {
        if (panel_srv_) { panel_srv_->Release(); panel_srv_ = nullptr; }
        if (panel_tex_) { panel_tex_->Release(); panel_tex_ = nullptr; }
        D3D11_TEXTURE2D_DESC td{};
        td.Width = static_cast<UINT>(panel_w);
        td.Height = static_cast<UINT>(panel_h);
        td.MipLevels = 1;
        td.ArraySize = 1;
        td.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
        td.SampleDesc.Count = 1;
        td.Usage = D3D11_USAGE_DEFAULT;
        td.BindFlags = D3D11_BIND_SHADER_RESOURCE;
        if (FAILED(device_->CreateTexture2D(&td, nullptr, &panel_tex_)) || !panel_tex_) {
            SelectObject(mem, old_bmp);
            DeleteObject(dib);
            DeleteDC(mem);
        core::diag_log("更新面板纹理：CreateTexture2D 失败");
            return false;
        }
        if (FAILED(device_->CreateShaderResourceView(panel_tex_, nullptr, &panel_srv_)) || !panel_srv_) {
            panel_tex_->Release();
            panel_tex_ = nullptr;
            SelectObject(mem, old_bmp);
            DeleteObject(dib);
            DeleteDC(mem);
        core::diag_log("更新面板纹理：CreateShaderResourceView 失败");
            return false;
        }
        tex_w_ = panel_w;
        tex_h_ = panel_h;
        tex_generation_ = 0;
    }

    context_->UpdateSubresource(panel_tex_, 0, nullptr, bits, static_cast<UINT>(panel_w * 4), 0);
    tex_generation_ = last_generation_;

    SelectObject(mem, old_bmp);
    DeleteObject(dib);
    DeleteDC(mem);
    return true;
}

void Overlay::render(IDXGISwapChain* swapchain) {
    if (!device_ || !context_ || !pipeline_ready_) return;

    ID3D11Texture2D* back = nullptr;
    if (FAILED(swapchain->GetBuffer(0, IID_PPV_ARGS(&back))) || !back) return;
    D3D11_TEXTURE2D_DESC back_desc{};
    back->GetDesc(&back_desc);
    const int bbw = static_cast<int>(back_desc.Width);
    const int bbh = static_cast<int>(back_desc.Height);
    if (bbw <= 0 || bbh <= 0) {
        back->Release();
        return;
    }

    int panel_w = std::min(kPanelMaxW, std::max(200, bbw - 48));
    int panel_h = std::min(kPanelMaxH, std::max(120, bbh - 48));
    if (panel_w > bbw) panel_w = bbw;
    if (panel_h > bbh) panel_h = bbh;
    if (!update_panel_texture(panel_w, panel_h)) {
        back->Release();
        return;
    }

    // 不跨帧持有 back buffer/RTV：游戏 ResizeBuffers 前必须先释放所有引用，
    // 否则会触发 ERR11 Invalid DXGI call。
    ID3D11RenderTargetView* rtv = nullptr;
    if (FAILED(device_->CreateRenderTargetView(back, nullptr, &rtv)) || !rtv) {
        back->Release();
        return;
    }

    const float x0 = -1.0f + 2.0f * kPanelX / static_cast<float>(bbw);
    const float x1 = -1.0f + 2.0f * (kPanelX + static_cast<float>(panel_w)) / static_cast<float>(bbw);
    const float y0 = 1.0f - 2.0f * kPanelY / static_cast<float>(bbh);
    const float y1 = 1.0f - 2.0f * (kPanelY + static_cast<float>(panel_h)) / static_cast<float>(bbh);
    OverlayVertex vertices[4] = {
        { x0, y0, 0.0f, 0.0f, 0.0f },
        { x1, y0, 0.0f, 1.0f, 0.0f },
        { x0, y1, 0.0f, 0.0f, 1.0f },
        { x1, y1, 0.0f, 1.0f, 1.0f },
    };

    D3D11_MAPPED_SUBRESOURCE mapped{};
    if (FAILED(context_->Map(vertex_buffer_, 0, D3D11_MAP_WRITE_DISCARD, 0, &mapped))) {
        rtv->Release();
        back->Release();
        return;
    }
    std::memcpy(mapped.pData, vertices, sizeof(vertices));
    context_->Unmap(vertex_buffer_, 0);

    // 保存游戏当前管线状态，画完恢复，避免污染游戏后续渲染。
    ID3D11RenderTargetView* old_rtv = nullptr;
    ID3D11DepthStencilView* old_dsv = nullptr;
    context_->OMGetRenderTargets(1, &old_rtv, &old_dsv);

    ID3D11BlendState* old_blend = nullptr;
    float old_blend_factor[4] = { 0, 0, 0, 0 };
    UINT old_sample_mask = 0;
    context_->OMGetBlendState(&old_blend, old_blend_factor, &old_sample_mask);

    ID3D11DepthStencilState* old_ds = nullptr;
    UINT old_stencil_ref = 0;
    context_->OMGetDepthStencilState(&old_ds, &old_stencil_ref);

    ID3D11RasterizerState* old_raster = nullptr;
    context_->RSGetState(&old_raster);

    UINT old_vp_count = 1;
    D3D11_VIEWPORT old_vp{};
    context_->RSGetViewports(&old_vp_count, &old_vp);

    D3D11_PRIMITIVE_TOPOLOGY old_topology = D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST;
    context_->IAGetPrimitiveTopology(&old_topology);

    ID3D11InputLayout* old_layout = nullptr;
    context_->IAGetInputLayout(&old_layout);

    ID3D11VertexShader* old_vs = nullptr;
    context_->VSGetShader(&old_vs, nullptr, nullptr);
    ID3D11PixelShader* old_ps = nullptr;
    context_->PSGetShader(&old_ps, nullptr, nullptr);
    ID3D11ShaderResourceView* old_srv = nullptr;
    context_->PSGetShaderResources(0, 1, &old_srv);
    ID3D11SamplerState* old_sampler = nullptr;
    context_->PSGetSamplers(0, 1, &old_sampler);
    ID3D11Buffer* old_cb = nullptr;
    context_->PSGetConstantBuffers(0, 1, &old_cb);

    context_->OMSetRenderTargets(1, &rtv, nullptr);
    context_->OMSetBlendState(blend_, nullptr, 0xffffffff);
    context_->OMSetDepthStencilState(nullptr, 0);
    context_->RSSetState(raster_);
    D3D11_VIEWPORT vp{ 0.0f, 0.0f, static_cast<float>(bbw), static_cast<float>(bbh), 0.0f, 1.0f };
    context_->RSSetViewports(1, &vp);
    context_->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP);
    context_->IASetInputLayout(input_layout_);
    UINT stride = static_cast<UINT>(sizeof(OverlayVertex));
    UINT offset = 0;
    ID3D11Buffer* vb = vertex_buffer_;
    context_->IASetVertexBuffers(0, 1, &vb, &stride, &offset);
    context_->VSSetShader(vs_, nullptr, 0);
    context_->PSSetShader(ps_, nullptr, 0);
    context_->PSSetShaderResources(0, 1, &panel_srv_);
    context_->PSSetSamplers(0, 1, &sampler_);
    const float params[4] = {
        static_cast<float>(panel_w), static_cast<float>(panel_h), 10.0f, 1.5f
    };
    context_->UpdateSubresource(param_cb_, 0, nullptr, params, 0, 0);
    context_->PSSetConstantBuffers(0, 1, &param_cb_);
    context_->Draw(4, 0);

    // 恢复。
    context_->OMSetRenderTargets(1, &old_rtv, old_dsv);
    context_->OMSetBlendState(old_blend, old_blend_factor, old_sample_mask);
    context_->OMSetDepthStencilState(old_ds, old_stencil_ref);
    context_->RSSetState(old_raster);
    if (old_vp_count > 0) context_->RSSetViewports(1, &old_vp);
    context_->IASetPrimitiveTopology(old_topology);
    context_->IASetInputLayout(old_layout);
    context_->VSSetShader(old_vs, nullptr, 0);
    context_->PSSetShader(old_ps, nullptr, 0);
    context_->PSSetShaderResources(0, 1, &old_srv);
    context_->PSSetSamplers(0, 1, &old_sampler);
    context_->PSSetConstantBuffers(0, 1, &old_cb);

    if (old_cb) old_cb->Release();
    if (old_sampler) old_sampler->Release();
    if (old_srv) old_srv->Release();
    if (old_ps) old_ps->Release();
    if (old_vs) old_vs->Release();
    if (old_layout) old_layout->Release();
    if (old_raster) old_raster->Release();
    if (old_ds) old_ds->Release();
    if (old_blend) old_blend->Release();
    if (old_dsv) old_dsv->Release();
    if (old_rtv) old_rtv->Release();
    rtv->Release();
    back->Release();
}

void Overlay::on_present(IDXGISwapChain* swapchain) {
    if (!running_.load() || !swapchain) return;
    if (!g_present_logged.exchange(true)) core::diag_log("Present 回调：首次到达");

    // F6 面板开关、F7 中/英文切换直接在 Present 线程每帧检测按下沿，保证即时响应。
    const bool active = foreground_is_current_process();
    const bool f6_down = active && ((GetAsyncKeyState(VK_F6) & 0x8000) != 0);
    if (f6_down && !f6_down_) visible_.store(!visible_.load());
    f6_down_ = f6_down;
    const bool f7_down = active && ((GetAsyncKeyState(VK_F7) & 0x8000) != 0);
    if (f7_down && !f7_down_) {
        mhw_aillearn::toggle_language();
        if (sink_) sink_->bump_generation();
    }
    f7_down_ = f7_down;
    if (!visible_.load()) return;
    if (draw_disabled_.load()) return;

    std::lock_guard<std::mutex> lock(render_mutex_);
    if (!ensure_device(swapchain)) {
        static std::atomic<bool> logged{false};
        if (!logged.exchange(true)) core::diag_log("Present 回调：确保设备失败，未绘制叠加层");
        return;
    }
    refresh_log_cache();
    render(swapchain);
}

void Overlay::paint_panel(HDC dc, int panel_w, int panel_h) {
    bool background_drawn = false;
    if (gdiplus_token_ && background_image_) {
        Gdiplus::Image* image = static_cast<Gdiplus::Image*>(background_image_);
        const int image_w = static_cast<int>(image->GetWidth());
        const int image_h = static_cast<int>(image->GetHeight());
        if (image_w > 0 && image_h > 0) {
            Gdiplus::Graphics graphics(dc);
            graphics.SetInterpolationMode(Gdiplus::InterpolationModeHighQualityBicubic);
            graphics.SetPixelOffsetMode(Gdiplus::PixelOffsetModeHighQuality);
            // 封面裁切：按比例放满面板，居中裁掉多余部分
            const float scale = std::max(
                static_cast<float>(panel_w) / static_cast<float>(image_w),
                static_cast<float>(panel_h) / static_cast<float>(image_h));
            const float draw_w = static_cast<float>(image_w) * scale;
            const float draw_h = static_cast<float>(image_h) * scale;
            const float draw_x = (static_cast<float>(panel_w) - draw_w) * 0.5f;
            const float draw_y = (static_cast<float>(panel_h) - draw_h) * 0.5f;
            graphics.DrawImage(image, Gdiplus::RectF(draw_x, draw_y, draw_w, draw_h));
            // 半透明暗色遮罩，保证文字对比度
            Gdiplus::SolidBrush shade(Gdiplus::Color(115, 14, 12, 10));
            graphics.FillRectangle(&shade, 0, 0, panel_w, panel_h);
            graphics.Flush();
            background_drawn = true;
        }
    }
    if (!background_drawn) {
        const HBRUSH bg = CreateSolidBrush(RGB(20, 18, 16));
        RECT all{ 0, 0, panel_w, panel_h };
        FillRect(dc, &all, bg);
        DeleteObject(bg);
    }
    SetBkMode(dc, TRANSPARENT);
    draw_ornaments(dc, panel_w, panel_h);

    HFONT title_font = CreateFontW(-19, 0, 0, 0, FW_BOLD, FALSE, FALSE, FALSE,
        DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
        CLEARTYPE_QUALITY, DEFAULT_PITCH | FF_DONTCARE, L"Microsoft YaHei UI");
    HFONT usage_font = CreateFontW(-15, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
        DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
        CLEARTYPE_QUALITY, DEFAULT_PITCH | FF_DONTCARE, L"Microsoft YaHei UI");
    HFONT log_font = CreateFontW(-14, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
        DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
        CLEARTYPE_QUALITY, DEFAULT_PITCH | FF_DONTCARE, L"Microsoft YaHei UI");

    int y = kTextTop;
    const HGDIOBJ old_font = SelectObject(dc, title_font);
    SetTextColor(dc, RGB(214, 196, 160));
    {
        RECT tr{ kTextLeft, y, panel_w - kTextRight, y + kTitleLineHeight };
        const wchar_t* title = mhw_aillearn::is_english() ? kTitleEn : kTitleZh;
        DrawTextW(dc, title, -1, &tr, DT_LEFT | DT_TOP | DT_NOPREFIX | DT_SINGLELINE | DT_END_ELLIPSIS);
        y += kTitleLineHeight;
    }
    SelectObject(dc, usage_font);
    DeleteObject(title_font);
    const wchar_t* const* usage_lines = mhw_aillearn::is_english() ? kUsageLinesEn : kUsageLinesZh;
    constexpr int usage_count = 4;
    for (int i = 0; i < usage_count; ++i) {
        const wchar_t* line = usage_lines[i];
        RECT lr{ kTextLeft, y, panel_w - kTextRight, y + kUsageLineHeight };
        DrawTextW(dc, line, -1, &lr, DT_LEFT | DT_TOP | DT_NOPREFIX | DT_SINGLELINE | DT_END_ELLIPSIS);
        y += kUsageLineHeight;
    }
    {
        const HBRUSH sep_brush = CreateSolidBrush(RGB(120, 105, 75));
        RECT sep{ kTextLeft, y + 2, panel_w - kTextRight, y + 3 };
        FillRect(dc, &sep, sep_brush);
        DeleteObject(sep_brush);
        y += 8;
    }
    SelectObject(dc, log_font);
    int max_lines = (panel_h - y - 8) / kLogLineHeight;
    if (max_lines < 0) max_lines = 0;
    const int total = static_cast<int>(cached_.size());
    const int start = std::max(0, total - max_lines);
    for (int i = start; i < total; ++i) {
        const CachedLine& line = cached_[static_cast<std::size_t>(i)];
        const bool agent_success = line.text.find(L"代理当前招=") != std::wstring::npos
            || line.text.find(L"control current=") != std::wstring::npos;
        const bool agent_weight_skip = line.text.find(L"攻击占比不足") != std::wstring::npos
            || line.text.find(L"attack ratio too low") != std::wstring::npos;
        const bool agent_random_skip = line.text.find(L"交给原生 AI") != std::wstring::npos
            || line.text.find(L"handing back to native AI") != std::wstring::npos;
        if (agent_success) {
            SetTextColor(dc, RGB(110, 230, 130));
        } else if (agent_weight_skip) {
            SetTextColor(dc, RGB(255, 96, 96));
        } else if (agent_random_skip) {
            SetTextColor(dc, RGB(90, 200, 255));
        } else {
            switch (line.level) {
            case LogLevel::Error: SetTextColor(dc, RGB(235, 110, 100)); break;
            case LogLevel::Warn: SetTextColor(dc, RGB(240, 200, 90)); break;
            case LogLevel::Debug: SetTextColor(dc, RGB(160, 150, 138)); break;
            case LogLevel::Info:
            default: SetTextColor(dc, RGB(214, 196, 160)); break;
            }
        }
        RECT lr{ kTextLeft, y + (i - start) * kLogLineHeight,
                 panel_w - kTextRight, y + (i - start + 1) * kLogLineHeight };
        DrawTextW(dc, line.text.c_str(), static_cast<int>(line.text.size()), &lr,
            DT_LEFT | DT_TOP | DT_NOPREFIX | DT_SINGLELINE | DT_END_ELLIPSIS);
    }

    SelectObject(dc, old_font);
    if (usage_font) DeleteObject(usage_font);
    if (log_font) DeleteObject(log_font);
}

void Overlay::paint_window(HWND hwnd) {
    PAINTSTRUCT ps{};
    HDC dc = BeginPaint(hwnd, &ps);
    if (!dc) return;
    RECT rc{};
    GetClientRect(hwnd, &rc);
    const int w = rc.right - rc.left;
    const int h = rc.bottom - rc.top;
    if (w > 0 && h > 0 && sink_) {
        refresh_log_cache();
        painted_generation_ = last_generation_;
        HDC mem = CreateCompatibleDC(dc);
        if (mem) {
            BITMAPINFO bmi{};
            bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
            bmi.bmiHeader.biWidth = w;
            bmi.bmiHeader.biHeight = -h;
            bmi.bmiHeader.biPlanes = 1;
            bmi.bmiHeader.biBitCount = 32;
            bmi.bmiHeader.biCompression = BI_RGB;
            void* bits = nullptr;
            HBITMAP dib = CreateDIBSection(mem, &bmi, DIB_RGB_COLORS, &bits, nullptr, 0);
            if (dib && bits) {
                const HGDIOBJ old_bmp = SelectObject(mem, dib);
                paint_panel(mem, w, h);
                BitBlt(dc, 0, 0, w, h, mem, 0, 0, SRCCOPY);
                SelectObject(mem, old_bmp);
            }
            if (dib) DeleteObject(dib);
            DeleteDC(mem);
        }
    }
    EndPaint(hwnd, &ps);
}

void Overlay::on_ui_timer(HWND hwnd) {
    if (!running_.load() || !sink_) return;
    const bool active = foreground_is_current_process();
    const bool f6_down = active && ((GetAsyncKeyState(VK_F6) & 0x8000) != 0);
    if (f6_down && !f6_down_) visible_.store(!visible_.load());
    f6_down_ = f6_down;
    const bool f7_down = active && ((GetAsyncKeyState(VK_F7) & 0x8000) != 0);
    if (f7_down && !f7_down_) {
        mhw_aillearn::toggle_language();
        sink_->bump_generation();
    }
    f7_down_ = f7_down;

    const bool show = visible_.load() && !draw_disabled_.load() && active;
    if (!show) {
        if (IsWindowVisible(hwnd)) ShowWindow(hwnd, SW_HIDE);
        return;
    }
    const HWND fg = GetForegroundWindow();
    if (!fg || fg == hwnd) return;
    RECT client{};
    if (!GetClientRect(fg, &client)) return;
    POINT origin{ 0, 0 };
    ClientToScreen(fg, &origin);
    const int cw = client.right - client.left;
    const int ch = client.bottom - client.top;
    const int panel_w = std::min(kPanelMaxW, cw);
    const int panel_h = std::min(kPanelMaxH, ch);
    int x = origin.x + cw - panel_w - kPanelRightMargin;
    if (x < origin.x) x = origin.x;
    const int y = origin.y + static_cast<int>(kPanelY);
    if (x != last_win_x_ || y != last_win_y_ || panel_w != last_win_w_ || panel_h != last_win_h_) {
        last_win_x_ = x;
        last_win_y_ = y;
        last_win_w_ = panel_w;
        last_win_h_ = panel_h;
        SetWindowPos(hwnd, HWND_TOPMOST, x, y, panel_w, panel_h, SWP_NOACTIVATE);
        InvalidateRect(hwnd, nullptr, FALSE);
    }
    if (!IsWindowVisible(hwnd)) {
        ShowWindow(hwnd, SW_SHOWNOACTIVATE);
        InvalidateRect(hwnd, nullptr, FALSE);
    }
    if (sink_->generation() != painted_generation_) {
        InvalidateRect(hwnd, nullptr, FALSE);
    }
}

LRESULT CALLBACK Overlay::window_proc(HWND hwnd, UINT msg, WPARAM wparam, LPARAM lparam) {
    Overlay* self = nullptr;
    if (msg == WM_NCCREATE) {
        const auto* cs = reinterpret_cast<const CREATESTRUCTW*>(lparam);
        self = static_cast<Overlay*>(cs->lpCreateParams);
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
    } else {
        self = reinterpret_cast<Overlay*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    }
    switch (msg) {
    case WM_ERASEBKGND:
        return 1;
    case WM_TIMER:
        if (self) self->on_ui_timer(hwnd);
        return 0;
    case WM_PAINT:
        if (self) {
            self->paint_window(hwnd);
        } else {
            PAINTSTRUCT ps{};
            BeginPaint(hwnd, &ps);
            EndPaint(hwnd, &ps);
        }
        return 0;
    case WM_CLOSE:
        DestroyWindow(hwnd);
        return 0;
    case WM_DESTROY:
        PostQuitMessage(0);
        return 0;
    default:
        return DefWindowProcW(hwnd, msg, wparam, lparam);
    }
}

void Overlay::ui_thread_main() {
    if (quit_.load()) {
        running_.store(false);
        return;
    }
    WNDCLASSEXW wc{};
    wc.cbSize = sizeof(wc);
    wc.lpfnWndProc = &Overlay::window_proc;
    wc.hInstance = GetModuleHandleW(nullptr);
    wc.lpszClassName = kPanelWindowClass;
    if (!RegisterClassExW(&wc)) {
        core::diag_log("面板窗口类注册失败");
        running_.store(false);
        return;
    }
    const HWND hwnd = CreateWindowExW(
        WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE,
        kPanelWindowClass, L"MHW-AILearn Panel", WS_POPUP,
        0, 0, 200, 120, nullptr, nullptr, wc.hInstance, this);
    if (!hwnd) {
        core::diag_log("面板窗口创建失败");
        UnregisterClassW(kPanelWindowClass, wc.hInstance);
        running_.store(false);
        return;
    }
    SetLayeredWindowAttributes(hwnd, 0, kPanelWindowAlpha, LWA_ALPHA);
    window_.store(hwnd);
    SetTimer(hwnd, kPanelTimerId, kPanelTimerMs, nullptr);
    MSG msg{};
    while (GetMessageW(&msg, nullptr, 0, 0) > 0) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }
    KillTimer(hwnd, kPanelTimerId);
    window_.store(nullptr);
    UnregisterClassW(kPanelWindowClass, wc.hInstance);
    running_.store(false);
}

} // namespace mhw_aillearn::ui
