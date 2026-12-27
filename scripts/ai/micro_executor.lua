-- ai/micro_executor.lua
-- =============================================================================
-- 纯单招学习：只做「单步替换」，不维护连招状态机。
--
--   A 接近尾声 -> 查 SafePool[A] 的派生 B -> 强写 B -> 等 B 打完 -> 交还代理权
--
-- 写入 B 后开启 2 秒学习窗口，只累计玩家/怪物掉血，窗口结束按黑龙学习机
-- 记一次 samples/player_loss/monster_loss；不代理后续动作。
-- =============================================================================

local SkillUtil = require("ai.skill_util")
local LogText = require("ai.log_text")

local Micro = {}
Micro.__index = Micro

function Micro.new(core, config, log, adapter, pool, seedFn)
    local self = setmetatable({}, Micro)
    self.core = core
    self.config = config
    self.log = log
    self.adapter = adapter
    self.pool = pool
    self.seedFn = seedFn
    self.enabled = config.micro_enabled ~= false
    self.paused = false
    self.states = {}
    self.cooldowns = {}
    self.chains = {}
    self.burn_states = {}   -- ptr -> DoT 持续窗口（只识别首次出现的第一招）
    self._burnConfig = nil
    self._busy_count = 0
    self.stats = {
        intercepts = 0,
        hits = 0,
        misses = 0,
        repeats = 0,
        learnings = 0,
        skips = 0,
        bridges = 0,
    }
    self:buildTune()
    return self
end

function Micro:setConfig(config)
    self.config = config
    self._burnConfig = nil
    self:buildTune()
    -- 模式选择由启动配置/F12 决定；F9 只更新参数，不覆盖运行时 enabled/paused
end

-- 异常/DoT 阈值缓存（配置重载时清空重建），避免每帧 tonumber/配置表查询
function Micro:burnConfig()
    local c = self._burnConfig
    if c then return c end
    local cfg = self.config
    c = {
        threshold = tonumber(cfg.micro_burn_threshold) or 0.005,
        dotHold = tonumber(cfg.micro_burn_dot_hold) or 3.0,
        hold = tonumber(cfg.micro_burn_hold) or 10.0,
        minDuration = tonumber(cfg.micro_burn_min_duration) or 8.0,
    }
    self._burnConfig = c
    return c
end

-- 每帧空闲路径用到的调参数值缓存（构造/配置重载时构建），热路径直接读 self._tune 字段
function Micro:buildTune()
    local cfg = self.config
    local t = {
        hitThreshold = cfg.micro_hit_threshold or 0.02,
        minActionTime = cfg.micro_min_action_time or 0.2,
        triggerProgress = cfg.micro_trigger_progress or 0.98,
        triggerRemainingFrames = cfg.micro_trigger_remaining_frames or 2,
        triggerRemainingRatio = cfg.micro_trigger_remaining_ratio or 0,
        triggerTime = cfg.micro_trigger_time or 1.5,
        hitDetectCooldown = tonumber(cfg.micro_hit_detect_cooldown) or 21.0,
    }
    self._tune = t
    return t
end

function Micro:setEnabled(value)
    self.enabled = value and true or false
    self.paused = false
    if not self.enabled then self:reset() end
end

function Micro:setPaused(value)
    self.paused = value and true or false
end

function Micro:reset()
    self.states = {}
    self.cooldowns = {}
    self.chains = {}
    self.burn_states = {}
    self._dir_cache = {}
    self._busy_count = 0
end

-- 当前是否判定为飞行（由 Main:isFlyingMonster 注入：dy 阈值 + 白名单灰区）
function Micro:flyingNow(mon)
    if not self.isFlyingFn or type(mon) ~= "table" then return false end
    return self.isFlyingFn(mon) == true
end

-- 飞行状态下选招走飞行技能池（四段距离内；4000_plus 回退普通池）
function Micro:pickPool(flying, context)
    local distance = (type(context) == "table") and context.distance or context
    if flying and self.flying_pool and context and distance ~= "4000_plus" then
        return self.flying_pool
    end
    return self.pool
end

-- 按怪物当前飞行/距离选池，统一 distanceOf 口径（各调用点不再重复拼参）
function Micro:poolForMon(mon)
    return self:pickPool(self:flyingNow(mon), self:distanceOf(mon and mon.distance))
end

-- 飞行状态下学习窗口写入飞行技能池；飞行且 3600_plus 时跳过记录
function Micro:observePool(state, mon)
    if state.flying and self.flying_pool then
        local dist = state.context and state.context.distance
        if dist == "4000_plus" then return nil end
        return self.flying_pool
    end
    return self.pool
end

function Micro:canAct(mon, player)
    if not mon or type(mon.ptr) ~= "number" then return false, "invalid_monster" end
    if mon.dead or mon.hp_valid == false then return false, "monster_dead" end
    if not player or player.dead or player.hp_valid == false then return false, "player_unreadable" end
    local ok, reason = self.adapter:canIntervene(mon, player)
    return ok and true or false, reason
end

-- 代理静默返回路径的限频诊断（同一怪同一原因 8 秒最多一条）
function Micro:diagnose(mon, reason, now, fmt, ...)
    local cfg = self.config
    if cfg.print_enabled == false or cfg.fixed_verbose == false then return end
    local buf = self._diag
    if not buf then
        buf = {}
        self._diag = buf
    end
    local ptr = mon and mon.ptr or 0
    local per = buf[ptr]
    if not per then
        per = {}
        buf[ptr] = per
    end
    if now - (per[reason] or 0) < 8 then return end
    per[reason] = now
    self.log:info("micro_diag_" .. tostring(reason), fmt, ...)
end

-- 血量阶段：benevolent（>70%，善意）/ wounded / low_hp / critical（<=70%，恶意）
function Micro:phaseOf(mon)
    local cfg = self.config
    if cfg.micro_phase_enabled == false then
        return "normal", nil
    end

    local name = "normal"
    local hp = tonumber(mon and mon.hp)
    local hpMax = tonumber(mon and mon.hp_max)
    -- 血量读不到时不进入善意阶段，回退到 normal（保守恶意默认）
    local ratio = (hp and hpMax and hpMax > 0) and (hp / hpMax) or nil

    if ratio ~= nil then
        if ratio <= (cfg.micro_phase_hp_critical or 0.25) then
            name = "critical"
        elseif ratio <= (cfg.micro_phase_hp_low_hp or 0.55) then
            name = "low_hp"
        elseif ratio <= (cfg.micro_phase_hp_wounded or 0.70) then
            name = "wounded"
        elseif ratio > (cfg.micro_phase_hp_benevolent or 0.70) then
            name = "benevolent"
        end
    end

    local profile = cfg.micro_phase_profile and cfg.micro_phase_profile[name]
    return name, profile
end

function Micro:distanceOf(d)
    d = tonumber(d) or 0
    if d < 1000 then
        return "0_1000"
    elseif d < 1800 then
        return "1000_1800"
    elseif d < 2800 then
        return "1800_2800"
    elseif d < 4000 then
        return "2800_4000"
    end
    return "4000_plus"
end

