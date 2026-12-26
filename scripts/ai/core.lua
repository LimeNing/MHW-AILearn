-- ai/core.lua
-- =============================================================================
-- v6 核心工具层：数学、时钟、日志、确定性序列化、文件读写
-- 本文件不依赖游戏 API，可在纯 Lua 环境下单独测试。
-- =============================================================================

local Core = {}
Core.VERSION = "6.6.4"
local LogEn = require("ai.log_en")
local MonsterNames = require("ai.monster_names")
-- MHW-AILearn：默认只在内存中保存，禁止自动写盘；只有显式开启时才允许写文件。
Core.diskEnabled = false

-- =============================================================================
-- 1. 基础数学 / 表工具
-- =============================================================================

function Core.clamp(v, lo, hi)
    if type(v) ~= "number" or v ~= v then return lo end
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

function Core.round(v, n)
    if type(v) ~= "number" or v ~= v then return 0 end
    local m = 10 ^ (n or 0)
    if v >= 0 then
        return math.floor(v * m + 0.5) / m
    end
    return math.ceil(v * m - 0.5) / m
end

function Core.sign(v)
    if v > 0 then return 1 elseif v < 0 then return -1 end
    return 0
end

-- 水平面距离（忽略 y），用于索敌/代理判定
function Core.dist2(a, b)
    if not a or not b then return math.huge end
    local dx = (a.x or 0) - (b.x or 0)
    local dz = (a.z or 0) - (b.z or 0)
    return math.sqrt(dx * dx + dz * dz)
end

function Core.dist3(a, b)
    if not a or not b then return math.huge end
    local dx = (a.x or 0) - (b.x or 0)
    local dy = (a.y or 0) - (b.y or 0)
    local dz = (a.z or 0) - (b.z or 0)
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

function Core.tableCount(t)
    local n = 0
    if type(t) ~= "table" then return 0 end
    for _ in pairs(t) do n = n + 1 end
    return n
end

function Core.isEmpty(t)
    return type(t) ~= "table" or next(t) == nil
end

function Core.copy(t)
    local out = {}
    if type(t) == "table" then
        for k, v in pairs(t) do out[k] = v end
    end
    return out
end

function Core.isArray(t)
    if type(t) ~= "table" then return false end
    local count = 0
    for k in pairs(t) do
        if type(k) ~= "number" or k < 1 or k % 1 ~= 0 then return false end
        count = count + 1
    end
    return count == #t and count > 0
end

