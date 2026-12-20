-- ai/register_learner.lua
-- =============================================================================
-- 阶段 B.3：寄存器事件窗口 -> 学习事件 journal（只记录，不改 THK、不写权重）
--
-- 输入来自 register_probe.lua 读到的 (table_code, option, counter)：
--   * counter 变化 = 上一个寄存器事件窗口结束、新窗口开始；
--   * 窗口内用 HP 比例的开始/结束差值累计玩家损失与怪物损失（负增量，治疗不抵消）；
--   * 每结算一个窗口追加一行 JSONL 到 journal，供 tools/thk_learn.py 离线重算权重；
--   * counter 跳变 > 1（漏读）或 HP 读不到时丢弃该窗口，避免错误归因。
--
-- 本模块不依赖游戏 API；文件写入函数可由 opts.appendLine 注入，方便离线测试。
-- =============================================================================

local Learner = {}
Learner.__index = Learner

local function clamp01(x)
    if type(x) ~= "number" or x ~= x then return 0 end
    if x < 0 then return 0 end
    if x > 1 then return 1 end
    return x
end

local function jsonEscape(s)
    s = tostring(s)
    s = s:gsub("\\", "\\\\")
    s = s:gsub('"', '\\"')
    s = s:gsub("\n", "\\n")
    s = s:gsub("\r", "\\r")
    s = s:gsub("\t", "\\t")
    return s
end

local function defaultAppendLine(path, line)
    if _G.MHW_AILearn_DiskEnabled ~= true then return true end
    local parent = path:match("^(.*)[/\\][^/\\]+$")
    if parent and type(MHW_AILearn_EnsureDir) == "function" then
        MHW_AILearn_EnsureDir(parent)
    end
    local f, err = io.open(path, "ab")
    if not f then return false, err end
    local ok, werr = f:write(line, "\n")
    local cok, cerr = f:close()
    if not ok then return false, werr end
    if cok == nil and cerr then return false, cerr end
    return true
end

function Learner.new(core, config, log, opts)
    local self = setmetatable({}, Learner)
    self.core = core
    self.log = log
    opts = opts or {}
    self.appendLine = opts.appendLine or defaultAppendLine
    self.windows = {}       -- ptr -> 当前窗口
    self.stats = { events = 0, settled = 0, dropped = 0, timeout = 0, errors = 0 }
    self:setConfig(config)
    return self
end

function Learner:setConfig(config)
    self.config = config or self.config or {}
    self.enabled = self.config.register_learning_enabled == true
    self.path = self.config.register_events_path or "MHW-AILearn/data/register_events.jsonl"
    self.timeout = tonumber(self.config.register_window_timeout) or 12.0
    if self.timeout <= 0 then self.timeout = 12.0 end
end

function Learner:reset()
    self.windows = {}
end

function Learner:summary()
    local s = self.stats
    return string.format(
        "寄存器学习: 事件=%d 结算=%d 超时=%d 丢弃=%d 写盘失败=%d",
        s.events, s.settled, s.timeout, s.dropped, s.errors)
end

function Learner:settle(window, endPlayer, endMonster, now, reason)
    local p0, m0 = window.start_player, window.start_monster
    if type(p0) ~= "number" or type(m0) ~= "number"
        or type(endPlayer) ~= "number" or type(endMonster) ~= "number" then
        self.stats.dropped = self.stats.dropped + 1
        return false
    end
    local playerLoss = clamp01(p0 - endPlayer)
    local monsterLoss = clamp01(m0 - endMonster)
    local line = string.format(
        '{"mon_id":"%s","table_id":"%s","table_code":%d,"option":%d,'
        .. '"player_loss":%.6f,"monster_loss":%.6f,"time":%.6f,"reason":"%s"}',
        jsonEscape(window.mon_id or ""), jsonEscape(window.table_id or ""),
        window.table_code or 0, window.option or 0,
        playerLoss, monsterLoss, now or 0, jsonEscape(reason or "next_event"))
    local ok = self.appendLine(self.path, line)
    if not ok then
        self.stats.errors = self.stats.errors + 1
        if self.log then
            self.log:error("reglearn_io", "[寄存器学习] 保存学习事件失败: %s", tostring(self.path))
        end
        return false
    end
    self.stats.settled = self.stats.settled + 1
    if reason == "timeout" then self.stats.timeout = self.stats.timeout + 1 end
    if self.log then
        self.log:debug("reglearn_" .. tostring(window.table_id) .. "_" .. tostring(window.option),
            "[寄存器学习] %s %s 选项=%d 玩家掉血=%.3f 怪物掉血=%.3f（%s）",
            tostring(window.mon_id), tostring(window.table_id), window.option or 0,
            playerLoss, monsterLoss, require("ai.log_text").reasonName(reason))
    end
    return true
end

-- 由 Probe 每帧调用：event 为最新读取结果，pRatio/mRatio 为当前 HP 比例（nil=读不到）
function Learner:observe(mon, event, now, pRatio, mRatio)
    if not self.enabled then return end
    if not mon or type(mon.ptr) ~= "number" or type(event) ~= "table" then return end
    self.stats.events = self.stats.events + 1

    local ptr = mon.ptr
    local w = self.windows[ptr]
    if not w then
        self.windows[ptr] = {
            mon_id = mon.mon_id,
            table_code = event.table_code,
            table_id = event.table_id,
            option = event.option,
            counter = event.counter,
            start_time = now,
            start_player = pRatio,
            start_monster = mRatio,
            closed = false,
        }
        return
    end

    local changed = event.counter ~= w.counter
        or event.table_code ~= w.table_code
        or event.option ~= w.option

    if changed then
        if not w.closed then
            local gap = event.counter - w.counter
            if gap == 1 then
                self:settle(w, pRatio, mRatio, now, "next_event")
            else
                -- counter 跳变（漏读/重置）：丢弃窗口，不做错误归因
                self.stats.dropped = self.stats.dropped + 1
            end
        end
        w.mon_id = mon.mon_id
        w.table_code = event.table_code
        w.table_id = event.table_id
        w.option = event.option
        w.counter = event.counter
        w.start_time = now
        w.start_player = pRatio
        w.start_monster = mRatio
        w.closed = false
        return
    end

    if not w.closed and (now - w.start_time) >= self.timeout then
        self:settle(w, pRatio, mRatio, now, "timeout")
        w.closed = true
    end
end

-- 怪物离开视野后清理窗口（不结算）
function Learner:prune(seen)
    if type(seen) ~= "table" then return end
    for ptr in pairs(self.windows) do
        if not seen[ptr] then self.windows[ptr] = nil end
    end
end

return Learner
