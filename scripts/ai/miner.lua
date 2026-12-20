-- ai/miner.lua
-- =============================================================================
-- 连招挖掘器：把「怪物动作流 + 玩家掉血」实时切分成候选连招
--
-- 数据流：
--   采样(约 4Hz) -> 当前动作段累加伤害 -> 动作切换时封段
--   -> 段链达到上限/非法动作/主动 flush 时结算成一条连招
--
-- 与 v5 的差异：
--   * 伤害按「段」归集，命中按「招式」计数（不再按采样点计数）
--   * 非法/演出动作（ForbiddenFSM）作为天然断点，不进入序列
--   * 段链有硬上限，避免长战斗把 20+ 招粘成一条
--   * 起手废招剔除逻辑保留，但阈值来自配置
-- =============================================================================

local Scoring = require("ai.scoring")
local LogText = require("ai.log_text")

local Miner = {}
Miner.__index = Miner

function Miner.new(core, config, log)
    local self = setmetatable({}, Miner)
    self.core = core
    self.config = config
    self.log = log
    self.sessions = {}   -- [ptr] = session
    self.sink = nil      -- function(combo)
    self.emitted = 0
    self.discarded = 0
    return self
end

function Miner:setConfig(config)
    self.config = config
end

function Miner:setSink(fn)
    self.sink = fn
end

function Miner:reset()
    self.sessions = {}
    self.emitted = 0
    self.discarded = 0
end

function Miner:forget(ptr)
    self.sessions[ptr] = nil
end

function Miner:sessionCount()
    return self.core.tableCount(self.sessions)
end

local function newSegment(sample, now)
    return {
        fsm = sample.fsm,
        start = now,
        end_time = now,
        duration = 0,
        p = 0,
        m = 0,
        hit = false,
        max_hit = 0,
        dead = false,
        distance = sample.distance or 0,
    }
end

function Miner:newSession(ptr, mon_id, fsm, now)
    local s = {
        ptr = ptr,
        mon_id = mon_id,
        chain = {},
        seg = nil,
        last_fsm = fsm,
        last_change = now,
        created = now,
    }
    -- 如果首次看到的就是禁用/演出动作，不建段，等它切走
    if not self:isForbidden(fsm) then
        s.seg = newSegment({ fsm = fsm, distance = 0 }, now)
    end
    return s
end

function Miner:isForbidden(fsm)
    local f = self.config.ForbiddenFSM
    return f and f[fsm] == true
end