function Core.sortedKeys(t)
    local keys = {}
    for k in pairs(t) do keys[#keys + 1] = k end
    table.sort(keys, function(a, b)
        local ta, tb = type(a), type(b)
        if ta ~= tb then return ta == "number" end
        if ta == "number" then return a < b end
        return tostring(a) < tostring(b)
    end)
    return keys
end

-- 安全的 string.format：格式化串写错也不会把游戏脚本炸掉
function Core.format(fmt, ...)
    if select("#", ...) == 0 then return tostring(fmt) end
    local ok, s = pcall(string.format, fmt, ...)
    if ok then return s end
    return tostring(fmt)
end

function Core.safeCall(fn, ...)
    local ok, a, b = pcall(fn, ...)
    if ok then return true, a, b end
    return false, a
end

-- =============================================================================
-- 2. 单调时钟
-- =============================================================================
-- 说明：v5 用 os.clock()（CPU 时间）做连招超时，帧间隔大时几乎不前进，
-- 导致 ComboTimeout 形同虚设。这里改为「墙上时钟秒 + 帧内插值」：
--   * 每秒用 os.time() 校准一次基准
--   * 两次校准之间用帧号 * frame_dt 插值，得到亚秒精度且单调递增
-- =============================================================================

local Clock = {}
Clock.__index = Clock

function Core.newClock(config)
    local self = setmetatable({}, Clock)
    self.frame_dt = (config and config.frame_dt) or (1 / 60)
    self.frame = 0
    self.base = os.time()
    self.last_wall = self.base
    self.frame_at_base = 0
    self.last_return = self.base
    self._now = self.base
    return self
end

function Clock:reset()
    self.base = os.time()
    self.last_wall = self.base
    self.frame_at_base = self.frame
    self.last_return = self.base
    self._wall_frame = nil
    self._now = self.base
end

-- 每帧只计算一次时间戳：tick 内联刷新缓存并返回，帧内所有 now() 直接读缓存
function Clock:tick()
    local frame = self.frame + 1
    self.frame = frame
    local wallFrame = self._wall_frame
    -- os.time() 每秒才变化：每 30 帧最多校准一次，避免每帧/每次日志都做 C 调用
    if wallFrame == nil or (frame - wallFrame) >= 30 then
        self._wall_frame = frame
        local wall = os.time()
        if wall > self.last_wall then
            self.last_wall = wall
            self.base = wall
            self.frame_at_base = frame
        end
    end
    local t = self.base + (frame - self.frame_at_base) * self.frame_dt
    if t < self.last_return then t = self.last_return end
    self.last_return = t
    self._now = t
    return t
end

function Clock:now()
    return self._now
end

function Clock:frameCount()
    return self.frame
end

-- =============================================================================
-- 3. 日志（分级 + 同 key 限流）
-- =============================================================================

-- 双语日志：同时写入中英文，面板由 F7 即时切换语言且历史日志也会跟随切换。
function Core.logBilingual(level, zh, en)
    if type(MHW_AILearn_LogBilingual) == "function" then
        MHW_AILearn_LogBilingual(level, tostring(zh or ""), tostring(en or zh or ""))
    else
        print(tostring(zh or ""))
    end
end

-- 日志格式化热路径：复用参数缓冲/映射表，避免每条日志分配 2~3 张表与 pcall 开销
local scratchArgs = {}
local scratchMapped = {}
local function formatLocalized(fmt, count, args, english)
    if count == 0 then return tostring(fmt) end
    local mapped = scratchMapped
    local hasText = false
    for i = 1, count do
        local v = args[i]
        if type(v) == "table" and v.__logtext == true then
            hasText = true
            break
        end
    end
    if hasText then
        for i = 1, count do
            local v = args[i]
            if type(v) == "table" and v.__logtext == true then
                v = english and v.en or v.zh
            end
            mapped[i] = v
        end
        return string.format(fmt, table.unpack(mapped, 1, count))
    end
    return string.format(fmt, table.unpack(args, 1, count))
end

local Log = {}
Log.__index = Log

function Core.newLog(config)
    local self = setmetatable({}, Log)
    self.level = 2
    self.rate = 0.5
    self.last = {}
    self.clock = nil
    self.prefix = "[MHW-AILearn] "
    self.print_enabled = true
    self:configure(config)
    return self
end

function Log:configure(config)
    if not config then return end
    self.level = config.log_level or 2
    self.rate = config.log_rate_limit or 0.5
    self.print_enabled = config.print_enabled ~= false
end

function Log:setClock(clock)
    self.clock = clock
end

function Log:allowed(key)
    if not self.clock or self.rate <= 0 then return true end
    local now = self.clock:now()
    local t = self.last[key]
    if t and (now - t) < self.rate then return false end
    self.last[key] = now
    return true
end

function Log:emit(level, key, fmt, ...)
    if self.print_enabled == false then return end
    if level > self.level then return end
    if level ~= 1 and not self:allowed(key) then return end
    local count = select("#", ...)
    local args = scratchArgs
    for i = 1, count do args[i] = select(i, ...) end
    local bodyZh = MonsterNames.localize(formatLocalized(fmt, count, args, false), false)
    local enFmt = LogEn[fmt]
    local bodyEn
    if enFmt then
        bodyEn = MonsterNames.localize(formatLocalized(enFmt, count, args, true), true)
    else
        -- 没有英文模板时：格式文本保持原样，但 LogText 参数与怪物名仍按英文输出
        bodyEn = MonsterNames.localize(formatLocalized(fmt, count, args, true), true)
    end
    local tagZh, tagEn = "", ""
    if level == 1 then
        tagZh, tagEn = "[错误] ", "[Error] "
    elseif level == 3 then
        tagZh, tagEn = "[调试] ", "[Debug] "
    end
    Core.logBilingual(level, self.prefix .. tagZh .. bodyZh, self.prefix .. tagEn .. bodyEn)
end

function Log:info(key, fmt, ...) self:emit(2, key, fmt, ...) end
function Log:debug(key, fmt, ...) self:emit(3, key, fmt, ...) end
function Log:error(key, fmt, ...) self:emit(1, key, fmt, ...) end

function Log:event(key, fmt, ...)
    if self.level >= 2 then self:emit(2, key, fmt, ...) end
end

-- 性能统计专用：不受 print_enabled / log_level / 限流影响，始终写入日志
function Log:perf(fmt, ...)
    local count = select("#", ...)
    local args = scratchArgs
    for i = 1, count do args[i] = select(i, ...) end
    local bodyZh = MonsterNames.localize(formatLocalized(fmt, count, args, false), false)
    local enFmt = LogEn[fmt]
    local bodyEn = MonsterNames.localize(formatLocalized(enFmt or fmt, count, args, true), true)
    Core.logBilingual(2, self.prefix .. bodyZh, self.prefix .. bodyEn)
    -- [性能] 同时落盘到文件日志，便于离线读取
    if type(MHW_AILearn_DiagLog) == "function" then
        pcall(MHW_AILearn_DiagLog, bodyZh)
    end
end

-- =============================================================================
-- 4. 确定性 Lua 序列化
-- =============================================================================

local function keyLiteral(k)
    if type(k) == "number" then
        if k % 1 == 0 then return string.format("%d", k) end
        return string.format("%.14g", k)
    end
    return string.format("%q", tostring(k))
end

function Core.encode(value, level, seen)
    level = level or 0
    seen = seen or {}
    local t = type(value)

    if t == "nil" then return "nil" end
    if t == "boolean" then return value and "true" or "false" end
    if t == "number" then
        if value ~= value then return "0" end
        if value == math.huge then return "1e999" end
        if value == -math.huge then return "-1e999" end
        return string.format("%.14g", value)
    end
    if t == "string" then return string.format("%q", value) end
    if t ~= "table" then return "nil" end

    if seen[value] then return '"[cycle]"' end
    local keys = Core.sortedKeys(value)
    if #keys == 0 then return "{}" end

    seen[value] = true
    local pad = string.rep("    ", level + 1)
    local close = string.rep("    ", level)
    local parts = {}

    if Core.isArray(value) then
        for i = 1, #value do
            parts[#parts + 1] = pad .. Core.encode(value[i], level + 1, seen)
        end
    else
        for _, k in ipairs(keys) do
            parts[#parts + 1] = pad .. "[" .. keyLiteral(k) .. "] = "
                .. Core.encode(value[k], level + 1, seen)
        end
    end

    seen[value] = nil
    return "{\n" .. table.concat(parts, ",\n") .. "\n" .. close .. "}"
end

-- =============================================================================
-- 5. 文件读写
-- =============================================================================

function Core.loadFile(path)
    local f = io.open(path, "rb")
    if f then
        local s = f:read("*a")
        f:close()
        if s and s ~= "" then return s end
    end
    if type(MHW_AILearn_ReadEmbeddedFile) == "function" then
        local embedded = MHW_AILearn_ReadEmbeddedFile(path)
        if embedded then return embedded end
    end
    return nil
end

local function ensureParentDir(path)
    if type(path) ~= "string" then return end
    local dir = path:match("^(.*)[/\\][^/\\]+$")
    if dir and dir ~= "" and type(MHW_AILearn_EnsureDir) == "function" then
        MHW_AILearn_EnsureDir(dir)
    end
end

-- 磁盘持久化开启时写文件；关闭时保持内存空操作。
function Core.writeFile(path, content)
    if not Core.diskEnabled then return true end
    ensureParentDir(path)
    local f, err = io.open(path, "wb")
    if not f then return false, err end
    local ok, werr = f:write(content)
    local cok, cerr = f:close()
    if not ok then return false, werr end
    if cok == nil and cerr then return false, cerr end
    return true
end

function Core.writeFileAtomic(path, content)
    if not Core.diskEnabled then return true end
    ensureParentDir(path)
    local tmp = path .. ".tmp"
    local ok, err = Core.writeFile(tmp, content)
    if not ok then return false, err end
    os.remove(path)
    local rok, rerr = os.rename(tmp, path)
    if not rok then
        os.remove(tmp)
        local ok2, err2 = Core.writeFile(path, content)
        if not ok2 then return false, err2 end
        return true
    end
    return true
end

function Core.loadLuaFile(path)
    local src = Core.loadFile(path)
    if not src then return nil end
    local loader = loadstring or load
    if not loader then return nil, "no loadstring" end
    local chunk, err = loader(src, "@" .. path)
    if not chunk then return nil, err end
    local ok, data = pcall(chunk)
    if not ok then return nil, data end
    if type(data) ~= "table" then return nil, "not a table" end
    return data
end

return Core
