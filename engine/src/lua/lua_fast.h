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
#include <cmath>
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

struct MonsterPtrCacheEntry {
    uintptr_t ptr = 0;
    uintptr_t hpPtr = 0;
    uintptr_t actionPtr = 0;
    int fsm = 0;
    ULONGLONG stamp = 0;
};

struct PlayerPtrCacheEntry {
    uintptr_t ptr = 0;
    uintptr_t hpPtr = 0;
    ULONGLONG stamp = 0;
};

// 帧快照增量写入缓存：快照表复用，字段值未变化时跳过 lua_setfield，减少每帧 Lua C API 调用
struct MonsterSnapshotWritten {
    uintptr_t ptr = 0;
    int fsm = 0;
    float hp = 0.0f;
    float hpMax = 0.0f;
    bool hpValid = false;
    bool dead = false;
    float x = 0.0f;
    float y = 0.0f;
    float z = 0.0f;
    float frame = 0.0f;
    float frameEnd = 0.0f;
    float progress = 0.0f;
    float distance = 0.0f;
    bool valid = false;
    ULONGLONG stamp = 0;
};

struct PlayerSnapshotWritten {
    uintptr_t ptr = 0;
    uintptr_t hpPtr = 0;
    int fsm = 0;
    int lmt = 0;
    float hp = 0.0f;
    float hpMax = 0.0f;
    float x = 0.0f;
    float y = 0.0f;
    float z = 0.0f;
    bool hpValid = false;
    bool dead = false;
    bool actionValid = false;
    bool valid = false;
};

static constexpr int kMonsterWrittenSlots = 16;
static thread_local MonsterSnapshotWritten g_monsterWritten[kMonsterWrittenSlots];
static thread_local PlayerSnapshotWritten g_playerWritten;

// 固定游戏版本下的指针缓存：fsm 变化或超过 1 秒才重新解析指针。
// 热路径通常只有 1~3 只怪/1 个玩家：用固定大小槽位数组替代 unordered_map，
// 避免每帧哈希查找、节点分配与过期清理。
static constexpr int kMonsterPtrCacheSize = 16;
static constexpr int kPlayerPtrCacheSize = 8;
static thread_local MonsterPtrCacheEntry g_monsterPtrCache[kMonsterPtrCacheSize];
static thread_local PlayerPtrCacheEntry g_playerPtrCache[kPlayerPtrCacheSize];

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
    float distance = 0.0f;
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
    int fsm = 0;
    int lmt = 0;
    bool actionValid = false;
};

// 连续字段合并为一次 SEH 读取（hpMax@0x60 + hp@0x64，xyz@0x160，frame@0x10C + frameEnd@0x114）
struct HpPair { float maxHp; float hp; };
struct Float3 { float x; float y; float z; };
struct ActionFrame { float frame; float reserved; float frameEnd; };

