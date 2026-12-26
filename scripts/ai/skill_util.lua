-- ai/skill_util.lua
-- =============================================================================
-- 招式通用工具（学习技能/检测重复技能/合法判断）
--   * isForbidden(cfg, fsm)：统一判断 ForbiddenFSM
--   * unique(list)：保持顺序去重（种子招式、候选列表等复用）
--   * dedupeConsecutive(seq)：去掉连续重复 fsm（策略构建复用）
--   * addDamage(dst, p, m, threshold)：学习/观察共用的伤害累计与命中判定
-- =============================================================================

local SkillUtil = {}

function SkillUtil.isForbidden(config, fsm)
    if type(fsm) ~= "number" then return true end
    local forbidden = config and config.ForbiddenFSM
    return forbidden ~= nil and forbidden[fsm] == true
end

-- 底层不代理状态（THK 作用域/特殊状态）：优先级高于过渡动作池
function SkillUtil.isForbiddenTHK(config, fsm)
    if type(fsm) ~= "number" then return true end
    local forbidden = config and config.ForbiddenTHK
    return forbidden ~= nil and forbidden[fsm] == true
end

-- 统一判断某动作能否作为 B：底层禁止动作（ForbiddenFSM/ForbiddenTHK）+ 过渡动作池
function SkillUtil.isBlockedB(config, transition_pool, mon_id, fsm)
    if type(fsm) ~= "number" then return true end
    if config then
        local forbidden = config.ForbiddenFSM
        if forbidden and forbidden[fsm] == true then return true end
        local forbiddenTHK = config.ForbiddenTHK
        if forbiddenTHK and forbiddenTHK[fsm] == true then return true end
        if transition_pool and config.transition_pool_enabled ~= false
            and transition_pool.isAction and transition_pool:isAction(mon_id, fsm) then
            return true
        end
    end
    return false
end

function SkillUtil.unique(list)
    local out, seen = {}, {}
    for _, value in ipairs(list or {}) do
        if value ~= nil and not seen[value] then
            seen[value] = true
            out[#out + 1] = value
        end
    end
    return out
end

function SkillUtil.dedupeConsecutive(seq)
    local out = {}
    for _, value in ipairs(seq or {}) do
        if out[#out] ~= value then
            out[#out + 1] = value
        end
    end
    return out
end

-- 单招连招段唯一 ID：怪物 id + 当前招 A + 接续招 B。
-- 首次学习时写入条目并持久化，同一 A→B 跨距离池/跨重载保持不变，便于日志搜索与人工修正。
function SkillUtil.comboId(mon_id, a_fsm, b_fsm)
    return tostring(mon_id or "unknown") .. ":" .. tostring(a_fsm) .. "-" .. tostring(b_fsm)
end

-- 范围滞回门（per-monster，状态放在调用方传入的 gates 表）：
--   活跃时距离 > maxDist -> 关闭；关闭后必须回到 < restoreDist 才恢复。
-- 用于学习观察范围（与飞行观察门逻辑一致）；初始活跃，首次超过 maxDist 即关闭。
function SkillUtil.rangeGate(gates, ptr, mon_id, dist, maxDist, restoreDist)
    if type(gates) ~= "table" or type(ptr) ~= "number" then return true end
    local gate = gates[ptr]
    if not gate or gate.mon_id ~= mon_id then
        gate = { mon_id = mon_id, active = true }
        gates[ptr] = gate
    end
    local d = type(dist) == "number" and dist or (tonumber(dist) or 0)
    if gate.active then
        if maxDist and d > maxDist then gate.active = false end
    elseif d < (type(restoreDist) == "number" and restoreDist or (tonumber(restoreDist) or 2000)) then
        gate.active = true
    end
    return gate.active == true
end

-- 把这一帧/这段窗口的玩家掉血 p 与怪物掉血 m 累计到 dst（p/m/hit 字段）
function SkillUtil.addDamage(dst, p, m, hitThreshold)
    p = tonumber(p) or 0
    m = tonumber(m) or 0
    dst.p = (dst.p or 0) + p
    dst.m = (dst.m or 0) + m
    if p >= (hitThreshold or 0.02) then
        dst.hit = true
    end
    return dst
end

return SkillUtil
