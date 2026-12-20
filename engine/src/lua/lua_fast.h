#pragma once
// =============================================================================
// MhwAiRuntime hot-path APIs (fork)
//
// 目标：把「每帧大量 GetAddressData/SetAddressData」合并成 1~2 次 C++ 调用，
// 并绕过每次读写的 VirtualQuery 检查，改用 __try/__except 直接访问。
//
// 只读/写已经由上层校验过生命周期的指针（玩家、怪物）；未校验的地址仍应
// 使用原有的 GetAddressData/SetAddressData。
// =============================================================================

#include <windows.h>
#include <cstdint>
#include <unordered_map>
#include <vector>
#include <lua.hpp>
#include "ghidra_export.h"

namespace LuaFast {

template <typename T>
static bool Read(uintptr_t addr, T& out) {
    __try {
        out = *reinterpret_cast<const T*>(addr);
        return true;
    }
    __except (EXCEPTION_EXECUTE_HANDLER) {
        return false;
    }
}

template <typename T>
static bool Write(uintptr_t addr, T value) {
    __try {
        *reinterpret_cast<T*>(addr) = value;
        return true;
    }
    __except (EXCEPTION_EXECUTE_HANDLER) {
        return false;
    }
}

static float Clamp01(float v) {
    if (v < 0.0f) return 0.0f;
    if (v > 1.0f) return 1.0f;
    return v;
}

struct MonsterPtrCache {
    uintptr_t hpPtr;
    uintptr_t actionPtr;
    int fsm;
    ULONGLONG stamp;
};

struct PlayerPtrCache {
    uintptr_t hpPtr;
    ULONGLONG stamp;
};

// 固定游戏版本下的指针缓存：fsm 变化或超过 1 秒才重新解析指针。
static thread_local std::unordered_map<uintptr_t, MonsterPtrCache> g_monsterPtrCache;
static thread_local std::unordered_map<uintptr_t, PlayerPtrCache> g_playerPtrCache;

struct MonsterSnapshot {
    uintptr_t ptr = 0;
    uintptr_t hpPtr = 0;
    uintptr_t actionPtr = 0;
    int fsm = 0;
    float hp = 0.0f;
    float hpMax = 0.0f;
    bool hpValid = false;
    float x = 0.0f;
    float y = 0.0f;
    float z = 0.0f;
    float frame = 0.0f;
    float frameEnd = 0.0f;
};

struct PlayerSnapshot {
    uintptr_t ptr = 0;
    uintptr_t hpPtr = 0;
    float hp = 0.0f;
    float hpMax = 0.0f;
    bool hpValid = false;
    float x = 0.0f;
    float y = 0.0f;
    float z = 0.0f;
};

static bool ReadMonsterSnapshot(uintptr_t ptr, MonsterSnapshot& out) {
    if (ptr < 0x10000) return false;

    int fsm = 0;
    if (!Read(ptr + 0x6278, fsm)) return false;

    ULONGLONG now = GetTickCount64();
    auto& cache = g_monsterPtrCache;
    auto cached = cache.find(ptr);
    bool cacheOk = cached != cache.end()
        && cached->second.fsm == fsm
        && (now - cached->second.stamp) < 1000;

    uintptr_t hpPtr = cacheOk ? cached->second.hpPtr : 0;
    uintptr_t actionPtr = cacheOk ? cached->second.actionPtr : 0;
    float hp = 0.0f, hpMax = 0.0f;
    bool hpValid = false;

    if (hpPtr != 0) {
        float h = 0.0f, m = 0.0f;
        if (Read(hpPtr + 0x64, h) && Read(hpPtr + 0x60, m) && m > 0.0f) {
            hp = h;
            hpMax = m;
            hpValid = true;
        } else {
            hpPtr = 0;
        }
    }
    if (hpPtr == 0 && Read(ptr + 0x7670, hpPtr) && hpPtr != 0) {
        float h = 0.0f, m = 0.0f;
        if (Read(hpPtr + 0x64, h) && Read(hpPtr + 0x60, m) && m > 0.0f) {
            hp = h;
            hpMax = m;
            hpValid = true;
        }
    }

    float x = 0.0f, y = 0.0f, z = 0.0f;
    Read(ptr + 0x160, x);
    Read(ptr + 0x164, y);
    Read(ptr + 0x168, z);

    float frame = 0.0f, frameEnd = 0.0f;
    if (actionPtr != 0) {
        Read(actionPtr + 0x10C, frame);
        Read(actionPtr + 0x114, frameEnd);
        if (frameEnd <= 0.001f) actionPtr = 0;
    }
    if (actionPtr == 0 && Read(ptr + 0x468, actionPtr) && actionPtr != 0) {
        Read(actionPtr + 0x10C, frame);
        Read(actionPtr + 0x114, frameEnd);
    }

    cache[ptr] = { hpPtr, actionPtr, fsm, now };
    if (cache.size() > 128) {
        for (auto it = cache.begin(); it != cache.end();) {
            if (now - it->second.stamp > 5000) it = cache.erase(it);
            else ++it;
        }
    }

    out.ptr = ptr;
    out.hpPtr = hpPtr;
    out.actionPtr = actionPtr;
    out.fsm = fsm;
    out.hp = hp;
    out.hpMax = hpMax;
    out.hpValid = hpValid;
    out.x = x;
    out.y = y;
    out.z = z;
    out.frame = frame;
    out.frameEnd = frameEnd;
    return true;
}

static bool ReadPlayerSnapshot(uintptr_t ptr, PlayerSnapshot& out) {
    if (ptr < 0x10000) return false;

    ULONGLONG now = GetTickCount64();
    auto& cache = g_playerPtrCache;
    auto cached = cache.find(ptr);
    uintptr_t hpPtr = (cached != cache.end() && (now - cached->second.stamp) < 5000)
        ? cached->second.hpPtr : 0;
    float hp = 0.0f, hpMax = 0.0f;
    bool hpValid = false;

    if (hpPtr != 0) {
        float h = 0.0f, m = 0.0f;
        if (Read(hpPtr + 0x64, h) && Read(hpPtr + 0x60, m) && m > 0.0f) {
            hp = h;
            hpMax = m;
            hpValid = true;
        } else {
            hpPtr = 0;
        }
    }
    if (hpPtr == 0 && Read(ptr + 0x7630, hpPtr) && hpPtr != 0) {
        float h = 0.0f, m = 0.0f;
        if (Read(hpPtr + 0x64, h) && Read(hpPtr + 0x60, m) && m > 0.0f) {
            hp = h;
            hpMax = m;
            hpValid = true;
        }
    }

    cache[ptr] = { hpPtr, now };
    if (cache.size() > 64) {
        for (auto it = cache.begin(); it != cache.end();) {
            if (now - it->second.stamp > 10000) it = cache.erase(it);
            else ++it;
        }
    }

    float x = 0.0f, y = 0.0f, z = 0.0f;
    Read(ptr + 0x160, x);
    Read(ptr + 0x164, y);
    Read(ptr + 0x168, z);

    out.ptr = ptr;
    out.hpPtr = hpPtr;
    out.hp = hp;
    out.hpMax = hpMax;
    out.hpValid = hpValid;
    out.x = x;
    out.y = y;
    out.z = z;
    return true;
}

static void SetMonsterSnapshotTable(lua_State* L, int idx, const MonsterSnapshot& s) {
    lua_pushinteger(L, (lua_Integer)s.ptr);
    lua_setfield(L, idx, "ptr");
    lua_pushinteger(L, s.fsm);
    lua_setfield(L, idx, "fsm");
    lua_pushboolean(L, true);
    lua_setfield(L, idx, "fsm_valid");
    lua_pushnumber(L, (lua_Number)s.hp);
    lua_setfield(L, idx, "hp");
    lua_pushnumber(L, (lua_Number)s.hpMax);
    lua_setfield(L, idx, "hp_max");
    lua_pushboolean(L, s.hpValid);
    lua_setfield(L, idx, "hp_valid");
    lua_pushboolean(L, s.hpValid && s.hp <= 0.01f);
    lua_setfield(L, idx, "dead");
    lua_pushnumber(L, (lua_Number)s.x);
    lua_setfield(L, idx, "x");
    lua_pushnumber(L, (lua_Number)s.y);
    lua_setfield(L, idx, "y");
    lua_pushnumber(L, (lua_Number)s.z);
    lua_setfield(L, idx, "z");
    lua_pushnumber(L, (lua_Number)s.frame);
    lua_setfield(L, idx, "frame");
    lua_pushnumber(L, (lua_Number)s.frameEnd);
    lua_setfield(L, idx, "frame_end");
    lua_pushnumber(L, (lua_Number)(s.frameEnd > 0.001f ? Clamp01(s.frame / s.frameEnd) : 0.0f));
    lua_setfield(L, idx, "progress");
    lua_pushinteger(L, (lua_Integer)s.hpPtr);
    lua_setfield(L, idx, "hp_ptr");
    lua_pushinteger(L, (lua_Integer)s.actionPtr);
    lua_setfield(L, idx, "action_ptr");
}

static void SetPlayerSnapshotTable(lua_State* L, int idx, const PlayerSnapshot& s) {
    lua_pushinteger(L, (lua_Integer)s.ptr);
    lua_setfield(L, idx, "ptr");
    lua_pushnumber(L, (lua_Number)s.hp);
    lua_setfield(L, idx, "hp");
    lua_pushnumber(L, (lua_Number)s.hpMax);
    lua_setfield(L, idx, "hp_max");
    lua_pushboolean(L, s.hpValid);
    lua_setfield(L, idx, "hp_valid");
    lua_pushboolean(L, s.hpValid && s.hp <= 0.01f);
    lua_setfield(L, idx, "dead");
    lua_pushnumber(L, (lua_Number)s.x);
    lua_setfield(L, idx, "x");
    lua_pushnumber(L, (lua_Number)s.y);
    lua_setfield(L, idx, "y");
    lua_pushnumber(L, (lua_Number)s.z);
    lua_setfield(L, idx, "z");
    lua_pushinteger(L, (lua_Integer)s.hpPtr);
    lua_setfield(L, idx, "hp_ptr");
}

static int PushRegistryTable(lua_State* L, const char* key) {
    lua_getfield(L, LUA_REGISTRYINDEX, key);
    if (!lua_istable(L, -1)) {
        lua_pop(L, 1);
        lua_newtable(L);
        lua_pushvalue(L, -1);
        lua_setfield(L, LUA_REGISTRYINDEX, key);
    }
    return lua_gettop(L);
}

static int PushChildTable(lua_State* L, int parentIdx, const char* key) {
    lua_getfield(L, parentIdx, key);
    if (!lua_istable(L, -1)) {
        lua_pop(L, 1);
        lua_newtable(L);
        lua_pushvalue(L, -1);
        lua_setfield(L, parentIdx, key);
    }
    return lua_gettop(L);
}

} // namespace LuaFast