static bool ReadMonsterSnapshot(uintptr_t ptr, MonsterSnapshot& out, ULONGLONG now = 0) {
    if (ptr < 0x10000) return false;

    int fsm = 0;
    if (!Read(ptr + 0x6278, fsm)) return false;

    if (now == 0) now = GetTickCount64();
    auto& cache = g_monsterPtrCache;
    int slot = -1;
    for (int i = 0; i < kMonsterPtrCacheSize; ++i) {
        if (cache[i].ptr == ptr) {
            slot = i;
            break;
        }
    }
    // 命中后移到 0 号槽（move-to-front）：热路径常见 1 只怪，后续每帧首次比较即可命中
    if (slot > 0) {
        const MonsterPtrCacheEntry hit = cache[slot];
        cache[slot] = cache[0];
        cache[0] = hit;
        slot = 0;
    }
    const bool cacheOk = slot >= 0 && cache[slot].fsm == fsm
        && (now - cache[slot].stamp) < 1000;

    uintptr_t hpPtr = cacheOk ? cache[slot].hpPtr : 0;
    uintptr_t actionPtr = cacheOk ? cache[slot].actionPtr : 0;
    float hp = 0.0f, hpMax = 0.0f;
    bool hpValid = false;

    if (hpPtr != 0) {
        HpPair hpv{};
        if (Read(hpPtr + 0x60, hpv) && hpv.maxHp > 0.0f) {
            hp = hpv.hp;
            hpMax = hpv.maxHp;
            hpValid = true;
        } else {
            hpPtr = 0;
        }
    }
    if (hpPtr == 0 && Read(ptr + 0x7670, hpPtr) && hpPtr != 0) {
        HpPair hpv{};
        if (Read(hpPtr + 0x60, hpv) && hpv.maxHp > 0.0f) {
            hp = hpv.hp;
            hpMax = hpv.maxHp;
            hpValid = true;
        }
    }

    float x = 0.0f, y = 0.0f, z = 0.0f;
    Float3 pos{};
    if (Read(ptr + 0x160, pos)) {
        x = pos.x;
        y = pos.y;
        z = pos.z;
    }

    float frame = 0.0f, frameEnd = 0.0f;
    if (actionPtr != 0) {
        ActionFrame af{};
        if (Read(actionPtr + 0x10C, af)) {
            frame = af.frame;
            frameEnd = af.frameEnd;
        }
        if (frameEnd <= 0.001f) actionPtr = 0;
    }
    if (actionPtr == 0 && Read(ptr + 0x468, actionPtr) && actionPtr != 0) {
        ActionFrame af{};
        if (Read(actionPtr + 0x10C, af)) {
            frame = af.frame;
            frameEnd = af.frameEnd;
        }
    }

    if (slot < 0) {
        slot = 0;
        ULONGLONG oldest = cache[0].stamp;
        for (int i = 0; i < kMonsterPtrCacheSize; ++i) {
            if (cache[i].ptr == 0) {
                slot = i;
                break;
            }
            if (cache[i].stamp < oldest) {
                oldest = cache[i].stamp;
                slot = i;
            }
        }
    }
    cache[slot] = MonsterPtrCacheEntry{ ptr, hpPtr, actionPtr, fsm, now };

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

static bool ReadPlayerSnapshot(uintptr_t ptr, PlayerSnapshot& out, ULONGLONG now = 0) {
    if (ptr < 0x10000) return false;

    if (now == 0) now = GetTickCount64();
    auto& cache = g_playerPtrCache;
    int slot = -1;
    for (int i = 0; i < kPlayerPtrCacheSize; ++i) {
        if (cache[i].ptr == ptr) {
            slot = i;
            break;
        }
    }
    if (slot > 0) {
        const PlayerPtrCacheEntry hit = cache[slot];
        cache[slot] = cache[0];
        cache[0] = hit;
        slot = 0;
    }
    uintptr_t hpPtr = (slot >= 0 && (now - cache[slot].stamp) < 5000)
        ? cache[slot].hpPtr : 0;
    float hp = 0.0f, hpMax = 0.0f;
    bool hpValid = false;

    if (hpPtr != 0) {
        HpPair hpv{};
        if (Read(hpPtr + 0x60, hpv) && hpv.maxHp > 0.0f) {
            hp = hpv.hp;
            hpMax = hpv.maxHp;
            hpValid = true;
        } else {
            hpPtr = 0;
        }
    }
    if (hpPtr == 0 && Read(ptr + 0x7630, hpPtr) && hpPtr != 0) {
        HpPair hpv{};
        if (Read(hpPtr + 0x60, hpv) && hpv.maxHp > 0.0f) {
            hp = hpv.hp;
            hpMax = hpv.maxHp;
            hpValid = true;
        }
    }

    if (slot < 0) {
        slot = 0;
        ULONGLONG oldest = cache[0].stamp;
        for (int i = 0; i < kPlayerPtrCacheSize; ++i) {
            if (cache[i].ptr == 0) {
                slot = i;
                break;
            }
            if (cache[i].stamp < oldest) {
                oldest = cache[i].stamp;
                slot = i;
            }
        }
    }
    cache[slot] = PlayerPtrCacheEntry{ ptr, hpPtr, now };

    float x = 0.0f, y = 0.0f, z = 0.0f;
    Float3 pos{};
    if (Read(ptr + 0x160, pos)) {
        x = pos.x;
        y = pos.y;
        z = pos.z;
    }

    // 玩家动作状态：fsm + lmt，供 Lua playerActionChanged 直接复用，避免每帧额外 C 调用
    int fsm = 0;
    const bool actionValid = Read(ptr + 0x6278, fsm);
    int lmt = 0;
    uintptr_t actionPtr = 0;
    if (Read(ptr + 0x468, actionPtr) && actionPtr != 0) {
        int lv = 0;
        if (Read(actionPtr + 0xE9C4, lv)) lmt = lv;
    }

    out.ptr = ptr;
    out.hpPtr = hpPtr;
    out.hp = hp;
    out.hpMax = hpMax;
    out.hpValid = hpValid;
    out.x = x;
    out.y = y;
    out.z = z;
    out.fsm = fsm;
    out.lmt = lmt;
    out.actionValid = actionValid;
    return true;
}

static void SetMonsterSnapshotTable(lua_State* L, int idx, const MonsterSnapshot& s) {
    lua_pushinteger(L, (lua_Integer)s.ptr);
    lua_setfield(L, idx, "ptr");
    lua_pushinteger(L, s.fsm);
    lua_setfield(L, idx, "fsm");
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
    lua_pushinteger(L, s.fsm);
    lua_setfield(L, idx, "fsm");
    lua_pushinteger(L, s.lmt);
    lua_setfield(L, idx, "lmt");
    lua_pushboolean(L, s.actionValid);
    lua_setfield(L, idx, "action_valid");
}

// 复用快照表的增量写入：仅写变化字段；newTable=true 时全量写入并刷新缓存
static void SetMonsterSnapshotTableIncremental(lua_State* L, int idx, const MonsterSnapshot& s, bool newTable, ULONGLONG now) {
    const float progress = s.frameEnd > 0.001f ? Clamp01(s.frame / s.frameEnd) : 0.0f;
    const bool dead = s.hpValid && s.hp <= 0.01f;
    auto& cache = g_monsterWritten;
    int slot = -1;
    if (!newTable) {
        for (int i = 0; i < kMonsterWrittenSlots; ++i) {
            if (cache[i].valid && cache[i].ptr == s.ptr) {
                slot = i;
                break;
            }
        }
    }
    if (slot > 0) {
        const MonsterSnapshotWritten hit = cache[slot];
        cache[slot] = cache[0];
        cache[0] = hit;
        slot = 0;
    }
    if (newTable || slot < 0) {
        lua_pushinteger(L, (lua_Integer)s.ptr);
        lua_setfield(L, idx, "ptr");
        lua_pushinteger(L, s.fsm);
        lua_setfield(L, idx, "fsm");
        lua_pushnumber(L, (lua_Number)s.hp);
        lua_setfield(L, idx, "hp");
        lua_pushnumber(L, (lua_Number)s.hpMax);
        lua_setfield(L, idx, "hp_max");
        lua_pushboolean(L, s.hpValid);
        lua_setfield(L, idx, "hp_valid");
        lua_pushboolean(L, dead);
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
        lua_pushnumber(L, (lua_Number)progress);
        lua_setfield(L, idx, "progress");
        lua_pushnumber(L, (lua_Number)s.distance);
        lua_setfield(L, idx, "distance");
        // 记录本次全量写入值
        if (slot < 0) {
            slot = 0;
            ULONGLONG oldest = ~0ULL;
            for (int i = 0; i < kMonsterWrittenSlots; ++i) {
                if (!cache[i].valid) { slot = i; break; }
                if (cache[i].stamp < oldest) { oldest = cache[i].stamp; slot = i; }
            }
        }
        cache[slot] = MonsterSnapshotWritten{
            s.ptr, s.fsm, s.hp, s.hpMax, s.hpValid, dead,
            s.x, s.y, s.z, s.frame, s.frameEnd, progress, s.distance, true, now
        };
        return;
    }
    auto& c = cache[slot];
    if (s.fsm != c.fsm) { lua_pushinteger(L, s.fsm); lua_setfield(L, idx, "fsm"); c.fsm = s.fsm; }
    if (s.hp != c.hp) { lua_pushnumber(L, (lua_Number)s.hp); lua_setfield(L, idx, "hp"); c.hp = s.hp; }
    if (s.hpMax != c.hpMax) { lua_pushnumber(L, (lua_Number)s.hpMax); lua_setfield(L, idx, "hp_max"); c.hpMax = s.hpMax; }
    if (s.hpValid != c.hpValid) { lua_pushboolean(L, s.hpValid); lua_setfield(L, idx, "hp_valid"); c.hpValid = s.hpValid; }
    if (dead != c.dead) { lua_pushboolean(L, dead); lua_setfield(L, idx, "dead"); c.dead = dead; }
    if (s.x != c.x) { lua_pushnumber(L, (lua_Number)s.x); lua_setfield(L, idx, "x"); c.x = s.x; }
    if (s.y != c.y) { lua_pushnumber(L, (lua_Number)s.y); lua_setfield(L, idx, "y"); c.y = s.y; }
    if (s.z != c.z) { lua_pushnumber(L, (lua_Number)s.z); lua_setfield(L, idx, "z"); c.z = s.z; }
    if (s.frame != c.frame) { lua_pushnumber(L, (lua_Number)s.frame); lua_setfield(L, idx, "frame"); c.frame = s.frame; }
    if (s.frameEnd != c.frameEnd) { lua_pushnumber(L, (lua_Number)s.frameEnd); lua_setfield(L, idx, "frame_end"); c.frameEnd = s.frameEnd; }
    if (progress != c.progress) { lua_pushnumber(L, (lua_Number)progress); lua_setfield(L, idx, "progress"); c.progress = progress; }
    if (s.distance != c.distance) { lua_pushnumber(L, (lua_Number)s.distance); lua_setfield(L, idx, "distance"); c.distance = s.distance; }
    c.stamp = now;
}

static void SetPlayerSnapshotTableIncremental(lua_State* L, int idx, const PlayerSnapshot& s) {
    auto& c = g_playerWritten;
    const bool force = !c.valid || c.ptr != s.ptr;
    const bool dead = s.hpValid && s.hp <= 0.01f;
    if (force) {
        lua_pushinteger(L, (lua_Integer)s.ptr);
        lua_setfield(L, idx, "ptr");
        c.ptr = s.ptr;
    }
    if (force || s.hp != c.hp) { lua_pushnumber(L, (lua_Number)s.hp); lua_setfield(L, idx, "hp"); c.hp = s.hp; }
    if (force || s.hpMax != c.hpMax) { lua_pushnumber(L, (lua_Number)s.hpMax); lua_setfield(L, idx, "hp_max"); c.hpMax = s.hpMax; }
    if (force || s.hpValid != c.hpValid) { lua_pushboolean(L, s.hpValid); lua_setfield(L, idx, "hp_valid"); c.hpValid = s.hpValid; }
    if (force || dead != c.dead) { lua_pushboolean(L, dead); lua_setfield(L, idx, "dead"); c.dead = dead; }
    if (force || s.x != c.x) { lua_pushnumber(L, (lua_Number)s.x); lua_setfield(L, idx, "x"); c.x = s.x; }
    if (force || s.y != c.y) { lua_pushnumber(L, (lua_Number)s.y); lua_setfield(L, idx, "y"); c.y = s.y; }
    if (force || s.z != c.z) { lua_pushnumber(L, (lua_Number)s.z); lua_setfield(L, idx, "z"); c.z = s.z; }
    if (force || s.hpPtr != c.hpPtr) { lua_pushinteger(L, (lua_Integer)s.hpPtr); lua_setfield(L, idx, "hp_ptr"); c.hpPtr = s.hpPtr; }
    if (force || s.fsm != c.fsm) { lua_pushinteger(L, s.fsm); lua_setfield(L, idx, "fsm"); c.fsm = s.fsm; }
    if (force || s.lmt != c.lmt) { lua_pushinteger(L, s.lmt); lua_setfield(L, idx, "lmt"); c.lmt = s.lmt; }
    if (force || s.actionValid != c.actionValid) { lua_pushboolean(L, s.actionValid); lua_setfield(L, idx, "action_valid"); c.actionValid = s.actionValid; }
    c.valid = true;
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

// 以 lightuserdata 为键取 registry 表（避免每帧字符串哈希查找）
static int PushRegistryPointerTable(lua_State* L, void* key) {
    lua_pushlightuserdata(L, key);
    lua_rawget(L, LUA_REGISTRYINDEX);
    if (!lua_istable(L, -1)) {
        lua_pop(L, 1);
        lua_newtable(L);
        lua_pushlightuserdata(L, key);
        lua_pushvalue(L, -2);
        lua_rawset(L, LUA_REGISTRYINDEX);
    }
    return lua_gettop(L);
}

// 取/建数组子表（整数下标 rawgeti/rawseti，避免字符串查找）
static int GetArrayTable(lua_State* L, int parentIdx, int index) {
    lua_rawgeti(L, parentIdx, index);
    if (!lua_istable(L, -1)) {
        lua_pop(L, 1);
        lua_newtable(L);
        lua_pushvalue(L, -1);
        lua_rawseti(L, parentIdx, index);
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
    // 缓存子表通过 lightuserdata 键 + 整数下标访问（避免每帧多次字符串查表）
    static char kFrameSnapCacheKey;
    const int cacheIdx = LuaFast::PushRegistryPointerTable(pL, &kFrameSnapCacheKey);
    const int dataIdx = LuaFast::GetArrayTable(pL, cacheIdx, 1);
    const int monstersIdx = LuaFast::GetArrayTable(pL, dataIdx, 2);
    const int playerIdx = LuaFast::GetArrayTable(pL, dataIdx, 3);
    const int monTablesIdx = LuaFast::GetArrayTable(pL, dataIdx, 4);

    uintptr_t playerPtr = 0;
    if (MH::Player::PlayerBasePlot != nullptr) {
        uintptr_t base = (uintptr_t)(*(undefined**)MH::Player::PlayerBasePlot);
        if (base != 0) {
            LuaFast::Read(base + 0x50, playerPtr);
        }
    }
    const ULONGLONG now = GetTickCount64();
    LuaFast::PlayerSnapshot playerSnap;
    bool hasPlayerPos = false;
    float playerX = 0.0f, playerZ = 0.0f;
    if (playerPtr != 0 && LuaFast::ReadPlayerSnapshot(playerPtr, playerSnap, now)) {
        LuaFast::SetPlayerSnapshotTableIncremental(pL, playerIdx, playerSnap);
        lua_pushvalue(pL, playerIdx);
        hasPlayerPos = true;
        playerX = playerSnap.x;
        playerZ = playerSnap.z;
    } else {
        lua_pushnil(pL);
    }
    lua_setfield(pL, dataIdx, "player");
    lua_pushvalue(pL, monstersIdx);
    lua_setfield(pL, dataIdx, "monsters");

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
            if (!LuaFast::ReadMonsterSnapshot(ptr, monSnap, now)) continue;
            // C++ 侧直接按同帧玩家坐标计算 2D 距离（Lua 侧不再每帧每怪 math.sqrt）
            if (hasPlayerPos) {
                const float dx = monSnap.x - playerX;
                const float dz = monSnap.z - playerZ;
                monSnap.distance = std::sqrt(dx * dx + dz * dz);
            } else {
                monSnap.distance = 0.0f;
            }

            lua_pushinteger(pL, (lua_Integer)ptr);
            lua_rawget(pL, monTablesIdx);
            bool newTable = false;
            if (!lua_istable(pL, -1)) {
                lua_pop(pL, 1);
                lua_newtable(pL);
                newTable = true;
                lua_pushinteger(pL, (lua_Integer)ptr);
                lua_pushvalue(pL, -2);
                lua_rawset(pL, monTablesIdx);
            }
            LuaFast::SetMonsterSnapshotTableIncremental(pL, lua_gettop(pL), monSnap, newTable, now);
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

// 高精度性能计时（秒）：供 Lua 侧可选性能统计（每帧耗时/分段耗时）
// 批量读取队伍槽位（一次 C++ 调用，替代 Lua 每槽多次 read/readPtr）：
// 返回数组 { {slot, ptr, hp_ptr, hp, hp_max, hp_valid, fsm, lmt, x, z}, ... }；
// 仅返回 ptr 有效的槽位；hp_valid=false 表示读取失败或数值非法。
static int System_Fast_ReadParty(lua_State* pL) {
    constexpr uintptr_t PARTY_SLOT_OFFSET = 0x50;
    constexpr uintptr_t PARTY_STRIDE = 0x740;
    constexpr int PARTY_SLOTS = 0x18;
    constexpr uintptr_t PARTY_PLAYER_OFFSET = 0x8;
    constexpr uintptr_t PARTY_HP_OFFSET = 0x7630;

    // 队伍快照表复用 + 字段增量写入：Lua 侧只在当帧读取这些字段，
    // 复用外层数组和槽位表、未变化字段跳过 setfield，避免每 3 帧创建多张表增加 GC 压力。
    struct PartySlotWritten {
        uintptr_t ptr = 0;
        uintptr_t hpPtr = 0;
        float hp = 0.0f;
        float hpMax = 0.0f;
        bool hpValid = false;
        int fsm = 0;
        int lmt = 0;
        float x = 0.0f;
        float z = 0.0f;
        int slot = -1;
        bool valid = false;
    };
    static thread_local PartySlotWritten written[PARTY_SLOTS];
    static char kPartyCacheKey;
    const int cacheIdx = LuaFast::PushRegistryPointerTable(pL, &kPartyCacheKey);
    const int partyIdx = LuaFast::GetArrayTable(pL, cacheIdx, 1);

    // 队伍基址指针位于 0x14500ECA0（与 adapter.lua 的 PARTY_BASE 一致，读取该地址处的 8 字节指针）；
    // 不能用 MH::Player::PlayerBasePlot（那是玩家基址符号，会导致 24 槽读到错误内存并反复 SEH 异常卡顿）。
    // 槽位指针缓存：每 10 次调用刷新一次（partyLoss 每 3 帧 → 约 0.5 秒），平时只读活跃槽位数据，不再每次扫 24 槽指针。
    static uintptr_t cachedSlotPtrs[PARTY_SLOTS] = {};
    static uintptr_t cachedBase = 0;
    static unsigned int callTick = 0;
    ++callTick;
    uintptr_t base = 0;
    LuaFast::Read((uintptr_t)0x14500ECA0, base);
    if (base < 0x10000) {
        lua_pushnil(pL);
        return 1;
    }
    if (base != cachedBase || (callTick % 10) == 1) {
        cachedBase = base;
        for (int i = 0; i < PARTY_SLOTS; ++i) {
            uintptr_t ptr = 0;
            if (!LuaFast::Read(base + PARTY_SLOT_OFFSET + (uintptr_t)i * PARTY_STRIDE + PARTY_PLAYER_OFFSET, ptr)
                || ptr < 0x10000) {
                ptr = 0;
            }
            cachedSlotPtrs[i] = ptr;
        }
    }
    int outIndex = 1;
    for (int i = 0; i < PARTY_SLOTS; ++i) {
        const uintptr_t ptr = cachedSlotPtrs[i];
        if (ptr < 0x10000) {
            continue;
        }
        uintptr_t hpPtr = 0;
        LuaFast::Read(ptr + PARTY_HP_OFFSET, hpPtr);
        LuaFast::HpPair hpPair{0.0f, 0.0f};
        bool hpValid = false;
        if (hpPtr >= 0x10000 && LuaFast::Read(hpPtr + 0x60, hpPair)) {
            hpValid = hpPair.maxHp > 1.0f && hpPair.maxHp < 10000.0f
                && hpPair.hp >= 0.0f && hpPair.hp <= hpPair.maxHp * 1.2f;
        }
        int fsm = 0;
        LuaFast::Read(ptr + 0x6278, fsm);
        uintptr_t lmtPtr = 0;
        LuaFast::Read(ptr + 0x468, lmtPtr);
        int lmt = 0;
        if (lmtPtr >= 0x10000) LuaFast::Read(lmtPtr + 0xE9C4, lmt);
        LuaFast::Float3 pos{0.0f, 0.0f, 0.0f};
        LuaFast::Read(ptr + 0x160, pos);

        auto& c = written[outIndex - 1];
        const bool force = !c.valid || c.ptr != ptr || c.slot != i;
        lua_rawgeti(pL, partyIdx, outIndex);
        if (!lua_istable(pL, -1)) {
            lua_pop(pL, 1);
            lua_newtable(pL);
            lua_pushvalue(pL, -1);
            lua_rawseti(pL, partyIdx, outIndex);
        }
        const int itemIdx = lua_gettop(pL);
        if (force || c.slot != i) { lua_pushinteger(pL, i); lua_setfield(pL, itemIdx, "slot"); c.slot = i; }
        if (force || c.ptr != ptr) { lua_pushinteger(pL, (lua_Integer)ptr); lua_setfield(pL, itemIdx, "ptr"); c.ptr = ptr; }
        if (force || c.hpPtr != hpPtr) { lua_pushinteger(pL, (lua_Integer)hpPtr); lua_setfield(pL, itemIdx, "hp_ptr"); c.hpPtr = hpPtr; }
        if (force || c.hp != hpPair.hp) { lua_pushnumber(pL, (lua_Number)hpPair.hp); lua_setfield(pL, itemIdx, "hp"); c.hp = hpPair.hp; }
        if (force || c.hpMax != hpPair.maxHp) { lua_pushnumber(pL, (lua_Number)hpPair.maxHp); lua_setfield(pL, itemIdx, "hp_max"); c.hpMax = hpPair.maxHp; }
        if (force || c.hpValid != hpValid) { lua_pushboolean(pL, hpValid ? 1 : 0); lua_setfield(pL, itemIdx, "hp_valid"); c.hpValid = hpValid; }
        if (force || c.fsm != fsm) { lua_pushinteger(pL, fsm); lua_setfield(pL, itemIdx, "fsm"); c.fsm = fsm; }
        if (force || c.lmt != lmt) { lua_pushinteger(pL, lmt); lua_setfield(pL, itemIdx, "lmt"); c.lmt = lmt; }
        if (force || c.x != pos.x) { lua_pushnumber(pL, (lua_Number)pos.x); lua_setfield(pL, itemIdx, "x"); c.x = pos.x; }
        if (force || c.z != pos.z) { lua_pushnumber(pL, (lua_Number)pos.z); lua_setfield(pL, itemIdx, "z"); c.z = pos.z; }
        c.valid = true;
        lua_pop(pL, 1);
        ++outIndex;
    }
    // 清理尾部上次多出的槽位表与写入缓存，保证 #party 与槽位数量一致
    const int oldCount = (int)lua_rawlen(pL, partyIdx);
    for (int i = outIndex; i <= oldCount; ++i) {
        lua_pushnil(pL);
        lua_rawseti(pL, partyIdx, i);
    }
    for (int i = outIndex; i <= PARTY_SLOTS; ++i) {
        written[i - 1].valid = false;
    }
    lua_pushvalue(pL, partyIdx);
    return 1;
}

static int System_Fast_PerfNow(lua_State* pL) {
    static LARGE_INTEGER freq = {};
    if (freq.QuadPart == 0) QueryPerformanceFrequency(&freq);
    LARGE_INTEGER now;
    QueryPerformanceCounter(&now);
    lua_pushnumber(pL, (lua_Number)now.QuadPart / (lua_Number)freq.QuadPart);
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
    lua_register(L, "ReadParty", System_Fast_ReadParty);
    lua_register(L, "PerfNow", System_Fast_PerfNow);
}
