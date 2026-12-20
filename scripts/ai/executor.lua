-- ai/executor.lua
-- =============================================================================
-- 回放执行器：把一条连招在怪物身上「按步重放」
--
-- 状态机（每只怪一份）：
--   run  -- 起手动作自然播放中；结束（fsm 变化）后推进到下一步
--   等待 -- 已写入下一招，等待游戏真正切换过去（超时重试，重试失败放弃）
--   rest -- 一套打完/桥梁失败，休息后进入冷却
--
-- 关键安全约束：
--   * 不写 ForbiddenFSM（演出/卡死招）
--   * 连续写失败 / 动作卡死超过阈值 -> 放弃并冷却
--   * 每分钟代理次数上限
--   * 每次回放结束把收益反馈给 Learner（UCB 的反馈闭环）
-- =============================================================================

local Policy = require("ai.policy")
local LogText = require("ai.log_text")

local Executor = {}
Executor.__index = Executor

function Executor.new(core, config, log, io, selector)
    local self = setmetatable({}, Executor)
    self.core = core
    self.config = config
    self.log = log
    self.clock = nil
    self.io = io or {}
    self.selector = selector
    self.onAttempt = nil

    self.states = {}
    self.cooldowns = {}
    self.start_times = {}

    self.stats = {
        started = 0,
        completed = 0,
        aborted = 0,
        writes = 0,
        repeats = 0,
        bridges = 0,
    }
    return self
end

function Executor:setConfig(config)
    self.config = config
end

function Executor:setClock(clock)
    self.clock = clock
end

function Executor:setSelector(fn)
    self.selector = fn
end

function Executor:setIO(io)
    self.io = io or {}
end

function Executor:reset()
    self.states = {}
    self.cooldowns = {}
    self.start_times = {}
end

function Executor:isIntercepting(ptr)
    return self.states[ptr] ~= nil
end