// -----------------------------------------------------------------------------
// 快速标量读取：地址由调用方保证合法，失败返回 false
// -----------------------------------------------------------------------------
static int System_Fast_ReadInt(lua_State* pL) {
    uintptr_t addr = (uintptr_t)lua_tointeger(pL, 1);
    int value = 0;
    if (addr == 0 || !LuaFast::Read(addr, value)) {
        lua_pushboolean(pL, false);
        return 1;
    }
    lua_pushinteger(pL, value);
    return 1;
}

static int System_Fast_ReadFloat(lua_State* pL) {
    uintptr_t addr = (uintptr_t)lua_tointeger(pL, 1);
    float value = 0.0f;
    if (addr == 0 || !LuaFast::Read(addr, value)) {
        lua_pushboolean(pL, false);
        return 1;
    }
    lua_pushnumber(pL, (lua_Number)value);
    return 1;
}

static int System_Fast_ReadPtr(lua_State* pL) {
    uintptr_t addr = (uintptr_t)lua_tointeger(pL, 1);
    uintptr_t value = 0;
    if (addr == 0 || !LuaFast::Read(addr, value)) {
        lua_pushboolean(pL, false);
        return 1;
    }
    lua_pushinteger(pL, (lua_Integer)value);
    return 1;
}

// -----------------------------------------------------------------------------
// 快速指针链：GetAddressFast1(base, off) / GetAddressFast2(base, off1, off2)
// base 是堆地址，不再经过模块自动解引用
// -----------------------------------------------------------------------------
static int System_Fast_GetAddress1(lua_State* pL) {
    uintptr_t base = (uintptr_t)lua_tointeger(pL, 1);
    uintptr_t off = (uintptr_t)lua_tointeger(pL, 2);
    uintptr_t value = 0;
    if (base == 0 || !LuaFast::Read(base + off, value) || value == 0) {
        lua_pushboolean(pL, false);
        return 1;
    }
    lua_pushinteger(pL, (lua_Integer)value);
    return 1;
}

