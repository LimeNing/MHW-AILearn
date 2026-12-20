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