-- 方向记录 + 距离池上下文：四向 + 四段距离 + plus；方向只记录不参与选招，玩家受击状态参与选招评分
function Micro:contextOf(mon, player, now)
    -- 方向四元数读取较重：按怪缓存一小段时间，采样/触发时复用
    local ptr = mon and mon.ptr
    local cache = self._dir_cache
    if not cache then
        cache = {}
        self._dir_cache = cache
    end
    local dirCache = type(ptr) == "number" and cache[ptr] or nil
    local ttl = tonumber(self.config.micro_direction_cache) or 0.2
    local direction
    if dirCache and ttl > 0 and now and (now - dirCache.t) < ttl then
        direction = dirCache.d
    else
        direction = self.adapter:directionOf(mon, player)
        if type(ptr) == "number" then
            if not dirCache then
                dirCache = { t = 0, d = nil }
                cache[ptr] = dirCache
            end
            dirCache.t = now or 0
            dirCache.d = direction
        end
    end
    local react = false
    local reactUntil = self.adapter and self.adapter.player_react_until
    if reactUntil and now and now <= reactUntil then
        react = true
    end
    if not react and player then
        local loss = tonumber(player.direct_p_loss) or tonumber(player.p_loss) or 0
        react = loss > 0
    end
    local hpRatio = nil
    if type(player) == "table" then
        local hp = tonumber(player.hp)
        local hpMax = tonumber(player.hp_max)
        if hp and hpMax and hpMax > 0 then hpRatio = hp / hpMax end
    end
    -- 选招距离池优先取当前最近玩家（本地玩家 + 在场玩家槽位，排除随从猫）到怪物的距离
    local ad = self.adapter
    local dist = ad and ad.nearestPlayerDistance and ad:nearestPlayerDistance(mon) or nil
    if not dist or dist <= 0 then dist = mon and mon.distance end
    return {
        direction = direction,
        distance = self:distanceOf(dist),
        player_react = react,
        player_hp_ratio = hpRatio,
    }
end

-- 回血优先：有玩家正在回血时，按最近回血玩家到怪物的距离池选招
-- 单招 A-B 与连招桥梁共用此逻辑
function Micro:applyHealFocus(mon, context)
    if not context or not self.adapter or not self.adapter.nearestHealerDistance then return context end
    local dist = self.adapter:nearestHealerDistance(mon)
    if dist and dist >= 0 then
        context.distance = self:distanceOf(dist)
        context.heal_focus = true
    end
    return context
end

function Micro:write(mon, fsm)
    return self.adapter:setMonsterFSM(mon.ptr, fsm)
end

-- B 的排除判断：底层禁止动作（ForbiddenFSM / ForbiddenTHK）与过渡动作池
function Micro:isBlockedB(mon_id, fsm)
    return SkillUtil.isBlockedB(self.config, self.transition_pool, mon_id, fsm)
end

function Micro:bFilter(mon_id)
    local cache = self.filter_cache
    if not cache then
        cache = {}
        self.filter_cache = cache
    end
    local f = cache[mon_id]
    if not f then
        f = function(fsm)
            if self:isBlockedB(mon_id, fsm) then return false end
            -- 过渡池动作不作为接续招 B（避免善意阶段把无伤/过渡动作当成善良招选出）
            local tp = self.transition_pool
            if tp and tp.isAction and tp:isAction(mon_id, fsm) then return false end
            return true
        end
        cache[mon_id] = f
    end
    return f
end

-- 统一的选 B 流程：当前池 -> 全局兜底 -> 种子，统一排除被禁止的 B
function Micro:chooseB(mon, a_fsm, flying, profile, context, pool)
    -- 过渡池动作：A（当前招）排除；B（候选接续招）在 bFilter 中排除
    local tp = self.transition_pool
    if tp and tp.isAction and tp:isAction(mon.mon_id, a_fsm) then return nil end
    pool = pool or self:pickPool(flying, context)
    -- 当前玩家是否处于持续掉血异常状态（供选招概率：无异常时才提升异常标签技能概率）
    if type(context) == "table" then
        local bs = self.burn_states and self.burn_states[mon.ptr]
        context.dot_active = bs ~= nil and bs.dot_active == true
    end
    local filter = self:bFilter(mon.mon_id)
    local b, entry = pool:pick(mon.mon_id, a_fsm, profile, context, filter)
    if not b then
        b, entry = pool:pickGlobal(mon.mon_id, a_fsm, profile, context, filter)
    end
    if not b then
        b = self:seedPick(mon.mon_id, a_fsm, flying)
        entry = nil
    end
    if not b or b == a_fsm or self:isBlockedB(mon.mon_id, b) then
        return nil, nil
    end
    return b, entry
end

-- 连招推进中的桥梁：A 从安全池选 B，写 B 并开启学习窗口；返回 B 供连招执行器等待
function Micro:bridge(mon, player, a_fsm, now)
    if type(mon) ~= "table" or type(a_fsm) ~= "number" then return nil end
    -- 地形高度差门：关闭时不代理
    if self.flying_trace and self.flying_trace.altGateOpen
        and not self.flying_trace:altGateOpen(mon) then
        return nil
    end
    -- 底层优先级最高：ForbiddenFSM / ForbiddenTHK 状态不代理（先于过渡动作池判断）
    if SkillUtil.isForbidden(self.config, a_fsm) then return nil end
    -- 底层优先级最高：A 为 ForbiddenTHK 状态时，桥梁也不代理（先于过渡动作池判断）
    if self.config.micro_skip_nonattack ~= false
        and SkillUtil.isForbiddenTHK(self.config, a_fsm) then
        return nil
    end
    -- 大招不接管：A 已判定为大招，或本帧同时命中 >=N 名玩家各 >= 比例直接伤害且怪物自身未掉血
    if self.config.micro_big_move_guard ~= false then
        local curState = self.states and self.states[mon.ptr]
        if curState and curState.big_move then return nil end
        local victims = self.adapter and self.adapter.party_victims
        local minVictims = self.config.micro_big_move_min_victims or 4
        if type(victims) == "table" and #victims >= minVictims then
            local need = self.config.micro_big_move_victim_loss or 0.5
            local count = 0
            for i = 1, #victims do
                local v = victims[i]
                local d = v and v.direct or 0
                if d >= need then count = count + 1 end
            end
            local noSelfLoss = (self.config.micro_big_move_require_no_self_loss == false)
                or (mon.m_loss or 0) <= 1e-4
            if count >= minVictims and noSelfLoss then
                return nil
            end
        end
    end
    if not self:canAct(mon, player) then return nil end
    -- [隔离：空伤害池] 桥梁不再按 no_damage 池排除 A（回退旧逻辑）
    -- if self.config.micro_skip_nonattack ~= false
    --     and self.pool:isNoDamage(mon.mon_id, a_fsm) then return nil end

    -- 过渡动作池：A 为无命中/无伤害的过渡动作时不介入桥梁
    local tp = self.transition_pool
    if tp and self.config.transition_pool_enabled ~= false
        and tp:isAction(mon.mon_id, a_fsm) then return nil end

    local flying = self:flyingNow(mon)
    local context = self:contextOf(mon, player, now)
    self:applyHealFocus(mon, context)
    local pool = self:pickPool(flying, context)
    -- A 权重门（初始权重允许有限探索，权重归零后暂停兜底/种子代理）
    local allowA = self:checkAGates(pool, mon.mon_id, a_fsm, context.direction)
    if not allowA then return nil end
    local phase, profile = self:phaseOf(mon)
    local b = self:chooseB(mon, a_fsm, flying, profile, context, pool)
    if not b then return nil end
    if not self:write(mon, b) then return nil end
    local curState = self.states[mon.ptr]
    if curState and curState.last_fsm == a_fsm then
        -- 被代理时也把 A 的过渡状态结算（仅在持续够久且无直接伤害时 markNoHit；不计待机比例）
        self:settleTransition(mon, a_fsm, curState, now, true)
        self:flushTransitionDirs(mon, a_fsm, curState)
    end

    local state = self:startWindow(mon, player, now, a_fsm, b, true, flying)
    state.phase = phase
    state.context = context
    self.stats.bridges = self.stats.bridges + 1
    self.log:info("micro_bridge_" .. tostring(mon.mon_id),
        "[单招] 连招桥梁 连招段ID=%s 当前招=%d → 接续招=%d | 阶段=%s 方向=%s 距离=%s，等接续招打完接入其他组",
        SkillUtil.comboId(mon.mon_id, a_fsm, b), a_fsm, b, LogText.phaseName(phase),
        LogText.directionName(context and context.direction), context and context.distance or "?")
    return b
