-- ai/flying_trace.lua
-- =============================================================================
-- 飞行高度状态追踪（只读、仅内存；不再写 CSV/代理台日志）
--
-- 每帧维护每只怪的 ground_y / 当前 fsm：
--   * 供 Main:isFlyingMonster 判定飞行状态（dy 阈值 + 白名单灰区）；
--   * 供飞行白名单权重学习（init / fsm 变化 / 每 flying_observe_interval 秒采样点调用 observe）；
--   * 观察距离门：dist > flying_trace_max_distance(7000) 关闭该怪观察学习，
--     关闭后必须 dist < flying_trace_restore_distance(2000) 才重新开启。
-- 不再产生飞行追踪日志文件，也不打印 [飞行] 代理台行。
-- =============================================================================

local FlyingTrace = {}
FlyingTrace.__index = FlyingTrace

function FlyingTrace.new(core, config, log)
    local self = setmetatable({}, FlyingTrace)
    self.core = core
    self.config = config
    self.log = log
    self.states = {}
    self.gates = {}
    self:setConfig(config)
    return self
end

function FlyingTrace:setConfig(config)
    self.config = config
    local v = tonumber(config and config.flying_observe_interval) or 1.0
    if v < 0.05 then v = 0.05 end
    self._observeEvery = v
end

function FlyingTrace:setWhitelist(whitelist)
    self.whitelist = whitelist
end

function FlyingTrace:isGateOpen(mon)
    if type(mon) ~= "table" or type(mon.ptr) ~= "number" then return true end
    local gate = self.gates and self.gates[mon.ptr]
    if not gate then return true end
    if mon.mon_id and gate.mon_id ~= mon.mon_id then return true end
    return gate.active ~= false
end

function FlyingTrace:resetAll()
    self.states = {}
    self.gates = {}
end

function FlyingTrace:record(state, mon)
    if not self.whitelist then return end
    local y = mon.y or 0
    local groundY = state.ground_y or y
    local dy = y - groundY
    self.whitelist:observe(mon.mon_id or state.mon_id, mon.fsm, dy, y, groundY)
end

function FlyingTrace:update(mon, player, now, frame)
    if type(mon) ~= "table" or type(mon.ptr) ~= "number" then return end
    if type(mon.mon_id) ~= "string" or mon.mon_id == "" then return end
    if mon.dead or type(mon.fsm) ~= "number" then
        self.states[mon.ptr] = nil
        return
    end

    -- 观察距离门：> max_distance(7000) 关闭；关闭后必须 < restore_distance(2000) 才恢复
    local gate = self.gates[mon.ptr]
    if not gate or gate.mon_id ~= mon.mon_id then
        gate = { mon_id = mon.mon_id, active = true }
        self.gates[mon.ptr] = gate
    end
    local y = mon.y or 0
    if type(player) == "table" and (player.x or player.z) then
        local checkDist = self.core.dist2(mon, player)
        local maxDist = self.config.flying_trace_max_distance or 7000
        local restoreDist = self.config.flying_trace_restore_distance or 2000
        if gate.active then
            if checkDist > maxDist then
                gate.active = false
                self.states[mon.ptr] = nil
                return
            end
        elseif checkDist < restoreDist then
            gate.active = true
        else
            self.states[mon.ptr] = nil
            return
        end
    end

    local state = self.states[mon.ptr]
    if not state or state.mon_id ~= mon.mon_id then
        state = {
            mon_id = mon.mon_id,
            ground_y = y,
            last_fsm = mon.fsm,
            last_sample = now,
        }
        self.states[mon.ptr] = state
        self:record(state, mon)
        return
    end

    if y < (state.ground_y or y) then state.ground_y = y end
    if state.last_fsm ~= mon.fsm then
        state.last_fsm = mon.fsm
        self:record(state, mon)
    end
    local observeEvery = self._observeEvery or 1.0
    if not state.last_sample or (now - state.last_sample) >= observeEvery then
        state.last_sample = now
        self:record(state, mon)
    end
end

return FlyingTrace
