-- ai/policy.lua
-- =============================================================================
-- 策略构建：把「持久化连招库」编译成执行器可用的策略对象
--
--   combos        Top N 连招（数组，按调整分降序）
--   combo_keys    与 combos 对齐的序列 key
--   combo_scores  与 combos 对齐的元信息
--   starter_map   fsm -> { 可由此起手的组号... }
--   bridge_map    fsm -> { {group, step}, ... }  打完一套后从哪接
--   safe_pool     连招起手池（样本≥2、非危险、非禁用，用于过渡）
-- =============================================================================

local Scoring = require("ai.scoring")
local SkillUtil = require("ai.skill_util")

local Policy = {}
Policy.__index = Policy

function Policy.new(core, config, log)
    local self = setmetatable({}, Policy)
    self.core = core
    self.config = config
    self.log = log
    return self
end

function Policy:setConfig(config)
    self.config = config
end

function Policy:riskSet(mon_id)
    local cfg = self.config
    local risk = {}
    local pool = cfg.RiskActionPool or {}
    local function add(list)
        if type(list) ~= "table" then return end
        for _, fsm in ipairs(list) do risk[fsm] = true end
    end
    add(pool[mon_id])
    add(pool.DEFAULT)
    return risk
end

function Policy:build(mon_id, data)
    local cfg = self.config
    local entries = {}

    for key, c in pairs(data.combos or {}) do
        if type(c) == "table" and type(c.sequence) == "table"
            and Scoring.isReplayable(c.sequence, cfg) then
            local score = tonumber(c.score) or 0
            if score > (cfg.policy_min_score or 0) then
                entries[#entries + 1] = { key = key, combo = c, score = score }
            end
        end
    end

    table.sort(entries, function(a, b)
        if a.score ~= b.score then return a.score > b.score end
        return tostring(a.key) < tostring(b.key)
    end)

    local limit = math.min(#entries, cfg.max_policy_combos or 9)
    local combos = {}
    local combo_keys = {}
    local combo_scores = {}

    local count = 0
    for i = 1, limit do
        local e = entries[i]
        local seq = e.combo.sequence
        if cfg.dedupe_consecutive_fsm ~= false then
            seq = SkillUtil.dedupeConsecutive(seq)
        end
        if #seq >= 2 then
            count = count + 1
            combos[count] = seq
            combo_keys[count] = e.key
            combo_scores[count] = {
                score = e.score,
                best_score = e.combo.best_score or e.score,
                samples = e.combo.samples or 1,
                combo_hits = e.combo.hits or 0,
                max_single_hit = e.combo.max_hit or 0,
                is_dead = e.combo.is_dead and true or false,
                duration = e.combo.duration or 0,
            }
        end
    end

    -- 桥梁 / 起手索引
    local bridge_map = {}
    local starter_map = {}
    for g, combo in ipairs(combos) do
        local first = combo[1]
        if first then
            if not starter_map[first] then starter_map[first] = {} end
            starter_map[first][#starter_map[first] + 1] = g
        end
        for s, fsm in ipairs(combo) do
            if not bridge_map[fsm] then bridge_map[fsm] = {} end
            bridge_map[fsm][#bridge_map[fsm] + 1] = { group = g, step = s }
        end
    end

    -- 安全池：只取「连招起手」且样本足够的招式，避免把中段招单独写出去
    local risk = self:riskSet(mon_id)
    local forbidden = cfg.ForbiddenFSM or {}
    local freq = {}
    for _, c in pairs(data.combos or {}) do
        if type(c) == "table" and type(c.sequence) == "table"
            and (c.samples or 1) >= 2 and c.sequence[1] then
            local fsm = c.sequence[1]
            if not forbidden[fsm] and not risk[fsm] then
                freq[fsm] = (freq[fsm] or 0) + 1
            end
        end
    end

    local pool = {}
    for fsm, count in pairs(freq) do
        if count >= 1 then pool[#pool + 1] = { fsm = fsm, count = count } end
    end
    table.sort(pool, function(a, b)
        if a.count ~= b.count then return a.count > b.count end
        return a.fsm < b.fsm
    end)

    local safe_pool = {}
    for i = 1, math.min(#pool, cfg.safe_pool_size or 8) do
        safe_pool[i] = pool[i].fsm
    end

    local policy = {
        mon_id = mon_id,
        built_at = os.time(),
        version = cfg.version_tag or tostring(cfg),
        combos = combos,
        combo_keys = combo_keys,
        combo_scores = combo_scores,
        starter_map = starter_map,
        bridge_map = bridge_map,
        safe_pool = safe_pool,
    }

    if #combos > 0 then
        local top = combo_scores[1]
        self.log:info("policy_build", "[%s] 策略生成: %d 组连招，安全池 %d 招，候选组1 分数 %.2f",
            mon_id, #combos, #safe_pool, top.score or 0)
    else
        self.log:debug("policy_build", "[%s] 暂无可用连招", mon_id)
    end
    return policy
end

-- 当前 fsm 可以作为哪些 Top 连招的起手
function Policy.candidates(policy, fsm)
    if not policy or not policy.starter_map then return {} end
    -- 候选列表按策略对象 + 起手 fsm 缓存：空闲帧重复查询同一 fsm 时不再重建表/拼接 key，
    -- 避免每帧为空结果分配表造成 GC 压力（策略重建会生成新对象，缓存随之失效）
    local cache = policy._cand_cache
    if not cache then
        cache = {}
        policy._cand_cache = cache
    end
    local cached = cache[fsm]
    if cached then return cached end
    local out = {}
    local groups = policy.starter_map[fsm]
    if groups then
        for _, g in ipairs(groups) do
            local combo = policy.combos and policy.combos[g]
            if combo and #combo >= 2 then
                out[#out + 1] = {
                    group = g,
                    key = (policy.combo_keys and policy.combo_keys[g]) or table.concat(combo, "_"),
                    score = (policy.combo_scores and policy.combo_scores[g] and policy.combo_scores[g].score) or 0,
                    combo = combo,
                }
            end
        end
    end
    cache[fsm] = out
    return out
end

function Policy.validate(policy)
    if type(policy) ~= "table" then return false, "not a table" end
    if type(policy.combos) ~= "table" then return false, "combos missing" end
    if type(policy.starter_map) ~= "table" then return false, "starter_map missing" end
    if type(policy.bridge_map) ~= "table" then return false, "bridge_map missing" end
    for i, combo in ipairs(policy.combos) do
        if type(combo) ~= "table" or #combo < 2 then
            return false, "combo " .. i .. " invalid"
        end
    end
    for fsm, groups in pairs(policy.starter_map) do
        if type(groups) ~= "table" or #groups == 0 then
            return false, "starter_map[" .. tostring(fsm) .. "] invalid"
        end
    end
    return true
end

function Policy.summary(policy, limit)
    if not policy or not policy.combos then return "无策略" end
    limit = limit or 3
    local lines = {
        string.format("[%s] 连招 %d 组 / 安全池 %d 招", policy.mon_id or "?", #policy.combos, #policy.safe_pool),
    }
    for i = 1, math.min(limit, #policy.combos) do
        local meta = policy.combo_scores[i] or {}
        lines[#lines + 1] = string.format("  #%d %s | 分数 %.2f | 样本 %d",
            i, table.concat(policy.combos[i], ">"), meta.score or 0, meta.samples or 0)
    end
    return table.concat(lines, "\n")
end

return Policy