end

-- 方向权重累计核心：向指定池的该 A 加一次方向权重（pool 为空则不累计）
function Micro:addDirWeight(pool, mon, a_fsm, direction)
    if not pool or type(mon) ~= "table" or not direction then return end
    if pool.addADirWeight then
        pool:addADirWeight(mon.mon_id, a_fsm, direction)
    end
end

-- 方向权重累计：未指定池时按飞行/距离选池
function Micro:noteADirWeight(mon, a_fsm, direction, pool)
    if type(mon) ~= "table" or not direction then return end
    pool = pool or self:poolForMon(mon)
    self:addDirWeight(pool, mon, a_fsm, direction)
end

-- 把当前 A 段累计的“被命中玩家方向”写入方向权重（前/后各一次；未命中不加）
function Micro:flushTransitionDirs(mon, a_fsm, state)
    if type(state) ~= "table" then return end
    if not state.a_dir_front and not state.a_dir_back then return end
    local pool = self:poolForMon(mon)
    if state.a_dir_front then self:addDirWeight(pool, mon, a_fsm, "front") end
    if state.a_dir_back then self:addDirWeight(pool, mon, a_fsm, "back") end
    state.a_dir_front = nil
    state.a_dir_back = nil
end

-- A 门控统一检查：攻击/待机门 + 方向门，两组各自独立解除：
--   攻击/待机权重都封顶（攻51+待50）→ 只取消攻击/待机门；
--   方向权重都封顶（前50+后51）→ 取消方向门并返回 dirReleased=true 供范围技能判断（前后仍按正常方向权重出招，左右/未知近距离额外 +0.05）。
-- 返回 ok, failGate, dirReleased（failGate 为 "attack" 或 "direction"）
function Micro:checkAGates(pool, mon_id, a_fsm, direction)
    if not pool or type(a_fsm) ~= "number" then return true, nil, false end
    local cfg = self.config
    local attackReleased, dirReleased = false, false
    if pool.aCappedGates then
        attackReleased, dirReleased = pool:aCappedGates(mon_id, a_fsm)
    end
    -- 善良/恶意标签只做区分（供阶段选招使用），不作为门控/出招权重：不再因 aKindTagged 绕过门控
    if cfg.micro_a_weight_gate ~= false and not attackReleased
        and not pool:aAllowed(mon_id, a_fsm) then
        return false, "attack", false
    end
    if cfg.micro_a_dir_weight_gate ~= false and not dirReleased
        and not pool:aDirAllowed(mon_id, a_fsm, direction) then
        return false, "direction", false
    end
    return true, nil, dirReleased == true
end

-- 范围技能（方向权重前/后都封顶）额外出招权重：
-- 仅玩家不在前/后方位（左右或未知方向）且距离 <= micro_a_aoe_distance 时 +micro_a_aoe_weight_bonus（0.05）；前后方位按正常方向权重出招，不额外加成。
function Micro:rangeSkillBonus(mon, context, dirReleased)
    if not dirReleased then return 0 end
    local direction = context and context.direction
    if direction == "front" or direction == "back" then return 0 end
    local dist = tonumber(mon and mon.distance) or 0
    if dist > (tonumber(self.config.micro_a_aoe_distance) or 1000) then return 0 end
    return tonumber(self.config.micro_a_aoe_weight_bonus) or 0.15
end

function Micro:startWindow(mon, player, now, a_fsm, b_fsm, is_bridge, flying)
    local state = self.states[mon.ptr]
    if not state then
        state = {}
        self.states[mon.ptr] = state
    end
    self:setBusy(state, true)
    state.expected = b_fsm
    state.a = a_fsm
    state.b = b_fsm
    state.is_bridge = is_bridge and true or false
    state.start = now
    state.read_after = now + (self.config.micro_read_delay or 2.3)
    state.learn_until = now + (self.config.micro_learn_window or 2.6)
    state.p_acc = 0
    state.m_acc = 0
    state.repeat_count = 0
    state.seen_b = false
    state.hit_dir_front = nil
    state.hit_dir_back = nil
    state.skip_fsm = nil
    state.last_fsm = mon.fsm
    state.a_since = now
    state.flying = (flying == nil) and self:flyingNow(mon) or (flying == true)
    state.damage_distance = nil
    state.party_acc = 0
    state.party_distances = nil
    -- [隔离：空伤害池] 实时命中跟踪字段已停用
    -- state.a_p_acc = 0
    -- state.a_hit = false
    return state
end

--[[ [隔离：空伤害池] 整段 settleAction 已注释隔离，空伤害池不再记录/移除
-- 一段 A 出招结束后的空伤害结算：
--   本次动作期间命中过 -> 从空伤害池移除（命中时已实时移除，这里兜底）；
--   持续够长且仍未命中 -> 记入空伤害池（后续不再代理该 A）。
function Micro:settleAction(mon, a_fsm, a_since, now, hit)
    if type(a_fsm) ~= "number" or type(mon) ~= "table" then return end
    if hit then
        self.pool:markDamaged(mon.mon_id, a_fsm, "action_hit")
        return
    end
    local cfg = self.config
    if cfg.ForbiddenFSM and cfg.ForbiddenFSM[a_fsm] then return end
    local duration = now - (a_since or now)
    if duration < (cfg.micro_min_action_time or 0.2) then return end
    self.pool:markNoDamage(mon.mon_id, a_fsm, "action_no_damage")
end
--]]

