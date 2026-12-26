#include "mhwai_runtime.hpp"

#include <windows.h>
#include <objbase.h>
#include <safetyhook.hpp>

#include <cstdlib>
#include <cstdint>
#include <cstring>
#include <iostream>
#include <map>
#include <mutex>
#include <new>
#include <string>
#include <unordered_map>
#include <vector>

#include "core/diag_log.hpp"
#include <cstdio>
#include <utility>
#include "core/embedded_script.hpp"
#include "core/language.hpp"
#include "core/memory.hpp"
#include "ghidra_export.h"
#include "util.h"
namespace loader {}
#include "game_utils.h"
#include "lua_fast.h"

extern "C" void MHW_AILearn_WindowToggle();

namespace mhw_aillearn::runtime {
namespace {

constexpr char kLogPrefix[] = "[MHW-AILearn] ";

ui::LogSink* g_sink = nullptr;
lua_State* g_state = nullptr;
SafetyHookInline g_time_hook;
std::once_flag g_once;
bool g_ok = false;
int g_on_time_ref = LUA_NOREF;
std::string g_last_error;
std::recursive_mutex g_lua_mutex;
std::unordered_map<std::string, lua_Integer> g_int_variables;

struct MonsterInfo {
    int id = 0;
    int sub_id = 0;
};

std::unordered_map<void*, MonsterInfo> g_monsters;
SafetyHookInline g_monster_ctor_hook;
SafetyHookInline g_monster_dtor_hook;
SafetyHookInline g_monster_launch_hook;
long long g_monster_ctor_count = 0;
long long g_monster_ctor_added = 0;
long long g_monster_launch_added = 0;
long long g_monster_dtor_count = 0;
bool g_monster_hook_attempted = false;
ULONGLONG g_monster_hook_last_log = 0;
// 营地/据点静默期间暂停怪物钩子失败重试（由 Lua Main:setTownQuiet 通知）；离开静默允许立即重试。
static bool g_town_quiet = false;
static ULONGLONG g_monster_hook_retry_at = 0;

// 非战斗 Boss/小怪/环境物白名单（Monsters(zako) 的游戏怪物 id）：
// 这些怪物不记录进 g_monsters（GetAllMonster 不返回），Lua 侧不会加载/追踪它们；
// 钩子仍为函数级，但回调内立即跳过。
static bool IsNonCombatMonsterId(int id) {
    switch (id) {
        case 2: case 3: case 5: case 6: case 8:
        case 40: case 41: case 42: case 43: case 44: case 45: case 46: case 47:
        case 48: case 49: case 50: case 52: case 53: case 54: case 55: case 56:
        case 57: case 58: case 59:
        case 82: case 83: case 84: case 85: case 86: case 98:
            return true;
        default:
            return false;
    }
}

// 读怪物 id/sub（SEH 保护，避免无效指针崩溃）
static bool ReadMonsterIntSafe(const void* addr, int& value) {
    __try {
        value = *reinterpret_cast<const int*>(addr);
        return true;
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        return false;
    }
}

constexpr char kCompatScript[] = R"SCRIPT(
MHW_AILearn = MHW_AILearn or {}
MHW_AILearn.Player = MHW_AILearn.Player or {}
MHW_AILearn.Monster = MHW_AILearn.Monster or {}
local keyIds = {
    ['0']=48,['1']=49,['2']=50,['3']=51,['4']=52,['5']=53,['6']=54,['7']=55,['8']=56,['9']=57,
    insert=45,delete=46,home=36,['end']=35,pageup=33,pagedown=34,esc=27,space=32,enter=13,tab=9,backspace=8,
    shift=16,ctrl=17,alt=18,left=37,up=38,right=39,down=40,
    f1=112,f2=113,f3=114,f4=115,f5=116,f6=117,f7=118,f8=119,f9=120,f10=121,f11=122,f12=123,
    num0=96,num1=97,num2=98,num3=99,num4=100,num5=101,num6=102,num7=103,num8=104,num9=105,
    lmouse=1,rmouse=2,mmouse=4,bmouse=5
}
for c = string.byte('a'), string.byte('z') do keyIds[string.char(c)] = c - 32 end
function MHW_AILearn.keypad(Keys, Xbox)
    if type(Keys) == 'table' then
        local any = false
        for _, k in pairs(Keys) do
            any = true
            if not MHW_AILearn.keypad(k, Xbox) then return false end
        end
        return any
    end
    local id = Keys
    if type(id) == 'string' then
        id = keyIds[string.lower(id)] or tonumber(id) or -1
    end
    if type(id) ~= 'number' then return false end
    local f = MHW_AILearn_CheckKeyIsPressed
    if Xbox then f = MHW_AILearn_XCheckKeyIsPressed end
    if type(f) ~= 'function' then return false end
    local ok, pressed = pcall(f, id)
    return ok and pressed == true
end
)SCRIPT";

void log_line_bilingual(ui::LogLevel level, const std::string& zh, const std::string& en) {
    if (!g_sink || (zh.empty() && en.empty())) return;
    try {
        const std::string zh_text = (zh.compare(0, sizeof(kLogPrefix) - 1, kLogPrefix) == 0)
            ? zh : std::string(kLogPrefix) + zh;
        const std::string en_text = (en.compare(0, sizeof(kLogPrefix) - 1, kLogPrefix) == 0)
            ? en : std::string(kLogPrefix) + en;
        g_sink->write_bilingual(level, zh_text, en_text);
    } catch (const std::bad_alloc&) {
        core::report_out_of_memory("日志输出");
    } catch (...) {
    }
}

void log_line(ui::LogLevel level, const std::string& text) {
    log_line_bilingual(level, text, text);
}

void log_script_error(const char* where, const std::string& error) {
    std::string zh = std::string(kLogPrefix) + "脚本错误（" + where + "）：" + error;
    std::string en = std::string(kLogPrefix) + "Script error (" + where + "): " + error;
    if (zh == g_last_error) return;
    g_last_error = zh;
    log_line_bilingual(ui::LogLevel::Error, zh, en);
    core::diag_log(zh.c_str());
}

// 写入文件诊断日志（不经过 UI 面板）：供低频关键日志（如 [性能]）落盘，便于离线读取
int script_diag_log(lua_State* L) {
    const char* s = lua_tostring(L, 1);
    if (s != nullptr && *s != '\0') core::diag_log(s);
    return 0;
}

int script_print(lua_State* L) {
    try {
        const int n = lua_gettop(L);
        std::string out;
        for (int i = 1; i <= n; ++i) {
            if (i > 1) out += '\t';
            size_t len = 0;
            const char* s = luaL_tolstring(L, i, &len);
            if (s) out.append(s, len);
            lua_pop(L, 1);
        }
        log_line(ui::LogLevel::Info, out);
    } catch (const std::bad_alloc&) {
        core::report_out_of_memory("脚本输出");
    } catch (...) {
    }
    return 0;
}

void* script_alloc(void*, void* ptr, size_t, size_t nsize) {
    if (nsize == 0) {
        std::free(ptr);
        return nullptr;
    }
    void* out = std::realloc(ptr, nsize);
    if (!out) core::report_out_of_memory("脚本内存分配");
    return out;
}

std::string normalize_script_path(const char* raw) {
    if (!raw) return {};
    std::string p(raw);
    for (char& c : p) {
        if (c == '\\') c = '/';
    }
    while (p.rfind("./", 0) == 0) p.erase(0, 2);
    while (!p.empty() && p.front() == '/') p.erase(0, 1);
    return p;
}

int script_read_embedded_file(lua_State* L) {
    const char* raw = luaL_checkstring(L, 1);
    const std::string path = normalize_script_path(raw);
    const core::EmbeddedScriptFile* file = core::find_embedded_script(path);
    if (!file) {
        lua_pushnil(L);
        return 1;
    }
    lua_pushlstring(L, file->data, file->size);
    return 1;
}

int script_embedded_searcher(lua_State* L) {
    const char* module_name = luaL_checkstring(L, 1);
    std::string module(module_name ? module_name : "");
    for (char& c : module) {
        if (c == '.') c = '/';
    }
    const std::string path = module + ".lua";
    const core::EmbeddedScriptFile* file = core::find_embedded_script(path);
    if (!file) return 0;
    const std::string chunk_name = "=" + module;
    // On load failure the error message is on the stack and returned to require.
    luaL_loadbufferx(L, file->data, file->size, chunk_name.c_str(), "t");
    return 1;
}

void install_embedded_searcher(lua_State* L) {
    lua_getglobal(L, "package");
    if (!lua_istable(L, -1)) {
        lua_pop(L, 1);
        return;
    }
    lua_getfield(L, -1, "searchers");
    if (!lua_istable(L, -1)) {
        lua_pop(L, 2);
        return;
    }
    const int count = static_cast<int>(lua_rawlen(L, -1));
    for (int i = count; i >= 2; --i) {
        lua_rawgeti(L, -1, i);
        lua_rawseti(L, -2, i + 1);
    }
    lua_pushcfunction(L, script_embedded_searcher);
    lua_rawseti(L, -2, 2);
    lua_pop(L, 2);
}

int script_window_toggle(lua_State*) {
    MHW_AILearn_WindowToggle();
    return 0;
}

int script_get_all_monsters(lua_State* L) {
    lua_newtable(L);
    for (const auto& entry : g_monsters) {
        void* monster = entry.first;
        if (!monster) continue;
        const MonsterInfo& data = entry.second;
        lua_pushinteger(L, static_cast<lua_Integer>(reinterpret_cast<uintptr_t>(monster)));
        lua_newtable(L);
        lua_pushstring(L, "Id");
        lua_pushinteger(L, data.id);
        lua_settable(L, -3);
        lua_pushstring(L, "SubId");
        lua_pushinteger(L, data.sub_id);
        lua_settable(L, -3);
        lua_settable(L, -3);
    }
    return 1;
}

// 怪物钩子诊断统计：表内数量 + 构造/构造新增/动作捕获/销毁计数
int script_get_monster_hook_stats(lua_State* L) {
    lua_newtable(L);
    lua_pushinteger(L, static_cast<lua_Integer>(g_monsters.size()));
    lua_setfield(L, -2, "size");
    lua_pushinteger(L, static_cast<lua_Integer>(g_monster_ctor_count));
    lua_setfield(L, -2, "ctor");
    lua_pushinteger(L, static_cast<lua_Integer>(g_monster_ctor_added));
    lua_setfield(L, -2, "ctor_added");
    lua_pushinteger(L, static_cast<lua_Integer>(g_monster_launch_added));
    lua_setfield(L, -2, "launch_added");
    lua_pushinteger(L, static_cast<lua_Integer>(g_monster_dtor_count));
    lua_setfield(L, -2, "dtor");
    lua_pushboolean(L, static_cast<bool>(g_monster_ctor_hook));
    lua_setfield(L, -2, "hook_ctor");
    lua_pushboolean(L, static_cast<bool>(g_monster_dtor_hook));
    lua_setfield(L, -2, "hook_dtor");
    lua_pushboolean(L, static_cast<bool>(g_monster_launch_hook));
    lua_setfield(L, -2, "hook_launch");
    return 1;
}

// 安全钩子创建（带失败原因记录）：target 为空或 safetyhook 创建失败时输出类型/ip，便于定位临时冲突。
static safetyhook::InlineHook create_monster_inline_hook(void* target, void* fn, const char* name) {
    if (target == nullptr) {
        core::diag_log((std::string("怪物钩子目标为空：") + name).c_str());
        return {};
    }
    auto created = safetyhook::InlineHook::create(target, fn);
    if (!created) {
        char buf[192];
        std::snprintf(buf, sizeof(buf), "怪物钩子安装失败：%s（错误类型=%d ip=%p）",
            name, static_cast<int>(created.error().type),
            reinterpret_cast<void*>(created.error().ip));
        core::diag_log(buf);
        return {};
    }
    return std::move(*created);
}

// 营地静默开关：quiet=true 暂停钩子重试；quiet=false 清零重试计时，离开营地立即允许重试。
int script_set_town_quiet(lua_State* L) {
    const bool quiet = lua_toboolean(L, 1) != 0;
    if (g_town_quiet != quiet) {
        g_town_quiet = quiet;
        if (!quiet) g_monster_hook_retry_at = 0;
    }
    return 0;
}

void install_monster_hooks() {
    // 只补装缺失的钩子：已安装成功的钩子不再重建，避免覆盖有效钩子导致全部失效
    if (!g_monster_ctor_hook) {
        g_monster_ctor_hook = create_monster_inline_hook(MH::Monster::ctor,
            reinterpret_cast<void*>(+[](void* monster, int id, int subId) {
                try {
                    const int result = g_monster_ctor_hook.call<int>(monster, id, subId);
                    ++g_monster_ctor_count;
                    if (IsNonCombatMonsterId(id)) return result; // 非战斗白名单：不记录/不加载
                    if (g_monsters.find(monster) == g_monsters.end()) ++g_monster_ctor_added;
                    g_monsters[monster] = MonsterInfo{ id, subId };
                    return result;
                } catch (...) {
                    return 0;
                }
            }), "ctor");
    }
    if (!g_monster_dtor_hook) {
        g_monster_dtor_hook = create_monster_inline_hook(MH::Monster::dtor,
            reinterpret_cast<void*>(+[](void* monster) {
                try {
                    ++g_monster_dtor_count;
                    g_monsters.erase(monster);
                } catch (...) {
                }
                return g_monster_dtor_hook.call<int>(monster);
            }), "dtor");
    }
    // 兜底：从怪物动作启动处捕获未被构造钩子覆盖的怪物（例如特殊生成/克隆路径）
    if (!g_monster_launch_hook) {
        g_monster_launch_hook = create_monster_inline_hook(MH::Monster::LaunchAction,
            reinterpret_cast<void*>(+[](void* monster, unsigned int actionId) {
                try {
                    if (monster != nullptr && g_monsters.find(monster) == g_monsters.end()) {
                        int id = 0, sub = 0;
                        const unsigned char* base = reinterpret_cast<const unsigned char*>(monster);
                        if (ReadMonsterIntSafe(base + 0x12280, id)
                            && ReadMonsterIntSafe(base + 0x12288, sub)
                            && id >= 0 && id <= 99999
                            && !IsNonCombatMonsterId(id)) {
                            g_monsters[monster] = MonsterInfo{ id, sub };
                            ++g_monster_launch_added;
                        }
                    }
                } catch (...) {
                }
                return g_monster_launch_hook.call<bool>(monster, actionId);
            }), "launch");
    }
    const bool allOk = static_cast<bool>(g_monster_ctor_hook)
        && static_cast<bool>(g_monster_dtor_hook)
        && static_cast<bool>(g_monster_launch_hook);
    const ULONGLONG nowTick = GetTickCount64();
    // 首次尝试 / 全部成功 / 失败时每 10 秒最多记录一次，避免重试刷屏
    if (!g_monster_hook_attempted || allOk || (nowTick - g_monster_hook_last_log) >= 10000) {
        g_monster_hook_attempted = true;
        g_monster_hook_last_log = nowTick;
        core::diag_log(g_monster_ctor_hook ? "怪物构造钩子已安装" : "怪物构造钩子安装失败");
        core::diag_log(g_monster_dtor_hook ? "怪物析构钩子已安装" : "怪物析构钩子安装失败");
        core::diag_log(g_monster_launch_hook ? "怪物动作兜底钩子已安装" : "怪物动作兜底钩子安装失败");
    }
}

int lua_global_int_get(lua_State* L) {
    const char* name = lua_tostring(L, -1);
    const auto it = g_int_variables.find(name ? name : "");
    lua_pushinteger(L, it == g_int_variables.end() ? 0 : it->second);
    return 1;
}

int lua_global_int_set(lua_State* L) {
    const char* name = lua_tostring(L, 1);
    if (!name) return 0;
    try {
        g_int_variables[name] = lua_tointeger(L, 2);
    } catch (const std::bad_alloc&) {
        core::report_out_of_memory("AI 变量保存");
    }
    return 0;
}

int lua_memory_get_address(lua_State* L) {
    std::vector<int> bytes;
    const uintptr_t ptr = static_cast<uintptr_t>(lua_tointeger(L, 1));
    if (ptr == 0 || !utils::IsMemoryReadable(reinterpret_cast<void*>(ptr), sizeof(void*))) {
        lua_pushboolean(L, false);
        return 1;
    }
    lua_pushnil(L);
    while (lua_next(L, 2) != 0) {
        bytes.push_back(static_cast<int>(lua_tointeger(L, -1)));
        lua_pop(L, 1);
    }
    void* address = utils::GetPlot(reinterpret_cast<void*>(ptr), bytes);
    if (address != nullptr) {
        lua_pushinteger(L, static_cast<lua_Integer>(reinterpret_cast<uintptr_t>(address)));
    } else {
        lua_pushboolean(L, false);
    }
    return 1;
}

int lua_memory_get_data(lua_State* L) {
    const uintptr_t ptr = static_cast<uintptr_t>(lua_tointeger(L, 1));
    const char* type = lua_tostring(L, 2);
    if (!type) type = "";
    if (ptr == 0 || !utils::IsMemoryReadable(reinterpret_cast<void*>(ptr), sizeof(void*))) {
        lua_pushboolean(L, false);
        return 1;
    }
    if (std::strcmp(type, "int") == 0) {
        lua_pushinteger(L, *reinterpret_cast<int*>(ptr));
    } else if (std::strcmp(type, "float") == 0) {
        lua_pushnumber(L, *reinterpret_cast<float*>(ptr));
    } else if (std::strcmp(type, "bool") == 0) {
        lua_pushboolean(L, *reinterpret_cast<bool*>(ptr));
    } else if (std::strcmp(type, "byte") == 0) {
        lua_pushinteger(L, *reinterpret_cast<char*>(ptr));
    } else if (std::strcmp(type, "string") == 0) {
        const std::string memory_string = utils::ReadStringBounded(reinterpret_cast<void*>(ptr));
        lua_pushstring(L, memory_string.c_str());
    } else {
        lua_pushinteger(L, *reinterpret_cast<char*>(ptr));
    }
    return 1;
}

int lua_memory_set_data(lua_State* L) {
    const uintptr_t ptr = static_cast<uintptr_t>(lua_tointeger(L, 1));
    const char* type = lua_tostring(L, 2);
    if (!type) type = "";
    if (ptr == 0 || !utils::IsMemoryWritable(reinterpret_cast<void*>(ptr), sizeof(void*))) {
        lua_pushboolean(L, false);
        return 1;
    }
    bool ok = true;
    if (std::strcmp(type, "int") == 0) {
        *reinterpret_cast<int*>(ptr) = static_cast<int>(lua_tointeger(L, 3));
    } else if (std::strcmp(type, "float") == 0) {
        *reinterpret_cast<float*>(ptr) = static_cast<float>(lua_tonumber(L, 3));
    } else if (std::strcmp(type, "bool") == 0) {
        *reinterpret_cast<bool*>(ptr) = lua_toboolean(L, 3) != 0;
    } else if (std::strcmp(type, "byte") == 0) {
        *reinterpret_cast<char*>(ptr) = static_cast<char>(lua_tointeger(L, 3));
    } else {
        ok = false;
    }
    lua_pushboolean(L, ok);
    return 1;
}

// 热键读取共享逻辑：按下时再校验前台窗口，并缓存 30ms（同一帧多个热键只查一次窗口）
static bool CheckKeyPressedShared(int key) {
    if (GetKeyState(key) >= 0) return false;
    thread_local ULONGLONG lastWindowCheck = 0;
    thread_local bool windowFocused = false;
    const ULONGLONG now = GetTickCount64();
    if (lastWindowCheck == 0 || now - lastWindowCheck >= 30) {
        lastWindowCheck = now;
        windowFocused = Keyboard::CheckWindows();
    }
    return windowFocused;
}

int lua_key_is_pressed(lua_State* L) {
    const int key = static_cast<int>(lua_tointeger(L, -1));
    lua_pushboolean(L, CheckKeyPressedShared(key));
    return 1;
}

// 批量热键：一次 C++ 调用读取多个 VK，按参数顺序返回多个布尔（省每帧多次跨语言调用）
int lua_keys_mask(lua_State* L) {
    const int n = lua_gettop(L);
    for (int i = 1; i <= n; ++i) {
        const int key = static_cast<int>(lua_tointeger(L, i));
        lua_pushboolean(L, CheckKeyPressedShared(key));
    }
    return n;
}

// 热键按下沿批量：一次 C++ 调用返回 5 个键的按下沿（当前按下且上次未按下），
// 内部维护上次状态，替代 Lua 每轮 5 次 keyEdge 方法调用。
int lua_keys_edge_mask(lua_State* L) {
    static unsigned int lastMask = 0;
    const int n = lua_gettop(L);
    unsigned int cur = 0;
    for (int i = 1; i <= n && i <= 8; ++i) {
        const int key = static_cast<int>(lua_tointeger(L, i));
        if (CheckKeyPressedShared(key)) cur |= (1u << (i - 1));
    }
    for (int i = 1; i <= n && i <= 8; ++i) {
        const unsigned int bit = 1u << (i - 1);
        lua_pushboolean(L, (cur & bit) && !(lastMask & bit));
    }
    lastMask = cur;
    return n;
}

int lua_xkey_is_pressed(lua_State* L) {
    const int key = static_cast<int>(lua_tointeger(L, -1));
    lua_pushboolean(L, XboxPad::KeyIdHandle(key));
    return 1;
}

int script_report_error(lua_State* L) {
    const char* msg = lua_tostring(L, 1);
    if (msg) log_script_error("Lua", msg);
    return 0;
}

int lua_get_language(lua_State* L) {
    lua_pushboolean(L, mhw_aillearn::is_english());
    return 1;
}

int script_log_bilingual(lua_State* L) {
    const int level = static_cast<int>(lua_tointeger(L, 1));
    const char* zh = lua_tostring(L, 2);
    const char* en = lua_tostring(L, 3);
    if (!zh && !en) return 0;
    ui::LogLevel log_level = ui::LogLevel::Info;
    if (level == 1) log_level = ui::LogLevel::Error;
    else if (level == 3) log_level = ui::LogLevel::Debug;
    log_line_bilingual(log_level, zh ? zh : "", en ? en : (zh ? zh : ""));
    return 0;
}

int script_ensure_dir(lua_State* L) {
    const char* raw = lua_tostring(L, 1);
    if (!raw || !*raw) {
        lua_pushboolean(L, false);
        return 1;
    }
    std::string path(raw);
    for (char& c : path) if (c == '\\') c = '/';
    while (path.size() > 1 && path.back() == '/') path.pop_back();
    bool ok = true;
    const size_t start = (path.size() >= 2 && path[1] == ':') ? 2 : 0;
    size_t pos = start;
    while (true) {
        pos = path.find('/', pos + 1);
        const std::string sub = (pos == std::string::npos) ? path : path.substr(0, pos);
        if (!sub.empty() && sub != ".") {
            if (!CreateDirectoryA(sub.c_str(), nullptr)) {
                const DWORD err = GetLastError();
                if (err != ERROR_ALREADY_EXISTS) {
                    ok = false;
                    break;
                }
            }
        }
        if (pos == std::string::npos) break;
    }
    lua_pushboolean(L, ok);
    return 1;
}

void register_ai_api(lua_State* L) {
    lua_register(L, "print", script_print);
    lua_register(L, "MHW_AILearn_GetAddress", lua_memory_get_address);
    lua_register(L, "MHW_AILearn_GetAddressData", lua_memory_get_data);
    lua_register(L, "MHW_AILearn_SetAddressData", lua_memory_set_data);
    lua_register(L, "MHW_AILearn_ReadIntFast", System_Fast_ReadInt);
    lua_register(L, "MHW_AILearn_ReadFloatFast", System_Fast_ReadFloat);
    lua_register(L, "MHW_AILearn_GetAddressFast1", System_Fast_GetAddress1);
    lua_register(L, "MHW_AILearn_GetMonsterSnapshot", System_Fast_GetMonsterSnapshot);
    lua_register(L, "MHW_AILearn_GetPlayerSnapshot", System_Fast_GetPlayerSnapshot);
    lua_register(L, "MHW_AILearn_GetFrameSnapshot", System_Fast_GetFrameSnapshot);
    lua_register(L, "MHW_AILearn_ReadParty", System_Fast_ReadParty);
    lua_register(L, "PerfNow", System_Fast_PerfNow);
    lua_register(L, "MHW_AILearn_SetMonsterFsm", System_Fast_SetMonsterFsm);
    lua_register(L, "MHW_AILearn_GlobalVariable_int", lua_global_int_get);
    lua_register(L, "MHW_AILearn_setGlobalVariable_int", lua_global_int_set);
    lua_register(L, "MHW_AILearn_CheckKeyIsPressed", lua_key_is_pressed);
    lua_register(L, "MHW_AILearn_CheckKeysMask", lua_keys_mask);
    lua_register(L, "MHW_AILearn_CheckKeysEdgeMask", lua_keys_edge_mask);
    lua_register(L, "MHW_AILearn_XCheckKeyIsPressed", lua_xkey_is_pressed);
    lua_register(L, "MHW_AILearn_GetAllMonster", script_get_all_monsters);
    lua_register(L, "MHW_AILearn_GetMonsterHookStats", script_get_monster_hook_stats);
    lua_register(L, "MHW_AILearn_SetTownQuiet", script_set_town_quiet);
    lua_register(L, "MHW_AILearn_WindowToggle", script_window_toggle);
    lua_register(L, "MHW_AILearn_ReadEmbeddedFile", script_read_embedded_file);
    lua_register(L, "MHW_AILearn_ReportError", script_report_error);
    lua_register(L, "MHW_AILearn_EnsureDir", script_ensure_dir);
    lua_register(L, "MHW_AILearn_GetLanguage", lua_get_language);
    lua_register(L, "MHW_AILearn_LogBilingual", script_log_bilingual);
    lua_register(L, "MHW_AILearn_DiagLog", script_diag_log);
}

bool run_loaded_chunk(lua_State* L, int load_err, const char* where) {
    if (load_err != LUA_OK) {
        if (load_err == LUA_ERRMEM) {
            lua_pop(L, 1);
            core::throw_out_of_memory(where);
        }
        const char* msg = lua_tostring(L, -1);
        log_script_error(where, msg ? msg : "（未知）");
        lua_pop(L, 1);
        return false;
    }
    const int run_err = lua_pcall(L, 0, 0, 0);
    if (run_err != LUA_OK) {
        if (run_err == LUA_ERRMEM) {
            lua_pop(L, 1);
            core::throw_out_of_memory(where);
        }
        const char* msg = lua_tostring(L, -1);
        log_script_error(where, msg ? msg : "（未知）");
        lua_pop(L, 1);
        return false;
    }
    return true;
}

bool load_embedded_script(lua_State* L, const core::EmbeddedScriptFile& file) {
    const int load_err = luaL_loadbufferx(L, file.data, file.size, "=(MHW-AILearn)", "t");
    return run_loaded_chunk(L, load_err, "脚本加载失败");
}

bool call_global(lua_State* L, const char* name, const char* label) {
    lua_getglobal(L, name);
    if (!lua_isfunction(L, -1)) {
        lua_pop(L, 1);
        return true;
    }
    const int err = lua_pcall(L, 0, 0, 0);
    if (err != LUA_OK) {
        if (err == LUA_ERRMEM) {
            lua_pop(L, 1);
            core::throw_out_of_memory(label);
        }
        const char* msg = lua_tostring(L, -1);
        log_script_error(label, msg ? msg : "（未知）");
        lua_pop(L, 1);
        return false;
    }
    return true;
}

void run_on_time(lua_State* L) {
    if (!L) return;
    if (g_on_time_ref == LUA_NOREF) {
        lua_getglobal(L, "on_time");
        if (!lua_isfunction(L, -1)) {
            lua_pop(L, 1);
            return;
        }
        g_on_time_ref = luaL_ref(L, LUA_REGISTRYINDEX);
    }
    lua_rawgeti(L, LUA_REGISTRYINDEX, g_on_time_ref);
    const int err = lua_pcall(L, 0, 0, 0);
    if (err != LUA_OK) {
        if (err == LUA_ERRMEM) {
            lua_pop(L, 1);
            core::throw_out_of_memory("帧更新");
        }
        const char* msg = lua_tostring(L, -1);
        log_script_error("帧更新", msg ? msg : "（未知）");
        lua_pop(L, 1);
    }
}

void install_time_hook() {
    g_time_hook = safetyhook::create_inline(MH::World::MapClockLocal,
        reinterpret_cast<void*>(+[](float* clock, float clock2) {
            try {
                std::unique_lock<std::recursive_mutex> lock(g_lua_mutex, std::try_to_lock);
                if (lock.owns_lock() && g_state) {
                    // 怪物钩子曾安装失败时每秒重试（覆盖加载时序/其它 mod 冲突的临时失败）
                    if (!g_town_quiet && (!g_monster_ctor_hook || !g_monster_dtor_hook || !g_monster_launch_hook)) {
                        // 失败重试降频：每 10 秒一次、最多 30 次（5 分钟）；营地静默期间暂停，离开营地立即允许重试。
                        static int monsterHookRetryCount = 0;
                        const ULONGLONG nowTick = GetTickCount64();
                        if (monsterHookRetryCount < 30 && nowTick >= g_monster_hook_retry_at) {
                            g_monster_hook_retry_at = nowTick + 10000;
                            ++monsterHookRetryCount;
                            install_monster_hooks();
                        }
                    }
                    // Only the update needed by the AI runtime; no chat/scene logic.
                    XboxPad::Updata();
                    run_on_time(g_state);
                }
            } catch (const std::bad_alloc&) {
                core::report_out_of_memory("帧更新");
            } catch (...) {
            }
            return g_time_hook.call<int>(clock, clock2);
        }));
    if (g_time_hook) core::diag_log("帧钩子已安装");
    else core::diag_log("帧钩子安装失败");
}

bool init_runtime(ui::LogSink* sink) {
    g_sink = sink;
    if (!g_sink) return false;
    core::diag_log("AI 初始化开始");

    lua_State* L = lua_newstate(script_alloc, nullptr);
    if (!L) {
        log_line_bilingual(ui::LogLevel::Error,
            "AI 运行时初始化失败（内存不足）", "AI runtime initialization failed (out of memory)");
        core::diag_log("脚本状态创建失败");
        return false;
    }
    core::diag_log("脚本状态已创建");
    luaL_openlibs(L);
    install_embedded_searcher(L);
    register_ai_api(L);
    core::diag_log("基础库与接口已就绪");

    const int compat_err = luaL_dostring(L, kCompatScript);
    if (compat_err != LUA_OK) {
        if (compat_err == LUA_ERRMEM) {
            lua_pop(L, 1);
            core::throw_out_of_memory("全局表初始化");
        }
        const char* msg = lua_tostring(L, -1);
        log_script_error("全局表初始化失败", msg ? msg : "(unknown)");
        lua_pop(L, 1);
        core::diag_log("全局表初始化失败");
        lua_close(L);
        return false;
    }
    core::diag_log("全局表已就绪");

    try {
        install_monster_hooks();
        core::diag_log("怪物接口钩子已安装");
    } catch (const std::bad_alloc&) {
        core::report_out_of_memory("怪物接口初始化");
        core::diag_log("怪物接口初始化内存不足");
        lua_close(L);
        return false;
    } catch (...) {
        log_line_bilingual(ui::LogLevel::Error,
            "怪物接口初始化异常", "Monster interface initialization failed");
        core::diag_log("怪物接口初始化异常");
    }

    const core::EmbeddedScriptFile* main_file = core::find_embedded_script("ai_main.lua");
    if (!main_file) {
        log_line_bilingual(ui::LogLevel::Error,
            "内嵌脚本资源缺失", "Embedded script resources missing");
        core::diag_log("内嵌脚本资源缺失");
        lua_close(L);
        return false;
    }
    if (!load_embedded_script(L, *main_file)) {
        core::diag_log("AI 脚本加载失败");
        lua_close(L);
        return false;
    }
    core::diag_log("AI 脚本已加载");

    {
        std::lock_guard<std::recursive_mutex> lock(g_lua_mutex);
        g_state = L;
        call_global(L, "on_init", "初始化回调");
    }
    core::diag_log("初始化回调已完成");
    install_time_hook();
    log_line_bilingual(ui::LogLevel::Info, "AI 运行时已就绪", "AI runtime ready");
    core::diag_log("AI 运行时已启动");
    return true;
}

} // namespace

bool start(ui::LogSink* sink) {
    try {
        std::call_once(g_once, [sink]() { g_ok = init_runtime(sink); });
    } catch (const std::bad_alloc&) {
        core::report_out_of_memory("AI 运行时启动");
        core::diag_log("AI 运行时启动内存不足");
        return false;
    } catch (...) {
        log_line_bilingual(ui::LogLevel::Error,
            "AI 运行时启动异常", "AI runtime start failed");
        core::diag_log("AI 运行时启动异常");
        return false;
    }
    return g_ok;
}

void stop() {
    if (g_time_hook) g_time_hook.reset();
    std::lock_guard<std::recursive_mutex> lock(g_lua_mutex);
    if (g_state) {
        lua_close(g_state);
        g_state = nullptr;
    }
    g_on_time_ref = LUA_NOREF;
    core::diag_log("AI 运行时已停止");
}

} // namespace mhw_aillearn::runtime