function Executor:recordStart(ptr, now)
    local list = self.start_times[ptr]
    if not list then
        list = {}
        self.start_times[ptr] = list
    end
    list[#list + 1] = now
end

function Executor:budgetExceeded(ptr, now)
    local limit = self.config.intercepts_per_minute
    if not limit or limit <= 0 then return false end
    local list = self.start_times[ptr]
    if not list then return false end

    local keep = {}
    for _, t in ipairs(list) do
        if now - t < 60 then keep[#keep + 1] = t end
    end
    self.start_times[ptr] = keep
    return #keep >= limit
end

function Executor:write(st, mon, fsm, now)
    if type(fsm) ~= "number" or fsm <= 0 then return false end
    local forbidden = self.config.ForbiddenFSM
    if forbidden and forbidden[fsm] then return false end

    local fn = self.io and self.io.setFSM
    if type(fn) ~= "function" then return false end

    local ok, result = pcall(fn, mon.ptr, fsm)
    if not ok or result == false then
        self.log:debug("exec_write", "代理招式状态 %s 失败", tostring(fsm))
        return false
    end
    self.stats.writes = self.stats.writes + 1
    return true
end

-- 写入下一招后统一进入等待状态（公共字段：预期动作、等待计时、重试计数）
function Executor:beginAwaiting(st, mon, expected, now)
    st.expected = expected
    st.last_played = expected
    st.awaiting = true
    st.active_since = nil
    st.wait_fsm = mon.fsm
    st.write_time = now
    st.rewrite_time = now
    st.since = now
    st.stuck = 0
    return st
end

function Executor:reward(st, reason)
    local score = (st.p_acc or 0) - 0.30 * (st.m_acc or 0)
    -- 玩家死亡本身就是最高收益；即使随后被安全闸门 abort，也要给这次加成
    if st.dead or reason == "player_dead" then score = score + 0.30 end
    if reason == "write_failed" or reason == "stuck" or reason == "forbidden" then
        score = score - 0.15
    end
    return self.core.clamp(score, -1, 1)
end

function Executor:recordAttempt(st, reason)
    if not st or not st.comboKey then return end
    local reward = self:reward(st, reason)
    if self.onAttempt then
        local ok, err = pcall(self.onAttempt, st.mon_id, st.comboKey, reward, st.p_acc or 0)
        if not ok then self.log:error("exec_feedback", "反馈失败: %s", tostring(err)) end
    end
    return reward
end

function Executor:abort(ptr, reason, now)
    local st = self.states[ptr]
    if not st then return false end
    self.states[ptr] = nil

    if st.phase ~= "rest" then
        self:recordAttempt(st, reason)
        self.stats.aborted = self.stats.aborted + 1
    end

    now = now or (self.clock and self.clock:now()) or os.time()
    self.cooldowns[ptr] = now + (self.config.intercept_cooldown or 3.5)
    self.log:info("exec_abort_" .. tostring(st.mon_id), "[%s] 放弃代理（%s），进入冷却",
        tostring(st.mon_id), LogText.reasonName(reason))
    return true
end

function Executor:bridgeOrRest(st, mon, policy, now)
    local cfg = self.config
    local last = st.last_played
    local bridge = policy and policy.bridge_map and last and policy.bridge_map[last]

    if bridge and #bridge > 0 and math.random() < (cfg.bridge_chance or 0) then
        -- 只跨组接桥：排除当前组自己的中段，避免接回同一套
        local candidates = {}
        for _, item in ipairs(bridge) do
            if item.group ~= st.group then
                local target = policy.combos[item.group]
                local next_fsm = target and target[item.step + 1]
                if next_fsm and not (cfg.ForbiddenFSM and cfg.ForbiddenFSM[next_fsm]) then
                    candidates[#candidates + 1] = {
                        group = item.group,
                        step = item.step,
                        target = target,
                        next_fsm = next_fsm,
                    }
                end
            end
        end

        if #candidates > 0 then
            local pick = candidates[math.random(#candidates)]
            if self:write(st, mon, pick.next_fsm, now) then
                st.group = pick.group
                st.combo = pick.target
                st.comboKey = (policy.combo_keys and policy.combo_keys[pick.group])
                    or table.concat(pick.target, "_")
                st.step = pick.step + 1
                self:beginAwaiting(st, mon, pick.next_fsm, now)
                st.hit = false
                st.last_damage = 0
                st.step_damage = 0
                st.last_was_repeat = false
                st.p_acc = 0
                st.m_acc = 0
                st.dead = false
                st.phase = "run"
                self.stats.bridges = self.stats.bridges + 1
                self.log:info("exec_bridge_" .. tostring(st.mon_id), "[%s] 跨组桥梁 → 候选组%d 第 %d 步: %d",
                    tostring(st.mon_id), pick.group, st.step, pick.next_fsm)
                return
            end
        end
    end

    -- 没有桥可接时，从安全池抽一招过渡（可能自然接进另一套连招）
    local safe = policy and policy.safe_pool
    if safe and #safe > 0 and math.random() < (cfg.safe_pool_chance or 0) then
        local pick = safe[math.random(#safe)]
        if pick and not (cfg.ForbiddenFSM and cfg.ForbiddenFSM[pick])
            and self:write(st, mon, pick, now) then
            st.phase = "safe"
            self:beginAwaiting(st, mon, pick, now)
            -- 上一套的收益已经结算过，清空避免中途放弃时重复记账
            st.comboKey = nil
            st.p_acc = 0
            st.m_acc = 0
            st.dead = false
            self.log:info("exec_safe_" .. tostring(st.mon_id), "[%s] 安全池过渡: %d", tostring(st.mon_id), pick)
            return
        end
    end

    -- 实验性：连招结束后把怪物转向玩家，减少玩家被击飞到背后导致 AI 丢失目标
    if cfg.face_player_after_combo and self.io and self.io.facePlayer then
        pcall(self.io.facePlayer, st.ptr)
    end

    st.phase = "rest"
    st.until_time = now + (cfg.rest_time or 0.8)
    self.log:debug("exec_rest", "[%s] 一套打完，休息 %.1fs", tostring(st.mon_id), cfg.rest_time or 0.8)
end

function Executor:complete(st, mon, policy, now)
    local reward = self:recordAttempt(st, "complete")
    self.stats.completed = self.stats.completed + 1
    self.log:info("exec_done_" .. tostring(st.mon_id), "[%s] 连招完成 %s | 玩家掉血 %.2f | 收益 %.2f",
        tostring(st.mon_id), tostring(st.comboKey), st.p_acc or 0, reward or 0)
    self:bridgeOrRest(st, mon, policy, now)
end

function Executor:advance(st, mon, policy, now, player)
    local cfg = self.config

    -- 0) 上一招是单招桥梁写出的 B：先尝试接入其他组里包含 B 的后续
    if st.pending_bridge_b then
        local b = st.pending_bridge_b
        st.pending_bridge_b = nil
        local candidates = {}
        local bridge = policy and policy.bridge_map and policy.bridge_map[b]
        for _, item in ipairs(bridge or {}) do
            if item.group ~= st.group then
                local target = policy.combos[item.group]
                local next_fsm = target and target[item.step + 1]
                if next_fsm and not (cfg.ForbiddenFSM and cfg.ForbiddenFSM[next_fsm]) then
                    candidates[#candidates + 1] = {
                        group = item.group,
                        step = item.step,
                        target = target,
                        next_fsm = next_fsm,
                    }
                end
            end
        end

        if #candidates > 0 then
            local pick = candidates[math.random(#candidates)]
            if self:write(st, mon, pick.next_fsm, now) then
                st.group = pick.group
                st.combo = pick.target
                st.comboKey = (policy.combo_keys and policy.combo_keys[pick.group])
                    or table.concat(pick.target, "_")
                st.step = pick.step + 1
                self:beginAwaiting(st, mon, pick.next_fsm, now)
                st.hit = false
                st.step_damage = 0
                st.last_damage = 0
                st.last_was_repeat = false
                st.p_acc = 0
                st.m_acc = 0
                st.dead = false
                st.phase = "run"
                self.stats.bridges = self.stats.bridges + 1
                self.log:info("exec_bridge_" .. tostring(st.mon_id),
                    "[%s] 桥梁 接续招=%d → 候选组%d 第 %d 步: %d",
                    tostring(st.mon_id), b, pick.group, st.step, pick.next_fsm)
                return
            end
        end

        -- 没有其他组包含 B：B 作为插入招，继续当前组下一步
        st.last_played = b
        st.hit = false
        st.step_damage = 0
        st.last_damage = 0
        st.last_was_repeat = false
    end

    -- 1) 命中复读：刚打完的招有概率再来一次（复读后的同一招不再复读）
    if st.hit and st.last_played and not st.last_was_repeat then
        local chance = cfg.repeat_chance or 0
        if (st.last_damage or 0) >= (cfg.repeat_high_damage or 0.25) then
            chance = cfg.repeat_high_damage_chance or chance
        end
        if math.random() < chance and self:write(st, mon, st.last_played, now) then
            self:beginAwaiting(st, mon, st.last_played, now)
            st.hit = false
            st.step_damage = 0
            st.last_damage = 0
            st.last_was_repeat = true
            st.repeat_serial = (st.repeat_serial or 0) + 1
            st.repeats = (st.repeats or 0) + 1
            self.stats.repeats = self.stats.repeats + 1
            self.log:info("exec_repeat_" .. tostring(st.mon_id), "[%s] 高伤复读: %d",
                tostring(st.mon_id), st.last_played)
            return
        end
    end
    st.hit = false
    st.step_damage = 0
    st.last_damage = 0
    st.last_was_repeat = false

    -- 2) 随机跳转：偶尔脱离脚本，避免机械化
    local jump = cfg.random_jump_chance or 0
    if jump > 0 and (st.step or 1) >= 3 and math.random() < jump then
        self:abort(st.ptr, "random_jump", now)
        return
    end

    -- 3) 推进（只有写入成功才前进步数，失败时原地重试，避免跳步）
    local next_step = (st.step or 1) + 1
    local combo = st.combo
    if not combo or next_step > #combo then
        st.step = next_step
        self:complete(st, mon, policy, now)
        return
    end

    -- 随机退出：每次真正推进前按概率脱离代理，让怪物自然接回 AI
    local quit = cfg.random_abort_chance or 0
    if quit > 0 and math.random() < quit then
        self:abort(st.ptr, "random_abort", now)
        return
    end

    -- 单招桥梁：每次推进有 10% 概率写入 A->B；B 打完后接入包含它的其他组
    local bridgeChance = cfg.micro_bridge_chance or 0
    if bridgeChance > 0 and st.last_played and self.microBridge
        and math.random() < bridgeChance then
        local a_fsm = st.last_played
        local b = self.microBridge(mon, player, a_fsm, now)
        if b then
            self:beginAwaiting(st, mon, b, now)
            st.hit = false
            st.step_damage = 0
            st.last_damage = 0
            st.last_was_repeat = false
            st.pending_bridge_b = b
            self.log:info("exec_micro_bridge_" .. tostring(st.mon_id),
                "[%s] 单招桥梁 当前招=%d → 接续招=%d，等接续招打完接入其他组",
                tostring(st.mon_id), a_fsm, b)
            return
        end
    end

    local next_fsm = combo[next_step]
    if not next_fsm then
        self:abort(st.ptr, "invalid_step", now)
        return
    end
    if cfg.ForbiddenFSM and cfg.ForbiddenFSM[next_fsm] then
        self:abort(st.ptr, "forbidden", now)
        return
    end

    if self:write(st, mon, next_fsm, now) then
        st.step = next_step
        self:beginAwaiting(st, mon, next_fsm, now)
        self.log:info("exec_step_" .. tostring(st.mon_id),
            "[%s] 推进第 %d/%d 步: %d", tostring(st.mon_id), next_step, #combo, next_fsm)
    else
        st.stuck = (st.stuck or 0) + 1
        if st.stuck > (cfg.max_stuck or 2) then
            self:abort(st.ptr, "write_failed", now)
        end
    end
end

-- mon: { ptr, mon_id, fsm, p_loss, m_loss, dead, distance }
function Executor:update(mon, player, policy, now)
    if type(mon) ~= "table" or type(mon.ptr) ~= "number" or mon.ptr < 0x10000 then return end
    if type(mon.fsm) ~= "number" then return end
    if mon.fsm_valid == false then return end

    local cfg = self.config
    local ptr = mon.ptr
    local st = self.states[ptr]

    -- 休息阶段：不累计战果，只等待释放
    if st and st.phase == "rest" then
        if now >= (st.until_time or 0) then
            self.states[ptr] = nil
            self.cooldowns[ptr] = now + (cfg.intercept_cooldown or 3.5)
        end
        return
    end

    -- 累计本套连招的战果（反馈闭环的数据来源）
    if st then
        if mon.p_loss and mon.p_loss > 0 then
            st.p_acc = (st.p_acc or 0) + mon.p_loss
            st.step_damage = (st.step_damage or 0) + mon.p_loss
            st.hit = true
            st.last_damage = st.step_damage
        end
        if mon.m_loss and mon.m_loss > 0 then
            st.m_acc = (st.m_acc or 0) + mon.m_loss
        end
        if player and player.dead then st.dead = true end
    end

    -- 安全池过渡阶段：只等这一招播完，不推进连招
    if st and st.phase == "safe" then
        if st.awaiting then
            if mon.fsm == st.expected then
                st.awaiting = false
                st.since = now
            elseif now - (st.write_time or now) > ((cfg.write_grace or 0.8) + 1.0) then
                self.states[ptr] = nil
                self.cooldowns[ptr] = now + 0.5
            end
            return
        end
        if mon.fsm ~= st.expected or now - (st.since or now) > (cfg.step_timeout or 3.0) then
            self.states[ptr] = nil
            self.cooldowns[ptr] = now + 0.5
        end
        return
    end

    -- 空闲：寻找起手机会
    if not st then
        local cd = self.cooldowns[ptr]
        if cd and now < cd then return end
        if self:budgetExceeded(ptr, now) then return end
        if not policy or type(policy.combos) ~= "table" or #policy.combos == 0 then return end

        local candidates = Policy.candidates(policy, mon.fsm)
        if #candidates == 0 then return end

        local chosen
        if self.selector then chosen = self.selector(mon.mon_id, candidates) end
        chosen = chosen or candidates[1]
        local combo = chosen.combo or policy.combos[chosen.group]
        if not combo or #combo < 2 then return end

        st = {
            ptr = ptr,
            mon_id = mon.mon_id,
            group = chosen.group,
            step = 1,
            combo = combo,
            comboKey = chosen.key,
            expected = mon.fsm,
            last_played = mon.fsm,
            awaiting = false,
            active_since = now,
            since = now,
            write_time = now,
            stuck = 0,
            hit = false,
            last_damage = 0,
            step_damage = 0,
            last_was_repeat = false,
            repeat_serial = 0,
            p_acc = 0,
            m_acc = 0,
            dead = false,
            phase = "run",
            start_time = now,
        }
        self.states[ptr] = st
        self:recordStart(ptr, now)
        self.stats.started = self.stats.started + 1
        self.log:info("exec_start_" .. tostring(mon.mon_id), "[%s] 起手 %d → 候选组%d（%d 招）",
            tostring(mon.mon_id), mon.fsm, chosen.group, #combo)
        return
    end

    -- 等待游戏切换到目标动作
    if st.awaiting then
        if mon.fsm == st.expected then
            st.awaiting = false
            st.since = now
            st.active_since = now
            st.stuck = 0
            return
        end

        -- 当前动作已经结束、但请求没生效：重发，但两次重发至少间隔 0.3s，避免重播
        if st.wait_fsm and mon.fsm ~= st.wait_fsm
            and now - (st.rewrite_time or 0) > 0.3 then
            self:write(st, mon, st.expected, now)
            st.wait_fsm = mon.fsm
            st.write_time = now
            st.rewrite_time = now
            st.stuck = 0
            return
        end

        -- 动作还没结束：不重复写，避免反复重置同一动作导致变慢/打断
        if now - (st.write_time or now) > (cfg.step_timeout or 6.0) then
            self:abort(ptr, "stuck", now)
        end
        return
    end

    -- 正在播放预期动作
    if mon.fsm == st.expected then
        if now - (st.since or now) > (cfg.step_timeout or 6.0) then
            -- 动作迟迟不结束：放弃而不是强行写下一招，避免动画被剪断
            self:abort(ptr, "stuck", now)
        end
        return
    end

    -- 当前招已结束（不管游戏接下来自然出什么），都主动推进并写下一招
    -- 最短停留保护：确认进入目标动作后不足 step_min_time 时先不推进
    local minTime = cfg.step_min_time or 0
    if minTime > 0 and st.active_since then
        local elapsed = now - st.active_since
        if elapsed < 0 then elapsed = 0 end
        if elapsed < minTime then return end
    end
    st.last_played = st.expected
    self:advance(st, mon, policy, now, player)
end

-- 诊断用：无视当前 fsm 是否匹配起手，直接强制回放 Top1
function Executor:forceStart(mon, policy, now)
    if type(mon) ~= "table" or type(mon.ptr) ~= "number" then return false end
    if self.states[mon.ptr] then return false end
    if not policy or type(policy.combos) ~= "table" or #policy.combos == 0 then return false end

    local combo = policy.combos[1]
    if type(combo) ~= "table" or #combo < 2 then return false end

    local first = combo[1]
    if not first then return false end
    if self.config.ForbiddenFSM and self.config.ForbiddenFSM[first] then return false end
    if not self:write(nil, mon, first, now) then return false end

    local st = {
        ptr = mon.ptr,
        mon_id = mon.mon_id,
        group = 1,
        step = 1,
        combo = combo,
        comboKey = (policy.combo_keys and policy.combo_keys[1]) or table.concat(combo, "_"),
        hit = false,
        last_damage = 0,
        step_damage = 0,
        last_was_repeat = false,
        repeat_serial = 0,
        p_acc = 0,
        m_acc = 0,
        dead = false,
        phase = "run",
        start_time = now,
    }
    self:beginAwaiting(st, mon, first, now)
    self.states[mon.ptr] = st
    self:recordStart(mon.ptr, now)
    self.stats.started = self.stats.started + 1
    self.log:info("exec_force_" .. tostring(mon.mon_id),
        "[%s] 手动强制回放 候选组1（%d 招），代理 %d", tostring(mon.mon_id), #combo, first)
    return true
end

function Executor:summary(english)
    local en = english
    if en == nil then en = LogText.isEnglish() end
    if en then
        return string.format(
            "Control: start %d / complete %d / abort %d | control %d / repeat %d / bridge %d",
            self.stats.started, self.stats.completed, self.stats.aborted,
            self.stats.writes, self.stats.repeats, self.stats.bridges
        )
    end
    return string.format(
        "代理：起手 %d / 完成 %d / 放弃 %d | 代理 %d / 复读 %d / 桥梁 %d",
        self.stats.started, self.stats.completed, self.stats.aborted,
        self.stats.writes, self.stats.repeats, self.stats.bridges
    )
end

return Executor