-- 单招 A 命中检测（A→B 代理前置条件）：
--   命中 = 本次 A 直接伤害累计达到命中阈值，或 A 出招窗口内玩家/队伍出现受击动作变化
--   （被无敌帧/见切躲避时伤害为 0 也算命中）。
--   命中后记录 hit_ok_until = now + 命中检测冷却（默认 21s），窗口内无需再检测 A 是否命中即可接 B。
function Micro:trackContact(mon, player, state, now)
    local fsm = mon.fsm
    -- A 切换（含释放后重新跟踪）时重置本次 A 的命中接触标记
    if state.contact_fsm ~= fsm or state.last_fsm ~= fsm then
        state.contact_fsm = fsm
        state.a_contact = false
        state.contact_acc = 0
        state.contact_since = now
    end
    if state.a_contact then return end
    local tune = self._tune
    local p = 0
    if player then
        local d = player.direct_p_loss
        if d == nil then d = player.p_loss end
        p = d or 0
    end
    local party = mon.party_p_loss or 0
    if party > p then p = party end
    local hit = false
    if p > 0 then
        state.contact_acc = (state.contact_acc or 0) + p
        if state.contact_acc >= (tune.hitThreshold or 0.02) then hit = true end
    end
    -- 无伤命中：A 出招窗口内玩家/队伍出现受击动作变化（无敌帧/见切躲避时伤害为 0）
    if not hit then
        local adapter = self.adapter
        if adapter then
            local last = adapter.player_action_changed_at or 0
            local partyLast = adapter.party_action_changed_at or 0
            if partyLast > last then last = partyLast end
            if last >= (state.contact_since or 0) and last <= now then hit = true end
        end
    end
    if hit then
        state.a_contact = true
        state.hit_ok_until = now + (tune.hitDetectCooldown or 21.0)
    end
end

-- A 命中门：本次 A 已命中，或处于命中后 21 秒免检测窗口内，才允许 A→B 代理
function Micro:canProxyByHit(state, now)
    return state.a_contact == true or now <= (state.hit_ok_until or 0)
end

-- 过渡动作池：跟踪空闲阶段当前 A 的出招；切换下一招时结算
function Micro:trackTransition(mon, player, state, now)
    local cfg = self.config
    local hitThreshold = self._tune.hitThreshold
    if state.last_fsm ~= mon.fsm then
        local prev = state.last_fsm
        if type(prev) == "number" and prev ~= mon.fsm then
            self:settleTransition(mon, prev, state, now)
            self:flushTransitionDirs(mon, prev, state)
        end
        state.last_fsm = mon.fsm
        state.a_since = now
        state.a_dir_front = nil
        state.a_dir_back = nil
        state.skip_fsm = nil
        state.a_p_acc = 0
        state.a_hit = false
        -- 大招识别累计字段按招重置
        state.a_m_acc = 0
        state.big_move = false
        state.a_party_seq = nil
        state.a_victim_hit = 0
        local av = state.a_victims
        if av then
            for k in pairs(av) do av[k] = nil end
        else
            state.a_victims = {}
        end
        -- 缓存当前 A 的池归属，避免触发判定时每帧查过渡池
        local tp = self.transition_pool
        state.a_transition = (tp ~= nil and cfg.transition_pool_enabled ~= false
            and tp:isAction(mon.mon_id, mon.fsm)) == true
    end
    -- 过渡池的“造成伤害”判定使用直接伤害（伴随玩家受击/代理动作切入的掉血）；
    -- 多人模式下的 mon.party_p_loss 是已过滤 DoT 的队伍直接伤害，同样算命中；
    -- 中毒/异常等 DoT 不改变玩家动作状态，不计入 direct_p_loss，避免误把过渡动作永久移出
    local adapter = self.adapter
    local direct = player and player.direct_p_loss
    local localLoss
    if direct ~= nil then
        localLoss = direct or 0
    else
        localLoss = (player and player.p_loss) or 0
    end
    local partyLoss = mon.party_p_loss or 0
    local p_loss = localLoss
    if partyLoss > p_loss then p_loss = partyLoss end
    if p_loss > 0 then
        state.a_p_acc = (state.a_p_acc or 0) + p_loss
        -- 命中玩家方向：只记录被命中玩家方向（前/后；同一段前后都命中则都记，段结束写入方向权重）；
        -- 前/后方向都已记录时不再重复读取四元数
        if not (state.a_dir_front and state.a_dir_back) then
            local df, db = adapter:hitDirsOf(mon, player)
            if df then state.a_dir_front = true end
            if db then state.a_dir_back = true end
        end
        if not state.a_hit and state.a_p_acc >= hitThreshold then
            state.a_hit = true
            -- ForbiddenTHK 状态不参与代理，不计入伤害/待机权重，避免污染 A 比例
            if not SkillUtil.isForbidden(cfg, mon.fsm)
                and not SkillUtil.isForbiddenTHK(cfg, mon.fsm) then
                if self.transition_pool and cfg.transition_pool_enabled ~= false then
                    self.transition_pool:markHit(mon.mon_id, mon.fsm)
                end
                -- A 直接命中：伤害动作样本 +1（类似飞行白名单 air）
                local wpool = self:poolForMon(mon)
                if wpool and wpool.addADamage then
                    wpool:addADamage(mon.mon_id, mon.fsm)
                end
                -- 一旦造成伤害：过渡池永久移出，缓存同步失效
                state.a_transition = false
            end
        end
    end
    -- 怪物自身掉血累计（用于判定“自身无扣血”）
    local hitChanged = p_loss > 0 or (mon.m_loss or 0) > 0
    if mon.m_loss and mon.m_loss > 0 then
        state.a_m_acc = (state.a_m_acc or 0) + mon.m_loss
    end
    -- 消费新的队伍受击样本：按玩家累计当前招窗口内的直接伤害（每个样本只消费一次）
    local seq = adapter and adapter.party_loss_seq
    if seq ~= nil and seq ~= state.a_party_seq then
        state.a_party_seq = seq
        hitChanged = true
        local victims = adapter.party_victims
        if type(victims) == "table" and #victims > 0 then
            local av = state.a_victims
            if not av then
                av = {}
                state.a_victims = av
            end
            for i = 1, #victims do
                local v = victims[i]
                local d = v and v.direct or 0
                if d > 0 and type(v.ptr) == "number" then
                    local old = av[v.ptr] or 0
                    local new = old + d
                    av[v.ptr] = new
                    local need = cfg.micro_big_move_victim_loss or 0.5
                    if old < need and new >= need then
                        state.a_victim_hit = (state.a_victim_hit or 0) + 1
                    end
                end
            end
        end
    end
    -- 大招判定：当前招窗口内同时命中 >=N 名玩家且每人直接伤害 >= 比例，且怪物自身未掉血；仅伤害/受击样本变化时计算
    if hitChanged and cfg.micro_big_move_guard ~= false and not state.big_move then
        local minVictims = cfg.micro_big_move_min_victims or 4
        local need = cfg.micro_big_move_victim_loss or 0.5
        local count = state.a_victim_hit or 0
        local noSelfLoss = (cfg.micro_big_move_require_no_self_loss == false)
            or (state.a_m_acc or 0) <= 1e-4
        if count >= minVictims and noSelfLoss then
            state.big_move = true
        end
    end