static int System_Fast_GetAddress2(lua_State* pL) {
    uintptr_t base = (uintptr_t)lua_tointeger(pL, 1);
    uintptr_t off1 = (uintptr_t)lua_tointeger(pL, 2);
    uintptr_t off2 = (uintptr_t)lua_tointeger(pL, 3);
    uintptr_t value = 0;
    if (base == 0 || !LuaFast::Read(base + off1, value) || value == 0) {
        lua_pushboolean(pL, false);
        return 1;
    }
    if (!LuaFast::Read(value + off2, value) || value == 0) {
        lua_pushboolean(pL, false);
        return 1;
    }
    lua_pushinteger(pL, (lua_Integer)value);
    return 1;
}

// -----------------------------------------------------------------------------
// 怪物快照：一次调用返回 fsm/血量/坐标/动作帧，替代十几次 GetAddressData
// -----------------------------------------------------------------------------
static bool PushMonsterSnapshot(lua_State* pL, uintptr_t ptr) {
    LuaFast::MonsterSnapshot snap;
    if (!LuaFast::ReadMonsterSnapshot(ptr, snap)) return false;
    lua_createtable(pL, 0, 16);
    LuaFast::SetMonsterSnapshotTable(pL, lua_gettop(pL), snap);
    return true;
}

static int System_Fast_GetMonsterSnapshot(lua_State* pL) {
    uintptr_t ptr = (uintptr_t)lua_tointeger(pL, 1);
    if (!PushMonsterSnapshot(pL, ptr)) lua_pushboolean(pL, false);
    return 1;
}