function Miner:closeSegment(s, now)
    local seg = s.seg
    if not seg then return end
    seg.end_time = now
    seg.duration = now - seg.start
    if seg.duration < 0 then seg.duration = 0 end
    s.chain[#s.chain + 1] = seg
    s.seg = nil
end

-- 把段链折算成一条连招；不满足条件返回 nil
function Miner:buildCombo(segments, mon_id, now)
    local cfg = self.config
    local total = #segments
    if total == 0 then return nil end

    local start_idx = 1
    if cfg.min_leading_trim then
        local threshold = cfg.min_combo_damage or 0.01
        while start_idx <= total and (segments[start_idx].p or 0) < threshold do
            start_idx = start_idx + 1
        end
    end
    if start_idx > total then return nil end

    local max_len = cfg.max_combo_len or 20
    local seq = {}
    local total_p, total_m, hits, max_hit = 0, 0, 0, 0
    local dead = false
    local first_start = segments[start_idx].start
    local last_end = segments[total].end_time or segments[total].start

    for i = start_idx, total do
        local seg = segments[i]
        if #seq >= max_len then break end
        seq[#seq + 1] = seg.fsm
        total_p = total_p + (seg.p or 0)
        total_m = total_m + (seg.m or 0)
        if seg.hit then hits = hits + 1 end
        if (seg.max_hit or 0) > max_hit then max_hit = seg.max_hit end
        if seg.dead then dead = true end
    end

    if #seq < (cfg.min_combo_len or 4) then return nil end
    if total_p < (cfg.min_combo_damage or 0.01) then return nil end

    local duration = last_end - first_start
    if duration < 0.5 then duration = 0.5 end

    local combo = {
        mon_id = mon_id,
        sequence = seq,
        len = #seq,
        total_p_loss = total_p,
        total_m_loss = total_m,
        hits = hits,
        max_hit = max_hit,
        duration = duration,
        is_dead = dead,
        key = Scoring.key(seq),
        created_at = now,
    }
    combo.score = Scoring.compute(combo, cfg)
    return combo
end

function Miner:emit(s, now, reason)
    if #s.chain == 0 then return nil end
    local combo = self:buildCombo(s.chain, s.mon_id, now)
    s.chain = {}
    if not combo then
        self.discarded = self.discarded + 1
        return nil
    end
    self.emitted = self.emitted + 1
    if self.sink then
        local ok, err = pcall(self.sink, combo)
        if not ok then
            self.log:error("miner_sink", "连招回调失败: %s", tostring(err))
        end
    end
    self.log:debug("miner_emit", "[%s] 连招 %s（%s）", s.mon_id, combo.key, LogText.reasonName(reason))
    return combo
end

-- 每个采样帧调用一次
-- sample: { ptr, mon_id, fsm, p_loss, m_loss, player_dead, distance }
function Miner:observe(sample, now)
    if type(sample) ~= "table" then return end
    local ptr = sample.ptr
    if type(ptr) ~= "number" or ptr <= 0 then return end
    if type(sample.mon_id) ~= "string" or sample.mon_id == "" then return end
    if type(sample.fsm) ~= "number" then return end

    local cfg = self.config
    local s = self.sessions[ptr]

    -- 怪物死亡：结算当前链并结束会话，避免死亡演出被拼进连招
    if sample.dead then
        if s and s.mon_id == sample.mon_id then self:flush(ptr, now) end
        self.sessions[ptr] = nil
        return
    end

    if not s or s.mon_id ~= sample.mon_id then
        if s then self:flush(ptr, now) end -- 换怪/指针复用：先结算旧会话
        if sample.fsm_valid == false then return end
        self.sessions[ptr] = self:newSession(ptr, sample.mon_id, sample.fsm, now)
        return
    end

    -- 1) 伤害先归到「当前正在播放的段」
    if s.seg then
        local p = sample.party_p_loss or sample.p_loss or 0
        if p > 0 then
            s.seg.p = s.seg.p + p
            if p >= (cfg.min_combo_damage or 0.01) then s.seg.hit = true end
            if p > s.seg.max_hit then s.seg.max_hit = p end
        end
        s.seg.m = s.seg.m + (sample.m_loss or 0)
        if sample.player_dead then s.seg.dead = true end
        s.seg.end_time = now
    end

    -- fsm 这一帧读失败：伤害仍归到当前段，但不要误判动作切换
    if sample.fsm_valid == false then return end
    if sample.fsm == s.last_fsm then return end

    -- 2) 动作切换：封段
    self:closeSegment(s, now)
    local gap = now - (s.last_change or now)
    s.last_fsm = sample.fsm
    s.last_change = now

    -- 3) 非法动作 -> 断档，不进入序列
    if self:isForbidden(sample.fsm) then
        self:emit(s, now, "forbidden")
        return
    end

    -- 3.5) 上一个动作持续超过 combo_timeout：结算旧链，当前动作作为新连招起手
    if gap > (cfg.combo_timeout or 4.5) then
        self:emit(s, now, "timeout")
    end

    -- 4) 链达到上限 -> 先结算，再以当前招开新链
    if #s.chain >= (cfg.max_combo_len or 20) then
        self:emit(s, now, "max_len")
    end

    s.seg = newSegment({
        fsm = sample.fsm,
        distance = sample.distance or 0,
    }, now)
end

-- 结算指定怪物当前链（热键/切换模式/怪物死亡时用）
function Miner:flush(ptr, now)
    local s = self.sessions[ptr]
    if not s then return nil end
    self:closeSegment(s, now)
    local combo = self:emit(s, now, "flush")

    -- 动作仍在继续时重开一段，避免 flush 之后的伤害全部丢失
    if not self:isForbidden(s.last_fsm) then
        s.seg = newSegment({ fsm = s.last_fsm, distance = 0 }, now)
    end
    return combo
end

-- 丢弃指定怪物当前未结算的观察链（越界保留写盘后清除临时状态时用）
function Miner:discard(ptr)
    if type(ptr) ~= "number" then return end
    self.sessions[ptr] = nil
end

function Miner:hasSession(ptr)
    return self.sessions[ptr] ~= nil
end

function Miner:flushAll(now)
    local ptrs = {}
    for ptr in pairs(self.sessions) do ptrs[#ptrs + 1] = ptr end
    table.sort(ptrs)
    local count = 0
    for _, ptr in ipairs(ptrs) do
        if self:flush(ptr, now) then count = count + 1 end
    end
    return count
end

-- 长时间没有动作变化时兜底结算，防止段链永远不封口
function Miner:stale(now, timeout)
    timeout = timeout or 12
    local ptrs = {}
    for ptr in pairs(self.sessions) do ptrs[#ptrs + 1] = ptr end
    table.sort(ptrs)
    for _, ptr in ipairs(ptrs) do
        local s = self.sessions[ptr]
        if s and (now - (s.last_change or now)) > timeout then
            self:flush(ptr, now)
            s.last_change = now
        end
    end
end

function Miner:stats()
    return {
        sessions = self.core.tableCount(self.sessions),
        emitted = self.emitted,
        discarded = self.discarded,
    }
end

return Miner