end

function Micro:settleTransition(mon, a_fsm, state, now, takeover)
    local cfg = self.config
    local tp = self.transition_pool
    local tpOn = tp and cfg.transition_pool_enabled ~= false
    if SkillUtil.isForbidden(cfg, a_fsm) then return end
    if SkillUtil.isForbiddenTHK(cfg, a_fsm) then return end
    local minTime = cfg.transition_min_action_time or cfg.micro_min_action_time or 0.2
    if (now - (state.a_since or now)) < minTime then return end
    if state.a_hit then
        -- 已在命中帧 markHit 移出过渡池，结算时不再重复计数
        return
    end
    -- A 自然出招无直接伤害：待机动作样本 +1；被代理截断的 A 不计待机（避免误伤真实攻击）
    if not takeover then
        local wpool = self:poolForMon(mon)
        if wpool and wpool.addAIdle then
            wpool:addAIdle(mon.mon_id, a_fsm)
        end
    end
    if tpOn then tp:markNoHit(mon.mon_id, a_fsm) end
end

-- 高伤复读延迟到点执行：写入 B 并开启新的 B 窗口（等待期间 state.busy=false，不触发新代理）
function Micro:fireRepeat(state, mon, now)
    local cfg = self.config
    if not self:write(mon, state.b) then return false end
    state.repeat_pending = nil
    state.repeat_delay_until = nil
    local chance = state.repeat_pending_chance or 0
    state.repeat_pending_chance = nil
    self:setBusy(state, true)
    state.expected = state.b
    state.start = now
    state.read_after = now + (cfg.micro_read_delay or 2.3)
    state.learn_until = now + (cfg.micro_learn_window or 2.6)
    state.p_acc = 0
    state.m_acc = 0
    state.party_acc = 0
    state.party_distances = nil
    state.seen_b = false
    local repeatCount = state.repeat_count or 0
    state.repeat_count = repeatCount + 1
    self.stats.repeats = self.stats.repeats + 1
    self.log:info("micro_repeat_" .. tostring(mon.mon_id),
        "[单招] %s 高伤复读 连招段ID=%s 接续招=%d（第%d次，本次概率=%.2f）",
        tostring(mon.mon_id), SkillUtil.comboId(mon.mon_id, state.a, state.b),
        state.b, state.repeat_count, chance)
    return true
end

function Micro:repeatOrRelease(state, mon, now)
    local cfg = self.config
    local p = self.core.clamp(state.p_acc or 0, 0, 1)
    local m = self.core.clamp(state.m_acc or 0, 0, 1)
    local hitThreshold = cfg.micro_hit_threshold or 0.02

    -- 命中玩家方向写入 A 的方向权重（只记被命中玩家方向；前后都命中则都加，每方向一次）
    if state.hit_dir_front or state.hit_dir_back then
        local dirPool = self:poolForMon(mon)
        if state.hit_dir_front then self:addDirWeight(dirPool, mon, state.a, "front") end
        if state.hit_dir_back then self:addDirWeight(dirPool, mon, state.a, "back") end
        state.hit_dir_front = nil
        state.hit_dir_back = nil
    end

    local observePool = self:observePool(state, mon)
    -- 伤害一致性校验：同一 A→B 连续命中伤害波动过大视为数据错误，
    -- 该招重新视为过渡动作，并跳过本次复读与学习写入，避免异常高伤触发复读。
    local damageError = false
    if p >= hitThreshold then
        local checkPool = observePool or self.pool
        if checkPool and checkPool.noteHitDamage then
            damageError = checkPool:noteHitDamage(mon.mon_id, state.a, state.b, p) == true
        end
    end
    if observePool and not damageError then
        local partyP = self.core.clamp(state.party_acc or 0, 0, p)
        if partyP > 0 and state.party_distances and #state.party_distances > 0 then
            for _, d in ipairs(state.party_distances) do
                local ctx = {
                    direction = state.context and state.context.direction,
                    distance = self:distanceOf(d),
                }
                observePool:observe(mon.mon_id, state.a, state.b, partyP, m, 1, ctx)
            end
            local localP = math.max(0, p - partyP)
            if localP > 0 then
                observePool:observe(mon.mon_id, state.a, state.b, localP, m, 1, state.context)
            end
        else
            observePool:observe(mon.mon_id, state.a, state.b, p, m, 1, state.context)
        end
    end
    -- 只标记 dirty；写盘交给 saveAll（越界保留/手动/模式切换），避免每学完一个 B 就同步写盘
    self.stats.learnings = self.stats.learnings + 1
    if p > 0 then self.stats.hits = self.stats.hits + 1 else self.stats.misses = self.stats.misses + 1 end
    if not damageError then
        self:recordKindHit(mon, state, now)
    end

    -- 高伤复读概率：所有阶段初始 0.52，仅递减值按血量阶段不同
    --   阶段1 benevolent -0.26 / 阶段2 wounded -0.20 / 阶段3 low_hp -0.16 / 阶段4 critical -0.13
    -- 移除次数上限，概率降到 0 即停止
    local repeatCount = state.repeat_count or 0
    local phaseName = self:phaseOf(mon)
    local baseChance = tonumber(cfg.micro_repeat_chance_initial) or 0.52
    local stepChance
    if phaseName == "wounded" then
        stepChance = tonumber(cfg.micro_repeat_step_wounded) or 0.20
    elseif phaseName == "low_hp" then
        stepChance = tonumber(cfg.micro_repeat_step_low_hp) or 0.16
    elseif phaseName == "critical" then
        stepChance = tonumber(cfg.micro_repeat_step_critical) or 0.13
    else
        stepChance = tonumber(cfg.micro_repeat_step_benevolent) or 0.26
    end
    local repeatChance = baseChance - repeatCount * stepChance
    if repeatChance < 0 then repeatChance = 0 end
    -- 高伤复读必须命中（B 已实际执行且本次伤害达到命中阈值），异常数据不触发
    if not damageError
        and state.seen_b
        and p >= hitThreshold
        and p >= (cfg.micro_repeat_damage or 0.25)
        and repeatChance > 0
        and not state.is_bridge
        and math.random() < repeatChance then
        -- 高伤复读延迟：delay 秒后再写入 B 复读（等待期间释放 busy、不触发新代理/学习）
        self:setBusy(state, false)
        state.expected = nil
        state.repeat_pending = true
        state.repeat_delay_until = now + (cfg.micro_repeat_delay or 3.5)
        state.repeat_pending_chance = repeatChance
        return
    end

    self:setBusy(state, false)
    state.expected = nil
    -- 释放后让过渡池在下一空闲帧重新开始跟踪当前 A
    state.last_fsm = nil
    state.a_p_acc = 0
    state.a_hit = false
    -- 重新开始跟踪 A 时重置命中接触标记（保留 hit_ok_until 21 秒免检测窗口）
    state.a_contact = false
    state.contact_fsm = nil
    state.contact_acc = 0
    local chain = self.chains[mon.ptr] or 0
    if chain >= (cfg.micro_max_chain or 5) then
        local rest = cfg.micro_chain_rest or 5.0
        self.cooldowns[mon.ptr] = now + rest
        self.chains[mon.ptr] = 0
        self.log:info("micro_rest_" .. tostring(mon.mon_id),
            "[单招] %s 连续成功代理 %d 次，交还 AI %.1fs", tostring(mon.mon_id), chain, rest)
    else
        self.cooldowns[mon.ptr] = now + (cfg.micro_cooldown or 2.0)
    end