// -----------------------------------------------------------------------------
// 玩家快照
// -----------------------------------------------------------------------------
static bool PushPlayerSnapshot(lua_State* pL, uintptr_t ptr) {
    LuaFast::PlayerSnapshot snap;
    if (!LuaFast::ReadPlayerSnapshot(ptr, snap)) return false;
    lua_createtable(pL, 0, 10);
    LuaFast::SetPlayerSnapshotTable(pL, lua_gettop(pL), snap);
    return true;
}

static int System_Fast_GetPlayerSnapshot(lua_State* pL) {
    uintptr_t ptr = (uintptr_t)lua_tointeger(pL, 1);
    if (!PushPlayerSnapshot(pL, ptr)) lua_pushboolean(pL, false);
    return 1;
}

// 每帧快照：Lua 传入本帧关心的怪物指针数组，C++ 一次返回玩家 + 这批怪物。
// 这样一帧只有 1 次 Lua→C 调用，不需要在 Lua 里逐只怪调用 GetMonsterSnapshot。
static int System_Fast_GetFrameSnapshot(lua_State* pL) {
    // 复用快照表：避免每帧为玩家/怪物/外层数组创建大量 Lua 表造成 GC 压力。
    // 脚本侧只在当前帧读取快照字段并复制成自己的表，不跨帧持有这些缓存表。
    const int cacheIdx = LuaFast::PushRegistryTable(pL, "MHW-AILearn.FrameSnapCache");
    const int dataIdx = LuaFast::PushChildTable(pL, cacheIdx, "data");
    const int monstersIdx = LuaFast::PushChildTable(pL, dataIdx, "monsters");
    const int playerIdx = LuaFast::PushChildTable(pL, cacheIdx, "player");
    const int monTablesIdx = LuaFast::PushChildTable(pL, cacheIdx, "monster_tables");

    uintptr_t playerPtr = 0;
    if (MH::Player::PlayerBasePlot != nullptr) {
        uintptr_t base = (uintptr_t)(*(undefined**)MH::Player::PlayerBasePlot);
        if (base != 0) {
            LuaFast::Read(base + 0x50, playerPtr);
        }
    }
    LuaFast::PlayerSnapshot playerSnap;
    if (playerPtr != 0 && LuaFast::ReadPlayerSnapshot(playerPtr, playerSnap)) {
        LuaFast::SetPlayerSnapshotTable(pL, playerIdx, playerSnap);
        lua_pushvalue(pL, playerIdx);
    } else {
        lua_pushnil(pL);
    }
    lua_setfield(pL, dataIdx, "player");

    const int oldCount = (int)lua_rawlen(pL, monstersIdx);
    int outIndex = 1;
    if (lua_istable(pL, 1)) {
        int count = (int)lua_rawlen(pL, 1);
        for (int i = 1; i <= count; ++i) {
            lua_rawgeti(pL, 1, i);
            uintptr_t ptr = (uintptr_t)lua_tointeger(pL, -1);
            lua_pop(pL, 1);
            if (ptr < 0x10000) continue;

            LuaFast::MonsterSnapshot monSnap;
            if (!LuaFast::ReadMonsterSnapshot(ptr, monSnap)) continue;

            lua_pushinteger(pL, (lua_Integer)ptr);
            lua_rawget(pL, monTablesIdx);
            if (!lua_istable(pL, -1)) {
                lua_pop(pL, 1);
                lua_newtable(pL);
                lua_pushinteger(pL, (lua_Integer)ptr);
                lua_pushvalue(pL, -2);
                lua_rawset(pL, monTablesIdx);
            }
            LuaFast::SetMonsterSnapshotTable(pL, lua_gettop(pL), monSnap);
            lua_pushvalue(pL, -1);
            lua_rawseti(pL, monstersIdx, outIndex++);
            lua_pop(pL, 1);
        }
    }
    for (int i = outIndex; i <= oldCount; ++i) {
        lua_pushnil(pL);
        lua_rawseti(pL, monstersIdx, i);
    }
    lua_pushvalue(pL, dataIdx);
    return 1;
}

// -----------------------------------------------------------------------------
// 复合写入：一次写完 0x6284/0x6288/0x628C/0x6290
// -----------------------------------------------------------------------------
static int System_Fast_SetMonsterFsm(lua_State* pL) {
    uintptr_t ptr = (uintptr_t)lua_tointeger(pL, 1);
    int fsm = (int)lua_tointeger(pL, 2);
    if (ptr < 0x10000 || fsm <= 0) {
        lua_pushboolean(pL, false);
        return 1;
    }

    if (!LuaFast::Write<int>(ptr + 0x6284, 1)) {
        lua_pushboolean(pL, false);
        return 1;
    }
    if (!LuaFast::Write<int>(ptr + 0x6288, fsm)) {
        LuaFast::Write<int>(ptr + 0x6284, 0);
        lua_pushboolean(pL, false);
        return 1;
    }
    LuaFast::Write<int>(ptr + 0x628C, 1);
    LuaFast::Write<int>(ptr + 0x6290, fsm);
    lua_pushboolean(pL, true);
    return 1;
}

// -----------------------------------------------------------------------------
// 注册辅助：在 lua_register.h 的 Memory 区调用
// -----------------------------------------------------------------------------
static void RegisterLuaFast(lua_State* L) {
    lua_register(L, "ReadIntFast", System_Fast_ReadInt);
    lua_register(L, "ReadFloatFast", System_Fast_ReadFloat);
    lua_register(L, "ReadPtrFast", System_Fast_ReadPtr);
    lua_register(L, "GetAddressFast1", System_Fast_GetAddress1);
    lua_register(L, "GetAddressFast2", System_Fast_GetAddress2);
    lua_register(L, "GetMonsterSnapshot", System_Fast_GetMonsterSnapshot);
    lua_register(L, "GetPlayerSnapshot", System_Fast_GetPlayerSnapshot);
    lua_register(L, "GetFrameSnapshot", System_Fast_GetFrameSnapshot);
    lua_register(L, "SetMonsterFsm", System_Fast_SetMonsterFsm);
}