end

-- 善良权重（双向）：
--   B 窗口造成直接伤害（p_acc 已过滤 DoT）-> 善良权重减少；
--   窗口内出现玩家受击动作变化且没有直接伤害 -> 善良权重增加。
-- 善良/恶意竞速（A 招式级）：未封顶时按权重比例作为临时标签，封顶后给正式标签；标签只做区分（供阶段选招使用），不参与门控/出招权重。
function Micro:recordKindHit(mon, state, now)
    if not state or not state.seen_b then return end
    local pool = self:observePool(state, mon)
    if not pool or not pool.addKindWeight then return end
    if (state.p_acc or 0) > 0 then
        pool:addKindWeight(mon.mon_id, state.a, state.b, state.context, "damage")
        return
    end
    local adapter = self.adapter
    if not adapter then return end
    local last = math.max(tonumber(adapter.player_action_changed_at) or 0,
        tonumber(adapter.party_action_changed_at) or 0)
    if last < (state.start or 0) or last > now then return end
    pool:addKindWeight(mon.mon_id, state.a, state.b, state.context, "hit")
end

function Micro:seedPick(mon_id, exclude, flyingOnly)
    if not self.seedFn then return nil end
    local list = self.seedFn(mon_id) or {}
    local choices = {}
    for _, fsm in ipairs(list) do
        if type(fsm) == "number" and fsm ~= exclude
            and not self:isBlockedB(mon_id, fsm) then
            local allow = true
            if flyingOnly and self.flying_whitelist then
                allow = self.flying_whitelist:isWhitelisted(mon_id, fsm)
            end
            if allow then choices[#choices + 1] = fsm end
        end
    end
    if #choices == 0 then return nil end
    return choices[math.random(#choices)]
end

-- 统一维护 busy 计数，使 hasBusy 从每帧遍历 states 变为 O(1)
function Micro:setBusy(state, value)
    if not state then return end
    local nowBusy = value == true
    if (state.busy == true) == nowBusy then return end
    state.busy = nowBusy
    local c = self._busy_count or 0
    if nowBusy then c = c + 1 else c = c - 1 end
    if c < 0 then c = 0 end
    self._busy_count = c
end

function Micro:hasBusy()
    return (self._busy_count or 0) > 0
end

-- 异常/中毒等持续伤害（DoT）标签：
--   玩家原本不处于持续掉血状态 -> 首次检测到 DoT 时给当时第一招（A→B）贴异常标签（+burn_weight）；
--   持续掉血期间后续不再增加；退出异常后标签学习冷却 micro_burn_hold（10s）才重新识别，避免数据污染。
--   dot_active 表示当前仍有持续掉血异常（micro_burn_dot_hold 窗口），供 +0.05 概率加成判定。
function Micro:trackBurn(mon, player, state, now)
    local dot = tonumber(player and player.dot_p_loss) or 0
    local burnStates = self.burn_states
    if not burnStates then
        burnStates = {}
        self.burn_states = burnStates
    end
    local bs = burnStates[mon.ptr]
    if not bs and dot <= 0 then return end
    local c = self:burnConfig()
    if dot < c.threshold then
        if not bs or (not bs.active and not bs.dot_active) then return end
        local idle = now - (bs.last_dot or 0)
        if bs.dot_active and idle >= c.dotHold then
            bs.dot_active = false
            bs.first_dot = nil
            bs.cand_a, bs.cand_b = nil, nil
        end
        if bs.active and idle >= c.hold then
            bs.active = false
        end
        return
    end
    if not bs then
        bs = { active = false, dot_active = false, last_dot = 0 }
        burnStates[mon.ptr] = bs
    end
    bs.last_dot = now
    bs.dot_active = true
    if bs.active then return end
    -- 首次出现 DoT：记录起始时间与首次 A→B 候选；候选缺失时在后续掉血帧补取
    if not bs.first_dot then bs.first_dot = now end
    if not bs.cand_a or not bs.cand_b then
        local a, b
        if state and state.busy then
            a, b = state.a, state.b or state.expected
        elseif state then
            a, b = state.last_fsm, mon.fsm
        end
        if type(a) == "number" and type(b) == "number" and a ~= b then
            bs.cand_a, bs.cand_b = a, b
        end
    end
    -- 只有持续伤害持续达到 micro_burn_min_duration（默认 8s）才判定为异常技能；延迟二段等短时伤害不判
    if (now - bs.first_dot) < c.minDuration then return end
    if type(bs.cand_a) ~= "number" or type(bs.cand_b) ~= "number" then return end
    bs.active = true
    local flying = self:flyingNow(mon)
    local context = self:contextOf(mon, player, now)
    self:applyHealFocus(mon, context)
    local pool = self:pickPool(flying, context)
    if pool and pool.noteBurnOnset then
        pool:noteBurnOnset(mon.mon_id, bs.cand_a, bs.cand_b, context)
    end
end

function Micro:update(mon, player, now, allowNew)
    if type(mon) ~= "table" or type(mon.ptr) ~= "number" then return end
    local states = self.states
    local ft = self.flying_trace
    -- 怪物已死：清理该怪单招/异常状态并静默退出，不再每 8 秒反复打印“安全闸门未通过（monster_dead）”
    if mon.dead == true or (mon.hp_valid == true and (tonumber(mon.hp) or 1) <= 0.01) then
        states[mon.ptr] = nil
        if self.burn_states then self.burn_states[mon.ptr] = nil end
        return
    end
    -- 地形高度差门：关闭时不学习不代理（含非飞行招式），丢弃该怪进行中的观察/窗口
    if ft and ft.altGateOpen and not ft:altGateOpen(mon) then
        states[mon.ptr] = nil
        if self.burn_states then self.burn_states[mon.ptr] = nil end
        return
    end

    local state = states[mon.ptr]
    -- 异常/中毒 DoT 首次招式识别（仅目标怪；代理/学习窗口均适用）
    local burnState = self.burn_states and self.burn_states[mon.ptr]
    if mon.is_target ~= false
        and ((player and (player.dot_p_loss or 0) > 0)
            or (burnState and (burnState.active or burnState.dot_active))) then
        self:trackBurn(mon, player, state, now)
    end
    if state and state.busy then
        -- 只有当前 fsm 真正运行在期望 B 时才统计伤害/自损，避免 B 前/后或长动画吸收无关伤害
        if mon.fsm == state.expected then
            -- 命中玩家方向：只记录被命中玩家（本地/队伍受击者）的方向；前后都命中则都记；
            -- 前/后方向都已记录时不再重复读取四元数
            if ((mon.party_p_loss and mon.party_p_loss > 0)
                or (player and ((player.p_loss or 0) > 0 or (player.direct_p_loss or 0) > 0)))
                and not (state.hit_dir_front and state.hit_dir_back) then
                local f, b = self.adapter:hitDirsOf(mon, player)
                if f then state.hit_dir_front = true end
                if b then state.hit_dir_back = true end
            end
            if mon.is_target and player and player.p_loss and player.p_loss > 0 then
                state.p_acc = (state.p_acc or 0) + player.p_loss
            end
            if mon.party_p_loss and mon.party_p_loss > 0 then
                state.p_acc = (state.p_acc or 0) + mon.party_p_loss
                state.party_acc = (state.party_acc or 0) + mon.party_p_loss
                if mon.party_distances and #mon.party_distances > 0 then
                    state.party_distances = state.party_distances or {}
                    for _, d in ipairs(mon.party_distances) do
                        local exists = false
                        for _, ed in ipairs(state.party_distances) do
                            local diff = ed - d
                            if diff > -0.5 and diff < 0.5 then exists = true; break end
                        end
                        if not exists then
                            state.party_distances[#state.party_distances + 1] = d
                        end
                    end
                end
                -- 有伤害时记录伤害来源距离（队友受击用怪物到队友的距离）
                if mon.party_distance then state.damage_distance = mon.party_distance end
            end
            if mon.m_loss and mon.m_loss > 0 then
                state.m_acc = (state.m_acc or 0) + mon.m_loss
            end
            state.seen_b = true
        end
        -- 按 B 结算时的实际距离归池：命中更远时由池层迁移处理
        state.context = state.context or {}
        state.context.distance = self:distanceOf(state.damage_distance or mon.distance)
        -- 接管写入后的延迟读取窗口：动作值太快的招可能瞬间切换，
        -- 延迟 micro_read_delay 秒后再判定动作变化（伤害仍按 B 执行帧累计）
        local readReady = now >= (state.read_after or 0)
        if (readReady and state.seen_b and mon.fsm ~= state.expected)
            or now >= (state.learn_until or 0) then
            self:repeatOrRelease(state, mon, now)
        end
        return
    end

    -- 只对当前目标怪物掷骰；非目标小怪不代理，避免刷出大量“跳过”统计
    if mon.is_target == false then return end

    if not self.enabled or self.paused then return end

    -- 高伤复读延迟等待：到点后再写入 B 并开启新的 B 窗口；等待期间不触发新代理/学习
    if state and state.repeat_pending then
        if now >= (state.repeat_delay_until or 0) then
            self:fireRepeat(state, mon, now)
        end
        return
    end

    -- 过渡动作池：空闲阶段跟踪当前 A 的完整出招（无命中无伤害入池；造成伤害移出）
    if not state then
        state = {}
        states[mon.ptr] = state
    end
    -- A 命中检测（含无敌帧无伤命中）：与学习范围门无关，命中后 21 秒内免检测
    self:trackContact(mon, player, state, now)
    -- 学习范围滞回门：门关闭时只同步当前动作，不记录过渡/攻击待机权重（代理逻辑不受影响）
    local learningRange = (not self.isLearningRangeFn) or self.isLearningRangeFn(mon)
    if learningRange then
        self:trackTransition(mon, player, state, now)
    else
        state.last_fsm = mon.fsm
        state.a_since = now
        state.skip_fsm = nil
        state.a_p_acc = 0
        state.a_hit = false
    end

    if allowNew == nil then allowNew = self.enabled end
    if not allowNew then return end

    --[[ [隔离：空伤害池] A 实时命中跟踪与切换结算已注释隔离（回退到无此逻辑的版本）
    if not state then
        state = {}
        states[mon.ptr] = state
    end
    local hitThreshold = self.config.micro_hit_threshold or 0.02
    local p_loss = tonumber(player and player.p_loss) or 0
    if state.last_fsm ~= mon.fsm then
        local prev_fsm = state.last_fsm
        if type(prev_fsm) == "number" then
            if p_loss > 0 then
                state.a_p_acc = (state.a_p_acc or 0) + p_loss
                if state.a_p_acc >= hitThreshold then state.a_hit = true end
            end
            self:settleAction(mon, prev_fsm, state.a_since, now, state.a_hit)
            p_loss = 0
        end
        state.last_fsm = mon.fsm
        state.a_since = now
        state.skip_fsm = nil
        state.a_p_acc = 0
        state.a_hit = false
    end
    if p_loss > 0 then
        state.a_p_acc = (state.a_p_acc or 0) + p_loss
        if not state.a_hit and state.a_p_acc >= hitThreshold then
            state.a_hit = true
            self.pool:markDamaged(mon.mon_id, mon.fsm, "action_hit")
        end
    end
    --]]

    if now < (self.cooldowns[mon.ptr] or 0) then return end
    local cfg = self.config
    local tune = self._tune
    -- 大招不接管：仅跳过本次接管，学习/记录保持
    if state.big_move then
        self:diagnose(mon, "big_move", now,
            "[单招] 跳过 A=%d：大招（≥%d 人各 ≥%.0f%% 伤害且怪物未掉血），不接管本次出招",
            mon.fsm, cfg.micro_big_move_min_victims or 4,
            (cfg.micro_big_move_victim_loss or 0.5) * 100)
        return
    end
    if SkillUtil.isForbidden(cfg, mon.fsm) then return end

    local elapsed = now - (state.a_since or now)
    if elapsed < tune.minActionTime then return end

    -- 快照/帧数据均为数值；避免每帧 tonumber 的 C 调用
    local progress = mon.progress or 0
    local frameEnd = mon.frame_end or 0
    local trigger
    if frameEnd > 0.001 then
        -- 有动作帧数据时：必须既接近尾声，又只剩很少的帧，避免长前摇被提前代理
        local remaining = frameEnd - (mon.frame or 0)
        local window = frameEnd * tune.triggerRemainingRatio
        if tune.triggerRemainingFrames > window then window = tune.triggerRemainingFrames end
        trigger = progress >= tune.triggerProgress and remaining <= window
    else
        -- 完全读不到动作帧时，才退回时间兜底
        trigger = elapsed >= tune.triggerTime
    end
    if not trigger then return end

    -- 只有真的接近尾声、准备代理时才做安全闸门检查，减少每帧开销
    local canAct, actReason = self:canAct(mon, player)
    if not canAct then
        -- 距离过远不打印日志（避免刷屏），只静默等待进入范围
        if actReason ~= "too_far" then
            self:diagnose(mon, "guard", now,
                "[单招] 暂未代理 当前招=%d：安全闸门未通过（%s）",
                mon.fsm, tostring(actReason))
        end
        return
    end

    -- 同一动作已经决定跳过：不再反复尝试，直接交给原生 AI
    if state.skip_fsm == mon.fsm then return end

    -- A 为 ForbiddenTHK 状态时不代理 A->B（底层最高优先级，先于过渡动作池；
    -- 替代原“无伤害/空伤害池”待机过滤）
    if cfg.micro_skip_nonattack ~= false
        and SkillUtil.isForbiddenTHK(cfg, mon.fsm) then
        state.skip_fsm = mon.fsm
        self.log:info("micro_forbidden_thk_" .. tostring(mon.mon_id) .. "_" .. tostring(mon.fsm),
            "[单招] 跳过 当前招=%d：底层禁用状态（ForbiddenTHK），不代理", mon.fsm)
        return
    end

    -- 过渡动作池（state 中缓存）：A 属于过渡动作时不代理
    if state.a_transition == true then
        self:diagnose(mon, "transition", now,
            "[单招] 暂未代理 当前招=%d：属于过渡动作", mon.fsm)
        return
    end

    -- A 命中门：A 命中（含无伤命中）后 21 秒内免检测；未命中且免检测窗口过期则不接 B（避免打空气）
    if not self:canProxyByHit(state, now) then
        self:diagnose(mon, "a_no_hit", now,
            "[单招] 暂未代理 当前招=%d：A 未命中（等待命中检测）", mon.fsm)
        return
    end

    -- A 比例白名单门：明确样本足够后按伤害动作占比判定；样本不足允许探索
    local flying = self:flyingNow(mon)
    local context = self:contextOf(mon, player, now)
    self:applyHealFocus(mon, context)
    local pool = self:pickPool(flying, context)
    local allowA, failGate, dirReleased = self:checkAGates(pool, mon.mon_id, mon.fsm, context.direction)
    if not allowA then
        state.skip_fsm = mon.fsm
        if failGate == "direction" then
            local frontW, backW = pool:aDirCounts(mon.mon_id, mon.fsm)
            self.log:info("micro_a_dir_weight_" .. tostring(mon.mon_id) .. "_" .. tostring(mon.fsm),
                "[单招] 跳过 当前招=%d：%s方向权重不足（前方=%d 后方=%d），暂停代理探索",
                mon.fsm, LogText.directionName(context.direction), frontW, backW)
        else
            local dmg, idle = pool:aACounts(mon.mon_id, mon.fsm)
            self.log:info("micro_a_weight_zero_" .. tostring(mon.mon_id) .. "_" .. tostring(mon.fsm),
                "[单招] 跳过 当前招=%d：当前招攻击占比不足（攻击=%d 待机=%d），暂停代理探索",
                mon.fsm, dmg, idle)
        end
        return
    end

    local chance = self.core.clamp(cfg.micro_intercept_chance or 0.5, 0, 1)
    -- 方向模糊加权：前后方位始终按正常方向权重出招（范围技能标签也不取消方向偏差）
    local dirBias = pool:aDirBias(mon.mon_id, mon.fsm, context.direction)
    if dirBias ~= 0 then
        chance = self.core.clamp(chance + dirBias * (cfg.micro_a_dir_weight_bonus or 0.05), 0, 1)
    end
    -- 范围技能（前后方向权重都封顶）：玩家在左右/未知方位且近距离时额外 +0.05；前后方位按正常方向权重出招
    local aoeBonus = self:rangeSkillBonus(mon, context, dirReleased)
    if aoeBonus > 0 then
        chance = self.core.clamp(chance + aoeBonus, 0, 1)
    end
    if math.random() > chance then
        state.skip_fsm = mon.fsm
        self.chains[mon.ptr] = 0
        self.cooldowns[mon.ptr] = now + (cfg.micro_skip_cooldown or 3.0)
        self.stats.skips = self.stats.skips + 1
        self.log:info("micro_skip_" .. tostring(mon.mon_id),
            "[单招] 跳过 当前招=%d，交给原生 AI", mon.fsm)
        return
    end

    local phase, profile = self:phaseOf(mon)
    local b, entry = self:chooseB(mon, mon.fsm, flying, profile, context, pool)
    if not b then
        self:diagnose(mon, "empty_pool", now,
            "[单招] 暂未代理 当前招=%d：没有可选接续招（池为空/候选被过滤）", mon.fsm)
        return
    end

    if not self:write(mon, b) then
        self:diagnose(mon, "write_failed", now,
            "[单招] 代理写入失败 当前招=%d → 接续招=%d", mon.fsm, b)
        self.cooldowns[mon.ptr] = now + 0.3
        return
    end
    -- 被代理时也把 A 的过渡状态结算（仅在持续够久且无直接伤害时 markNoHit；不计待机比例）
    self:settleTransition(mon, mon.fsm, state, now, true)

    local active = self:startWindow(mon, player, now, mon.fsm, b)
    active.phase = phase
    active.context = context
    self.chains[mon.ptr] = (self.chains[mon.ptr] or 0) + 1
    self.stats.intercepts = self.stats.intercepts + 1
    self.log:info("micro_do_" .. tostring(mon.mon_id),
        "[单招] %s 代理当前招=%d → 接续招=%d | 连招段ID=%s 阶段=%s 方向=%s 距离=%s | 样本=%s",
        tostring(mon.mon_id), mon.fsm, b,
        SkillUtil.comboId(mon.mon_id, mon.fsm, b), LogText.phaseName(phase),
        LogText.directionName(context and context.direction), context and context.distance or "?",
        entry and tostring(entry.samples) or "0")
end

    -- 诊断：无视触发进度，直接对当前 A 选一个 B
function Micro:force(mon, player, now)
    if not self.enabled then return false, "disabled" end
    if not self:canAct(mon, player) then return false, "guard" end
    local phase, profile = self:phaseOf(mon)
    local context = self:contextOf(mon, player, now)
    self:applyHealFocus(mon, context)
    local flying = self:flyingNow(mon)
    local pool = self:pickPool(flying, context)
    local b = self:chooseB(mon, mon.fsm, flying, profile, context, pool)
    if not b then return false, "empty_pool" end
    if not self:write(mon, b) then return false, "write_failed" end
    local state = self:startWindow(mon, player, now, mon.fsm, b)
    state.phase = phase
    state.context = context
    self.stats.intercepts = self.stats.intercepts + 1
    self.log:info("micro_force_" .. tostring(mon.mon_id),
        "[单招] 强制 连招段ID=%s 当前招=%d → 接续招=%d | 阶段=%s 方向=%s 距离=%s",
        SkillUtil.comboId(mon.mon_id, mon.fsm, b), mon.fsm, b, LogText.phaseName(phase),
        LogText.directionName(context and context.direction), context and context.distance or "?")
    return true
end

function Micro:summary(english)
    local en = english
    if en == nil then en = LogText.isEnglish() end
    if en then
        local tag = self.paused and "Single-skill learning (paused): " or "Single-skill learning: "
        return tag .. string.format(
            "control %d | skip %d | bridge %d | hit %d | miss %d | repeat %d | learn %d",
            self.stats.intercepts, self.stats.skips, self.stats.bridges, self.stats.hits,
            self.stats.misses, self.stats.repeats, self.stats.learnings)
    end
    local tag = self.paused and "单招学习（暂停）：" or "单招学习："
    return tag .. string.format("代理 %d | 跳过 %d | 桥梁 %d | 命中 %d | 未命中 %d | 复读 %d | 学习 %d",
        self.stats.intercepts, self.stats.skips, self.stats.bridges, self.stats.hits,
        self.stats.misses, self.stats.repeats, self.stats.learnings)
end

return Micro
